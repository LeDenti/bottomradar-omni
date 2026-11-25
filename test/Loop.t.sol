// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test, Vm } from "forge-std/Test.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { LadderBrain } from "../src/LadderBrain.sol";
import { LadderVault } from "../src/LadderVault.sol";
import { TestToken } from "../src/TestToken.sol";
import { IUniswapV2Router02, IUniswapV2Factory, IUniswapV2Pair } from "../src/interfaces/IUniswapV2.sol";
import { MockSystem } from "./Mocks.sol";

/// @notice Full loop on a fork of Base Sepolia, against the real Uniswap V2 deployment:
///         swap -> Sync log -> brain.react() -> callback request -> proxy calls vault -> vault log -> brain.
///         Reactive Network itself is replaced by this harness (MockSystem at 0x8888...).
contract LoopTest is Test {
    address constant SYSTEM = 0x8888888888888888888888888888888888888888;
    address constant PROXY = 0x476F44b11F5C942c58f4c8E3d0300E5710743585; // Base Sepolia callback proxy
    IUniswapV2Router02 constant ROUTER = IUniswapV2Router02(0x1689E7B1F10000AE47eBfE339a4f69dECd19F602);
    uint256 constant CANDLE = 60;
    uint256 constant UNIT = 10e18; // 10 tUSD, BottomRadar's x1

    MockSystem sys;
    TestToken weth;
    TestToken usd;
    IUniswapV2Pair pair;
    LadderBrain brain;
    LadderVault vault;
    address trader = makeAddr("trader");
    uint256 handled; // callbacks already delivered

    function setUp() public {
        vm.createSelectFork("base_sepolia");
        vm.etch(SYSTEM, address(new MockSystem()).code);
        sys = MockSystem(payable(SYSTEM));

        weth = new TestToken("Test Wrapped Ether", "tWETH");
        usd = new TestToken("Test Dollar", "tUSD");
        pair = IUniswapV2Pair(IUniswapV2Factory(ROUTER.factory()).createPair(address(weth), address(usd)));

        weth.mint(address(this), 100e18);
        usd.mint(address(this), 300_000e18);
        weth.approve(address(ROUTER), type(uint256).max);
        usd.approve(address(ROUTER), type(uint256).max);
        ROUTER.addLiquidity(address(weth), address(usd), 100e18, 300_000e18, 0, 0, address(this), block.timestamp);

        bool baseIsToken0 = pair.token0() == address(weth);
        brain = new LadderBrain(
            block.chainid,
            address(pair),
            baseIsToken0,
            CANDLE,
            UNIT,
            LadderBrain.Rule({
                rsiPeriod: 14, exitRsiX100: 6800, minGainBps: 200, reengageDropBps: 800, reengageMax: 3, reengageMult: 3
            }),
            _levels(),
            _mults()
        );
        vault = new LadderVault(
            IPayable(payable(PROXY)),
            address(brain),
            address(this),
            ROUTER,
            pair,
            address(weth),
            address(usd),
            200,
            1_000e18,
            2_000e18,
            100
        );
        usd.mint(address(vault), 1_000e18);
        brain.setVault(address(vault));

        weth.mint(trader, 1_000e18);
        usd.mint(trader, 3_000_000e18);
        vm.startPrank(trader);
        weth.approve(address(ROUTER), type(uint256).max);
        usd.approve(address(ROUTER), type(uint256).max);
        vm.stopPrank();
        vm.recordLogs();
    }

    // ------------------------------------------------------------ harness

    /// @dev Example parameters (not the settings of my bots): RSI 30 / 20 / 12, sizes x1 / x2 / x4.
    function _levels() internal pure returns (uint16[] memory l) {
        l = new uint16[](3);
        (l[0], l[1], l[2]) = (3000, 2000, 1200);
    }

    function _mults() internal pure returns (uint8[] memory m) {
        m = new uint8[](3);
        (m[0], m[1], m[2]) = (1, 2, 4);
    }

    function _trade(bool sellBase_, uint256 amount_) internal {
        address[] memory path = new address[](2);
        (path[0], path[1]) = sellBase_ ? (address(weth), address(usd)) : (address(usd), address(weth));
        vm.prank(trader);
        ROUTER.swapExactTokensForTokens(amount_, 0, path, trader, block.timestamp);
        _pump(true);
    }

    /// @dev Deliver recorded logs to the brain, then pending callbacks to the vault, until quiet.
    function _pump(bool deliverCallbacks_) internal {
        for (uint256 round = 0; round < 10; round++) {
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 i = 0; i < logs.length; i++) {
                if (logs[i].emitter != address(pair) && logs[i].emitter != address(vault)) continue;
                _react(logs[i]);
            }
            if (!deliverCallbacks_ || handled == sys.callbackCount()) return;
            while (handled < sys.callbackCount()) _deliver(handled++);
        }
    }

    function _react(Vm.Log memory l_) internal {
        uint256[4] memory t;
        for (uint256 j = 0; j < l_.topics.length; j++) t[j] = uint256(l_.topics[j]);
        IReactive.LogRecord memory rec = IReactive.LogRecord({
            chainId: block.chainid,
            contractAddress: l_.emitter,
            topic0: t[0],
            topic1: t[1],
            topic2: t[2],
            topic3: t[3],
            data: l_.data,
            blockNumber: block.number,
            opCode: l_.topics.length,
            blockHash: 0,
            txHash: 0,
            logIndex: 0
        });
        if (!sys.isSubscribed(block.chainid, l_.emitter, t[0])) return;
        vm.prank(SYSTEM);
        brain.react(rec);
    }

    function _deliver(uint256 i_) internal {
        ISystemContract.CallbackConfiguration_V_1_0 memory c = sys.callbackAt(i_);
        bytes memory p = c.payload;
        // Reactive Network overwrites the first argument with the requesting reactive contract.
        bytes32 rvm = bytes32(uint256(uint160(address(brain))));
        assembly { mstore(add(p, 36), rvm) }
        vm.prank(PROXY);
        (bool ok,) = c.recipient.call{ gas: c.gasLimit }(p);
        assertTrue(ok, "callback reverted");
    }

    function _nextCandle() internal {
        vm.warp(block.timestamp + CANDLE);
    }

    /// @dev One falling candle: a trader dumps `bps` of the pool's base reserve.
    function _down(uint256 bps_) internal {
        _nextCandle();
        (uint112 r0, uint112 r1,) = pair.getReserves();
        uint256 rBase = pair.token0() == address(weth) ? r0 : r1;
        _trade(true, (rBase * bps_) / 10_000);
    }

    function _up(uint256 bps_) internal {
        _nextCandle();
        (uint112 r0, uint112 r1,) = pair.getReserves();
        uint256 rQuote = pair.token0() == address(weth) ? r1 : r0;
        _trade(false, (rQuote * bps_) / 10_000);
    }

    // ------------------------------------------------------------ tests

    /// @dev Swap 1 opens candle 1; swap k closes candle k-1. RSI(14) needs 14 changes = 15 closes.
    function test_rsiNeedsFourteenChanges() public {
        for (uint256 i = 0; i < 15; i++) _down(100);
        assertFalse(brain.rsiReady(), "ready too soon");
        _down(100);
        assertTrue(brain.rsiReady(), "not ready");
        assertLt(brain.rsiX100(), 500, "straight fall should give RSI near 0");
    }

    function test_ladderBuysOncePerLevelAndMirrorsFills() public {
        for (uint256 i = 0; i < 16; i++) _down(100);
        // One straight fall crosses all three levels at once: x1 + x2 + x4 = 7 units.
        assertEq(brain.levelsHit(), 0x07, "all levels");
        assertEq(vault.quoteCost(), 7 * UNIT, "ladder size");
        assertEq(brain.baseQty(), vault.baseQty(), "mirror qty");
        assertEq(brain.quoteCost(), vault.quoteCost(), "mirror cost");
        uint256 cost = vault.quoteCost();
        _down(100);
        _down(100);
        assertEq(vault.quoteCost(), cost, "levels fire once");
    }

    function test_reengagesUnderLastFillUpToTheCap() public {
        for (uint256 i = 0; i < 16; i++) _down(100);
        uint256 cost0 = vault.quoteCost();
        uint256 last = vault.lastBuyPrice();
        // fall ~11 % in one go: one re-engagement of x3
        _down(600);
        assertEq(vault.quoteCost(), cost0 + 3 * UNIT, "x3 rebuy");
        assertLt(vault.lastBuyPrice(), (last * 9200) / 10_000, "rebuy under -8 %");
        for (uint256 i = 0; i < 8; i++) _down(600);
        assertEq(brain.reengaged(), 3, "max three");
        assertEq(vault.quoteCost(), cost0 + 9 * UNIT, "three rebuys only");
    }

    function test_exitsOnlyAboveCostAndExitRsi() public {
        for (uint256 i = 0; i < 16; i++) _down(100);
        uint256 cost = vault.quoteCost();
        // a strong bounce: RSI rises well before price is back above cost
        for (uint256 i = 0; i < 3; i++) _up(50);
        assertGt(vault.baseQty(), 0, "must hold while under water");
        for (uint256 i = 0; i < 30 && vault.baseQty() > 0; i++) _up(200);
        assertEq(vault.baseQty(), 0, "sold");
        assertGe(vault.realizedPnl(), int256((cost * 200) / 10_000), "at least +2 %");
        assertEq(brain.baseQty(), 0, "mirror reset");
        assertEq(brain.levelsHit(), 0, "levels re-armed");
    }

    function test_lostCallbackIsRetriedWithSameNonceAndRunsOnce() public {
        for (uint256 i = 0; i < 16; i++) {
            _nextCandle();
            address[] memory path = new address[](2);
            (path[0], path[1]) = (address(weth), address(usd));
            vm.prank(trader);
            ROUTER.swapExactTokensForTokens(3e18, 0, path, trader, block.timestamp);
            _pump(false); // Reactive "loses" the callbacks
        }
        (uint64 nonce,,,,,,) = brain.pending();
        assertEq(nonce, 1, "pending order");
        assertEq(sys.callbackCount(), 1, "one request");

        vm.warp(block.timestamp + 91);
        address[] memory p2 = new address[](2);
        (p2[0], p2[1]) = (address(weth), address(usd));
        vm.prank(trader);
        ROUTER.swapExactTokensForTokens(1e15, 0, p2, trader, block.timestamp);
        _pump(false);
        assertEq(sys.callbackCount(), 2, "retried");
        assertEq(sys.callbackAt(1).payload.length, sys.callbackAt(0).payload.length, "same order");

        // both copies finally arrive: the vault must buy once
        _pump(true);
        assertEq(vault.lastNonce(), 1, "one nonce consumed");
        assertEq(vault.quoteCost(), 7 * UNIT, "bought once");
        (uint64 still,,,,,,) = brain.pending();
        assertEq(still, 0, "pending cleared");
    }

    function test_vaultRejectsAnyoneButTheProxyAndTheBrain() public {
        vm.expectRevert();
        vault.buy(address(brain), 1, UNIT, type(uint256).max, 1);

        vm.prank(PROXY);
        vm.expectRevert();
        vault.buy(makeAddr("other reactive"), 1, UNIT, type(uint256).max, 1);

        IReactive.LogRecord memory rec;
        vm.expectRevert();
        brain.react(rec);
    }

    /// forge-config: default.fuzz.runs = 256
    /// @notice The vault's promise, fuzzed: whatever the market does, a sale returns at least cost + minGainBps.
    function testFuzz_vaultNeverSellsUnderCostPlusMinGain(uint96 buyQuote_, uint96 moveQuote_, bool up_) public {
        uint256 buyQuote = bound(uint256(buyQuote_), 1e18, 1_000e18);
        uint256 move = bound(uint256(moveQuote_), 1e15, 200_000e18);
        vm.prank(PROXY);
        vault.buy(address(brain), 1, buyQuote, type(uint256).max, 1);
        uint256 cost = vault.quoteCost();
        address[] memory path = new address[](2);
        if (up_) (path[0], path[1]) = (address(usd), address(weth));
        else (path[0], path[1]) = (address(weth), address(usd));
        vm.prank(trader);
        ROUTER.swapExactTokensForTokens(up_ ? move : move / 3000, 0, path, trader, block.timestamp);

        uint256 before = usd.balanceOf(address(vault));
        vm.prank(PROXY);
        vault.sell(address(brain), 2, 0);
        uint256 got = usd.balanceOf(address(vault)) - before;
        if (vault.baseQty() == 0) assertGe(got, (cost * 10_200) / 10_000, "sold under cost + 2 %");
        else assertEq(got, 0, "skipped but paid out");
    }
}
