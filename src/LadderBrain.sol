// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { AbstractReactive } from "@reactive/src/base/AbstractReactive.sol";

/// @title LadderBrain: a trading bot's rule, living in a reactive contract.
/// @notice Watches one Uniswap V2 pair's `Sync` events, builds candles and a Wilder RSI
///         on-chain, and runs a ladder in the shape of my BottomRadar bots:
///           - buy at up to six RSI levels, each with its own size, once per level;
///           - re-engage: buy again each time price falls a set % under the last fill (capped);
///           - exit: when RSI reaches the exit level, sell everything, but only above cost + a minimum gain.
///         Every number is a deployment parameter; the demo uses example values, not my bots' settings.
///         Orders go out as callbacks to LadderVault; the vault's own events come back here,
///         so the brain always trades on real fills, not on its hopes.
contract LadderBrain is AbstractReactive {
    // ---------------------------------------------------------------- topics
    uint256 private constant SYNC_TOPIC_0 = uint256(keccak256("Sync(uint112,uint112)"));
    uint256 private constant BOUGHT_TOPIC_0 = uint256(keccak256("Bought(uint64,uint8,uint256,uint256,uint256)"));
    uint256 private constant SOLD_TOPIC_0 = uint256(keccak256("Sold(uint64,uint256,uint256,int256)"));
    uint256 private constant SKIPPED_TOPIC_0 = uint256(keccak256("Skipped(uint64,uint8)"));

    uint64 private constant CALLBACK_GAS_LIMIT = 900_000;
    uint256 private constant MAX_GAP_FILL = 50;
    uint256 private constant BPS = 10_000;

    uint8 public constant KIND_BUY = 1;
    uint8 public constant KIND_SELL = 2;
    /// @notice Reason bit for a re-engagement buy (bits 0..5 are the ladder levels).
    uint8 public constant REASON_REENGAGE = 0x80;

    // ---------------------------------------------------------------- the rule
    struct Rule {
        uint16 rsiPeriod;        // RSI length, in candles
        uint16 exitRsiX100;      // exit level, RSI x100
        uint16 minGainBps;       // minimum gain over cost on a sale, basis points
        uint16 reengageDropBps;  // re-engage when price is this far under the last fill, basis points
        uint8 reengageMax;       // re-engagements per position
        uint8 reengageMult;      // re-engagement size, in units
    }

    /// @notice RSI levels x100, from the highest to the deepest, and their size multipliers.
    uint16[] public levels;
    uint8[] public mults;

    // ---------------------------------------------------------------- events
    /// @notice One per origin `Sync`: lets anyone time the loop from the origin transaction.
    event PriceSeen(uint256 indexed originTxHash, uint256 price);
    event CandleClosed(uint256 indexed index, uint256 close, uint256 rsiX100, bool rsiReady);
    event Decision(
        uint64 indexed nonce, uint8 kind, uint8 reason, uint256 quoteIn, uint256 triggerPrice, uint256 originTxHash
    );
    event Retried(uint64 indexed nonce, uint8 attempt);
    event Filled(uint64 indexed nonce, uint8 kind, uint256 baseQty, uint256 quoteCost, uint256 lastBuyPrice);
    event Answered(uint64 indexed nonce, uint8 skipCode);
    event VaultSet(address vault);
    event Running(bool running);

    error NotOwner();
    error VaultAlreadySet();

    // ---------------------------------------------------------------- config
    address public immutable owner;
    uint256 public immutable originChainId;
    address public immutable pair;
    bool public immutable baseIsToken0;
    uint256 public immutable candleSeconds;
    uint256 public immutable unitQuote; // ladder size x1, in quote units
    Rule public rule;
    address public vault;
    bool public running;

    // ---------------------------------------------------------------- market state
    uint256 public lastPrice;
    uint256 public candleStart;
    uint256 public candleClose;
    uint256 public candleIndex;
    uint256 public prevClose;
    uint256 public changes;
    uint256 public sumGain;
    uint256 public sumLoss;
    uint256 public avgGain;
    uint256 public avgLoss;
    uint256 public rsiX100;

    // ---------------------------------------------------------------- position mirror (from vault events)
    uint256 public baseQty;
    uint256 public quoteCost;
    uint256 public lastBuyPrice;
    uint8 public levelsHit; // bitmask
    uint8 public reengaged;

    // ---------------------------------------------------------------- order in flight
    struct Pending {
        uint64 nonce;
        uint8 kind;
        uint8 reason;
        uint8 attempts;
        uint256 quoteIn;
        uint256 triggerPrice;
        uint256 sentAt;
    }

    Pending public pending;
    uint64 public nextNonce = 1;
    uint256 public retryAfter = 90; // seconds
    uint8 public maxAttempts = 3;

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(
        uint256 originChainId_,
        address pair_,
        bool baseIsToken0_,
        uint256 candleSeconds_,
        uint256 unitQuote_,
        Rule memory rule_,
        uint16[] memory levels_,
        uint8[] memory mults_
    ) payable {
        require(candleSeconds_ > 0 && rule_.rsiPeriod > 1, "config");
        require(levels_.length > 0 && levels_.length <= 6 && levels_.length == mults_.length, "levels");
        for (uint256 i = 1; i < levels_.length; i++) require(levels_[i] < levels_[i - 1], "levels order");
        require(rule_.reengageDropBps < BPS && rule_.exitRsiX100 <= 10_000, "rule");
        levels = levels_;
        mults = mults_;
        owner = msg.sender;
        originChainId = originChainId_;
        pair = pair_;
        baseIsToken0 = baseIsToken0_;
        candleSeconds = candleSeconds_;
        unitQuote = unitQuote_;
        rule = rule_;
    }

    // ================================================================ reactive entry point

    /// @inheritdoc IReactive
    function react(LogRecord memory log_) external onlySystem {
        if (log_.chainId != originChainId) return;
        if (log_.contractAddress == pair && log_.topic0 == SYNC_TOPIC_0 && log_.opCode == 1) {
            (uint112 r0, uint112 r1) = abi.decode(log_.data, (uint112, uint112));
            (uint256 rBase, uint256 rQuote) = baseIsToken0 ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
            if (rBase == 0) return;
            _onPrice((rQuote * 1e18) / rBase, log_.txHash);
        } else if (log_.contractAddress == vault && vault != address(0)) {
            _onVault(log_);
        }
    }

    // ================================================================ owner

    /// @notice Link the vault once (it needs this contract's address first), then start.
    function setVault(address vault_) external onlyOwner {
        if (vault != address(0)) revert VaultAlreadySet();
        vault = vault_;
        SYSTEM.subscribe(originChainId, vault_, BOUGHT_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(originChainId, vault_, SOLD_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(originChainId, vault_, SKIPPED_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        emit VaultSet(vault_);
        _setRunning(true);
    }

    /// @notice Stop or restart watching the pair (vault answers keep arriving).
    function setRunning(bool running_) external payable onlyOwner {
        if (running_ == running) return;
        if (running_) _coverDebt();
        _setRunning(running_);
    }

    /// @notice Escape hatch if a callback is lost for good (e.g. vault out of gas money).
    function resetPending() external onlyOwner {
        delete pending;
    }

    function setRetry(uint256 retryAfter_, uint8 maxAttempts_) external onlyOwner {
        retryAfter = retryAfter_;
        maxAttempts = maxAttempts_;
    }

    function coverDebt() external {
        _coverDebt();
    }

    // ================================================================ views

    function levelCount() external view returns (uint256) {
        return levels.length;
    }

    function avgCost() public view returns (uint256) {
        return baseQty == 0 ? 0 : (quoteCost * 1e18) / baseQty;
    }

    function rsiReady() public view returns (bool) {
        return changes >= rule.rsiPeriod;
    }

    // ================================================================ market

    function _onPrice(uint256 price_, uint256 originTx_) internal {
        lastPrice = price_;
        emit PriceSeen(originTx_, price_);
        bool closed;
        if (candleStart == 0) {
            candleStart = block.timestamp;
            candleClose = price_;
        } else if (block.timestamp >= candleStart + candleSeconds) {
            uint256 elapsed = (block.timestamp - candleStart) / candleSeconds;
            // close the running candle, then flat candles for the silent gap
            _closeCandle(candleClose);
            uint256 fills = elapsed - 1;
            if (fills > MAX_GAP_FILL) fills = MAX_GAP_FILL;
            for (uint256 i = 0; i < fills; i++) _closeCandle(candleClose);
            candleStart += elapsed * candleSeconds;
            candleClose = price_;
            closed = true;
        } else {
            candleClose = price_;
        }

        if (pending.nonce != 0) {
            _maybeRetry();
            return;
        }
        if (!running || vault == address(0)) return;

        // 1. ladder entries, on a candle close
        if (closed && rsiReady()) {
            uint8 newLevels;
            uint256 mult;
            for (uint256 i = 0; i < levels.length; i++) {
                uint8 bit = uint8(1 << i);
                if (rsiX100 <= levels[i] && (levelsHit & bit) == 0) {
                    newLevels |= bit;
                    mult += mults[i];
                }
            }
            if (newLevels != 0) {
                levelsHit |= newLevels; // a level fires once per position, even if the fill is skipped
                _order(KIND_BUY, newLevels, mult * unitQuote, price_, originTx_);
                return;
            }
        }

        // 2. re-engagement, on any price update
        if (baseQty > 0 && reengaged < rule.reengageMax && lastBuyPrice > 0) {
            uint256 trigger = (lastBuyPrice * (BPS - rule.reengageDropBps)) / BPS;
            if (price_ <= trigger) {
                reengaged += 1;
                _order(KIND_BUY, REASON_REENGAGE, uint256(rule.reengageMult) * unitQuote, price_, originTx_);
                return;
            }
        }

        // 3. exit, on a candle close: RSI high AND in gain
        if (closed && baseQty > 0 && rsiReady() && rsiX100 >= rule.exitRsiX100) {
            if (price_ >= (avgCost() * (BPS + rule.minGainBps)) / BPS) {
                _order(KIND_SELL, 0, 0, price_, originTx_);
            }
        }
    }

    function _closeCandle(uint256 close_) internal {
        uint256 index = candleIndex++;
        if (prevClose != 0) {
            uint256 gain = close_ > prevClose ? close_ - prevClose : 0;
            uint256 loss = close_ < prevClose ? prevClose - close_ : 0;
            uint256 n = rule.rsiPeriod;
            if (changes < n) {
                sumGain += gain;
                sumLoss += loss;
                changes += 1;
                if (changes == n) {
                    avgGain = sumGain / n;
                    avgLoss = sumLoss / n;
                }
            } else {
                avgGain = (avgGain * (n - 1) + gain) / n;
                avgLoss = (avgLoss * (n - 1) + loss) / n;
                changes += 1;
            }
            if (changes >= n) {
                if (avgLoss == 0) {
                    rsiX100 = avgGain == 0 ? 5000 : 10_000;
                } else {
                    // RSI = 100 - 100 / (1 + RS), RS = avgGain / avgLoss
                    rsiX100 = 10_000 - (10_000 * avgLoss) / (avgLoss + avgGain);
                }
            }
        }
        prevClose = close_;
        emit CandleClosed(index, close_, rsiX100, changes >= rule.rsiPeriod);
    }

    // ================================================================ orders

    function _order(uint8 kind_, uint8 reason_, uint256 quoteIn_, uint256 price_, uint256 originTx_) internal {
        uint64 nonce = nextNonce++;
        pending = Pending(nonce, kind_, reason_, 1, quoteIn_, price_, block.timestamp);
        emit Decision(nonce, kind_, reason_, quoteIn_, price_, originTx_);
        _send(pending);
    }

    function _maybeRetry() internal {
        if (block.timestamp < pending.sentAt + retryAfter || pending.attempts >= maxAttempts) return;
        pending.attempts += 1;
        pending.sentAt = block.timestamp;
        emit Retried(pending.nonce, pending.attempts);
        _send(pending); // same nonce: the vault runs it at most once
    }

    function _send(Pending memory p_) internal {
        bytes memory payload = p_.kind == KIND_BUY
            ? abi.encodeWithSignature(
                "buy(address,uint64,uint256,uint256,uint8)", address(0), p_.nonce, p_.quoteIn, p_.triggerPrice, p_.reason
            )
            : abi.encodeWithSignature("sell(address,uint64,uint256)", address(0), p_.nonce, p_.triggerPrice);
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: originChainId,
                recipient: vault,
                gasLimit: CALLBACK_GAS_LIMIT,
                payload: payload
            })
        );
    }

    // ================================================================ vault answers

    function _onVault(LogRecord memory log_) internal {
        uint64 nonce = uint64(log_.topic1);
        if (log_.topic0 == BOUGHT_TOPIC_0) {
            (, uint256 quoteIn, uint256 baseOut, uint256 price) = abi.decode(log_.data, (uint8, uint256, uint256, uint256));
            baseQty += baseOut;
            quoteCost += quoteIn;
            lastBuyPrice = price;
            emit Filled(nonce, KIND_BUY, baseQty, quoteCost, lastBuyPrice);
        } else if (log_.topic0 == SOLD_TOPIC_0) {
            baseQty = 0;
            quoteCost = 0;
            lastBuyPrice = 0;
            levelsHit = 0;
            reengaged = 0;
            emit Filled(nonce, KIND_SELL, 0, 0, 0);
        } else if (log_.topic0 == SKIPPED_TOPIC_0) {
            uint8 code = abi.decode(log_.data, (uint8));
            if (code == 1) return; // duplicate of an order already answered
            emit Answered(nonce, code);
        } else {
            return;
        }
        if (pending.nonce == nonce) delete pending;
    }

    function _setRunning(bool running_) internal {
        running = running_;
        if (running_) {
            SYSTEM.subscribe(originChainId, pair, SYNC_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        } else {
            SYSTEM.unsubscribe(originChainId, pair, SYNC_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        }
        emit Running(running_);
    }
}
