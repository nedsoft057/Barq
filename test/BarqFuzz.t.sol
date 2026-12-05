// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { Barq } from "../src/Barq.sol";
import { BarqPool } from "../src/BarqPool.sol";
import { MockUSDC } from "../src/mocks/MockUSDC.sol";
import { BarqHarness, MockProxy } from "./BarqHarness.sol";

/// @notice Property tests: each one states a rule Barq must never break, and Foundry checks it
///         against hundreds of random markets, creases, failures and settlement prices.
contract BarqFuzzTest is BarqHarness {
    uint256 constant START = 100_000e6; // both executors together

    // ------------------------------------------------------------ helpers

    /// Puts one random crease on one venue: any series, any new price.
    function _crease(uint8 venue, uint8 e, uint8 k, uint256 price) internal {
        BarqPool pool = venue % 2 == 0 ? poolBase : poolUni;
        uint256 chain = venue % 2 == 0 ? BASE : UNI;
        vm.recordLogs();
        pool.setQuote(e % 2, k % 4, price);
        _pump(chain);
    }

    function _totalUsdc() internal view returns (uint256) {
        return usdcBase.balanceOf(address(execBase)) + usdcUni.balanceOf(address(execUni));
    }

    function _settleAndClaim(uint256 price) internal {
        for (uint8 e = 0; e < 2; e++) {
            poolBase.settle(e, price);
            poolUni.settle(e, price);
            for (uint8 k = 0; k < 4; k++) {
                poolBase.claim(address(execBase), e, k);
                poolUni.claim(address(execUni), e, k);
            }
        }
    }

    function _positions() internal view returns (uint256 longs, uint256 shorts) {
        for (uint8 e = 0; e < 2; e++) {
            for (uint8 k = 0; k < 4; k++) {
                longs += poolBase.longOf(address(execBase), e, k) + poolUni.longOf(address(execUni), e, k);
                shorts += poolBase.shortOf(address(execBase), e, k) + poolUni.shortOf(address(execUni), e, k);
            }
        }
    }

    function _terminal(Barq.Status s) internal pure returns (bool) {
        return s == Barq.Status.DONE || s == Barq.Status.UNWOUND || s == Barq.Status.ABORTED;
    }

    /// Delivers the first round of callbacks, dropping the chains in `dropMask` (bit 0 Base, bit 1 Unichain),
    /// as if those transactions never landed. Later rounds deliver normally.
    function _deliverDropping(uint8 dropMask) internal {
        ISystemContract.CallbackConfiguration_V_1_0[] memory q = sys.drain();
        for (uint256 i = 0; i < q.length; i++) {
            uint8 bit = q[i].chainId == BASE ? 1 : 2;
            if (dropMask & bit != 0) continue;
            MockProxy p = q[i].chainId == BASE ? proxyBase : proxyUni;
            vm.recordLogs();
            assertTrue(p.deliver(q[i].recipient, q[i].payload, address(barq)), "callback reverted");
            _pump(q[i].chainId);
        }
        _deliverAll();
    }

    function _cronTick() internal {
        IReactive.LogRecord memory cron;
        cron.chainId = LASNA;
        cron.contractAddress = 0x0000000000000000000000000000000000fffFfF;
        cron.topic0 = 0x04463f7c1651e6b9774d7f85c85bb94654e3c46ca79b0c16fb16d4183307b687;
        vm.prank(SYS);
        barq.react(cron);
    }

    // ------------------------------------------------------------ properties

    /// 1. Whatever crease Barq trades, and wherever the stock settles, it never ends with less USDC.
    function testFuzz_NeverLosesAtExpiry(uint8 venue, uint8 e, uint8 k, uint256 price, uint256 settle) public {
        price = bound(price, 1e6, 60e6);
        settle = bound(settle, 100e6, 300e6);
        _seedBoth();
        _crease(venue, e, k, price);
        _deliverAll();
        _settleAndClaim(settle);
        assertGe(_totalUsdc(), START, "an arb lost money at expiry");
    }

    /// 2. Every option Barq sells is matched by one it bought: total longs equal total shorts.
    function testFuzz_LegsAlwaysMatch(uint8 v1, uint8 e1, uint8 k1, uint256 p1, uint8 v2, uint8 e2, uint8 k2, uint256 p2)
        public
    {
        _seedBoth();
        _crease(v1, e1, k1, bound(p1, 1e6, 60e6));
        _deliverAll();
        _crease(v2, e2, k2, bound(p2, 1e6, 60e6));
        _deliverAll();
        (uint256 longs, uint256 shorts) = _positions();
        assertEq(longs, shorts, "unhedged position left open");
    }

    /// 3. Whatever mix of fills, failures and lost callbacks happens, every arb reaches a final state.
    function testFuzz_NeverStuck(uint8 venue, uint8 e, uint8 k, uint256 price, uint8 chaosMask, uint8 dropMask) public {
        _seedBoth();
        if (chaosMask & 1 != 0) execBase.armChaos(true);
        if (chaosMask & 2 != 0) execUni.armChaos(true);
        _crease(venue, e, k, bound(price, 1e6, 60e6));
        if (barq.nextArbId() == 1) return; // no crease worth trading

        _deliverDropping(dropMask % 4);
        vm.warp(block.timestamp + 31);
        _cronTick();
        _deliverAll();

        assertEq(barq.activeArb(), 0, "Barq stuck on an arb");
        for (uint256 id = 1; id < barq.nextArbId(); id++) {
            assertTrue(_terminal(_status(id)), "arb left unresolved");
        }
    }

    /// 4. Barq converges: it always stops, and when it stops nothing worth trading is left.
    /// @dev Fuzzing showed a huge crease against a low-impact pool can take 100+ one-unit arbs to close.
    ///      That is correct but slow and costly on Lasna; sizing each trade to the crease is the noted next step.
    function testFuzz_Converges(uint16 impact, uint8 venue, uint8 e, uint8 k, uint256 price) public {
        impact = uint16(bound(impact, 200, 3000));
        poolBase.setImpact(impact);
        poolUni.setImpact(impact);
        barq.setParams(
            Barq.Params({ minEdge: 1e6, qty: 1, slippageBps: 300, timeoutSecs: 30, gasLimit: 1_500_000, cap: CAP, impactBps: impact })
        );
        _seedBoth();
        _crease(venue, e, k, bound(price, 1e6, 40e6));
        _deliverAll();

        assertEq(barq.activeArb(), 0, "did not settle down");
        assertLt(barq.nextArbId(), 400, "never stopped trading");
        uint256 before = barq.nextArbId();
        barq.rescan();
        assertEq(barq.nextArbId(), before, "left a tradable crease behind");
    }

    /// 5. A surface that obeys every no-arbitrage rule never triggers a trade.
    function testFuzz_FairSurfaceIsQuiet(uint256 c0, uint256 d1, uint256 d2, uint256 d3, uint256 shift) public {
        // decreasing, convex calls: C(k+1) = C(k) - d, with shrinking steps
        d1 = bound(d1, 0, 15e6);
        d2 = bound(d2, 0, d1);
        d3 = bound(d3, 0, d2);
        c0 = bound(c0, d1 + d2 + d3 + 1e5, 80e6);
        shift = bound(shift, 0, 20e6); // far expiry worth at least the near one
        uint256[8] memory s;
        s[0] = c0;
        s[1] = c0 - d1;
        s[2] = c0 - d1 - d2;
        s[3] = c0 - d1 - d2 - d3;
        for (uint256 i = 0; i < 4; i++) s[4 + i] = s[i] + shift;

        vm.recordLogs();
        poolBase.setSurface(s);
        _pump(BASE);
        vm.recordLogs();
        poolUni.setSurface(s);
        _pump(UNI);
        assertEq(barq.nextArbId(), 1, "traded a fair surface");
    }

    /// 6. After a failed side is unwound, Barq holds no position on either chain.
    function testFuzz_UnwindLeavesNothingOpen(uint8 venue, uint8 e, uint8 k, uint256 price, bool failBase) public {
        _seedBoth();
        if (failBase) execBase.armChaos(true);
        else execUni.armChaos(true);
        _crease(venue, e, k, bound(price, 1e6, 60e6));
        if (barq.nextArbId() == 1) return;
        _deliverAll();

        Barq.Status s = _status(1);
        if (s == Barq.Status.UNWOUND || s == Barq.Status.ABORTED) {
            (uint256 longs, uint256 shorts) = _positions();
            assertEq(longs, 0, "long left open after unwind");
            assertEq(shorts, 0, "short left open after unwind");
        } else {
            // the armed side had no legs in this arb, so it simply filled
            assertEq(uint8(s), uint8(Barq.Status.DONE));
        }
    }
}
