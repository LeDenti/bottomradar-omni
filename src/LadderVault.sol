// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";
import { IUniswapV2Pair, IUniswapV2Router02, IERC20Min } from "./interfaces/IUniswapV2.sol";

/// @title LadderVault: the hands of the bot, on the destination chain.
/// @notice Holds the owner's quote token, buys and sells on one Uniswap V2 pair when
///         the reactive brain (LadderBrain on Reactive Network) asks, and re-checks every
///         order on-chain before trading. Its one promise: it never sells under cost + minGainBps.
/// @dev Callbacks never revert on a business reason: they emit `Skipped` so the brain
///      always gets an answer and can clear its pending order.
contract LadderVault is AbstractCallback {
    // ---- skip codes, mirrored by the brain ----
    uint8 public constant SKIP_DUPLICATE = 1;
    uint8 public constant SKIP_PAUSED = 2;
    uint8 public constant SKIP_CAP = 3;
    uint8 public constant SKIP_FUNDS = 4;
    uint8 public constant SKIP_PRICE_MOVED = 5;
    uint8 public constant SKIP_NOTHING_TO_SELL = 6;
    uint8 public constant SKIP_NOT_IN_GAIN = 7;
    uint8 public constant SKIP_SWAP_FAILED = 8;

    uint256 private constant BPS = 10_000;

    event Bought(uint64 indexed nonce, uint8 reason, uint256 quoteIn, uint256 baseOut, uint256 price);
    event Sold(uint64 indexed nonce, uint256 baseIn, uint256 quoteOut, int256 pnl);
    event Skipped(uint64 indexed nonce, uint8 code);
    event Paused(bool paused);
    event CapsSet(uint256 maxBuyQuote, uint256 maxPositionQuote, uint16 slippageBps);

    error NotOwner();

    address public immutable owner;
    IUniswapV2Router02 public immutable router;
    IUniswapV2Pair public immutable pair;
    IERC20Min public immutable base;
    IERC20Min public immutable quote;
    bool public immutable baseIsToken0;
    /// @notice Minimum gain on a sale, in basis points of cost (200 = +2 %).
    uint16 public immutable minGainBps;

    uint64 public lastNonce;
    bool public paused;
    uint256 public maxBuyQuote;
    uint256 public maxPositionQuote;
    uint16 public slippageBps;

    /// @notice Open position, in token units.
    uint256 public baseQty;
    uint256 public quoteCost;
    uint256 public lastBuyPrice;
    /// @notice Realized result since deployment, in quote units.
    int256 public realizedPnl;

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(
        IPayable callbackProxy_,
        address brain_,
        address owner_,
        IUniswapV2Router02 router_,
        IUniswapV2Pair pair_,
        address base_,
        address quote_,
        uint16 minGainBps_,
        uint256 maxBuyQuote_,
        uint256 maxPositionQuote_,
        uint16 slippageBps_
    ) payable AbstractCallback(callbackProxy_, brain_) {
        owner = owner_;
        router = router_;
        pair = pair_;
        base = IERC20Min(base_);
        quote = IERC20Min(quote_);
        address t0 = pair_.token0();
        require(t0 == base_ || t0 == quote_, "pair");
        require(pair_.token1() == (t0 == base_ ? quote_ : base_), "pair");
        baseIsToken0 = (t0 == base_);
        minGainBps = minGainBps_;
        maxBuyQuote = maxBuyQuote_;
        maxPositionQuote = maxPositionQuote_;
        slippageBps = slippageBps_;
    }

    // ------------------------------------------------------------------ callbacks

    /// @notice Buy base with `quoteIn` quote. Called by the callback proxy only.
    /// @param rvm_ Overwritten by Reactive Network with the requesting reactive contract.
    function buy(address rvm_, uint64 nonce_, uint256 quoteIn_, uint256 triggerPrice_, uint8 reason_)
        external
        onlyServiceProvider
        onlyCallbackSender(rvm_)
    {
        if (!_takeNonce(nonce_)) return;
        if (quoteIn_ == 0 || quoteIn_ > maxBuyQuote || quoteCost + quoteIn_ > maxPositionQuote) {
            return _skip(nonce_, SKIP_CAP);
        }
        if (quote.balanceOf(address(this)) < quoteIn_) return _skip(nonce_, SKIP_FUNDS);

        (uint256 rBase, uint256 rQuote) = reserves();
        // The brain decided on a price; refuse if the market ran away above it.
        uint256 limit = triggerPrice_ >= type(uint256).max / (BPS + slippageBps)
            ? type(uint256).max
            : (triggerPrice_ * (BPS + slippageBps)) / BPS;
        if (spotPrice() > limit) return _skip(nonce_, SKIP_PRICE_MOVED);

        uint256 expectedOut = getAmountOut(quoteIn_, rQuote, rBase);
        uint256 minOut = (expectedOut * (BPS - slippageBps)) / BPS;
        uint256 out = _swap(address(quote), address(base), quoteIn_, minOut);
        if (out == 0) return _skip(nonce_, SKIP_SWAP_FAILED);

        baseQty += out;
        quoteCost += quoteIn_;
        lastBuyPrice = (quoteIn_ * 1e18) / out;
        emit Bought(nonce_, reason_, quoteIn_, out, lastBuyPrice);
    }

    /// @notice Sell the whole position, but only if the proceeds beat cost by `minGainBps`.
    function sell(address rvm_, uint64 nonce_, uint256 triggerPrice_)
        external
        onlyServiceProvider
        onlyCallbackSender(rvm_)
    {
        triggerPrice_; // the brain's view, kept in the payload for the record
        if (!_takeNonce(nonce_)) return;
        uint256 qty = baseQty;
        if (qty == 0) return _skip(nonce_, SKIP_NOTHING_TO_SELL);

        (uint256 rBase, uint256 rQuote) = reserves();
        uint256 expectedOut = getAmountOut(qty, rBase, rQuote);
        uint256 floorOut = (quoteCost * (BPS + minGainBps)) / BPS;
        if (expectedOut < floorOut) return _skip(nonce_, SKIP_NOT_IN_GAIN);

        uint256 minOut = (expectedOut * (BPS - slippageBps)) / BPS;
        if (minOut < floorOut) minOut = floorOut; // the promise: never below cost + minGain
        uint256 out = _swap(address(base), address(quote), qty, minOut);
        if (out == 0) return _skip(nonce_, SKIP_SWAP_FAILED);

        int256 pnl = int256(out) - int256(quoteCost);
        realizedPnl += pnl;
        baseQty = 0;
        quoteCost = 0;
        lastBuyPrice = 0;
        emit Sold(nonce_, qty, out, pnl);
    }

    // ------------------------------------------------------------------ owner

    function setPaused(bool paused_) external onlyOwner {
        paused = paused_;
        emit Paused(paused_);
    }

    function setCaps(uint256 maxBuyQuote_, uint256 maxPositionQuote_, uint16 slippageBps_) external onlyOwner {
        require(slippageBps_ <= 1_000, "slippage");
        maxBuyQuote = maxBuyQuote_;
        maxPositionQuote = maxPositionQuote_;
        slippageBps = slippageBps_;
        emit CapsSet(maxBuyQuote_, maxPositionQuote_, slippageBps_);
    }

    /// @notice Withdraw free quote. Base held by an open position cannot be withdrawn here.
    function withdrawQuote(address to_, uint256 amount_) external onlyOwner {
        require(quote.transfer(to_, amount_), "transfer");
    }

    /// @notice Settles callback debt from this contract's native balance.
    function coverDebt() external {
        _coverDebt();
    }

    // ------------------------------------------------------------------ views

    function reserves() public view returns (uint256 rBase, uint256 rQuote) {
        (uint112 r0, uint112 r1,) = pair.getReserves();
        (rBase, rQuote) = baseIsToken0 ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
    }

    /// @notice Quote per base, 1e18-scaled, from reserves.
    function spotPrice() public view returns (uint256) {
        (uint256 rBase, uint256 rQuote) = reserves();
        return rBase == 0 ? 0 : (rQuote * 1e18) / rBase;
    }

    function getAmountOut(uint256 amountIn_, uint256 reserveIn_, uint256 reserveOut_) public pure returns (uint256) {
        if (amountIn_ == 0 || reserveIn_ == 0 || reserveOut_ == 0) return 0;
        uint256 inWithFee = amountIn_ * 997;
        return (inWithFee * reserveOut_) / (reserveIn_ * 1000 + inWithFee);
    }

    // ------------------------------------------------------------------ internal

    function _takeNonce(uint64 nonce_) internal returns (bool) {
        if (nonce_ <= lastNonce) {
            emit Skipped(nonce_, SKIP_DUPLICATE);
            return false;
        }
        lastNonce = nonce_;
        if (paused) {
            emit Skipped(nonce_, SKIP_PAUSED);
            return false;
        }
        return true;
    }

    function _skip(uint64 nonce_, uint8 code_) internal {
        emit Skipped(nonce_, code_);
    }

    function _swap(address tokenIn_, address tokenOut_, uint256 amountIn_, uint256 minOut_) internal returns (uint256) {
        IERC20Min(tokenIn_).approve(address(router), amountIn_);
        address[] memory path = new address[](2);
        path[0] = tokenIn_;
        path[1] = tokenOut_;
        try router.swapExactTokensForTokens(amountIn_, minOut_, path, address(this), block.timestamp) returns (
            uint256[] memory amounts
        ) {
            return amounts[1];
        } catch {
            IERC20Min(tokenIn_).approve(address(router), 0);
            return 0;
        }
    }
}
