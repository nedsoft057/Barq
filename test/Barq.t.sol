// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Vm } from "forge-std/Test.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { Barq } from "../src/Barq.sol";
import { Leg } from "../src/interfaces/IBarq.sol";
import { BarqHarness } from "./BarqHarness.sol";

contract BarqTest is BarqHarness {
    // ------------------------------------------------------------ tests

    function test_FlatSurfaceDoesNothing() public {
        _seedBoth();
        assertEq(barq.nextArbId(), 1);
    }

    function test_SameStrikeCreaseIsTradedAcrossChains() public {
        _seedBoth();
        // Unichain flow pushes the near 170 call up 3 USDC
        vm.recordLogs();
        poolUni.setQuote(0, 3, 6e6);
        _pump(UNI);

        assertEq(barq.activeArb(), 1);
        (, uint8 kind,,,,,,,,,) = barq.arbs(1);
        assertEq(kind, barq.KIND_SAME_STRIKE());

        _deliverAll();
        assertEq(uint8(_status(1)), uint8(Barq.Status.DONE));
        // Barq keeps firing until price impact closes the gap below minEdge
        uint256 longs = poolBase.longOf(address(execBase), 0, 3);
        assertGt(longs, 0);
        assertEq(poolUni.shortOf(address(execUni), 0, 3), longs, "legs must stay matched");
        assertLt(poolUni.premiumOf(0, 3) - poolBase.premiumOf(0, 3), 1e6, "gap closed below minEdge");
    }

    function test_ArbLocksProfitAtSettlement() public {
        _seedBoth();
        vm.recordLogs();
        poolUni.setQuote(0, 3, 6e6);
        _pump(UNI);
        _deliverAll();

        uint256 startA = 50_000e6;
        uint256 startB = 50_000e6;
        // whatever the settlement price, the pair pays back at least the edge
        uint256[3] memory prices = [uint256(150e6), 172e6, 260e6];
        uint256 firstTotal;
        for (uint256 i = 0; i < 3; i++) {
            uint256 snap = vm.snapshotState();
            poolBase.settle(0, prices[i]);
            poolUni.settle(0, prices[i]);
            poolBase.claim(address(execBase), 0, 3);
            poolUni.claim(address(execUni), 0, 3);
            uint256 total = usdcBase.balanceOf(address(execBase)) + usdcUni.balanceOf(address(execUni));
            // same-strike pair: long and short cancel at expiry, so profit is identical at every price
            assertGt(total, startA + startB, "must profit");
            if (i == 0) firstTotal = total;
            else assertEq(total, firstTotal, "profit must not depend on price");

            vm.revertToState(snap);
        }
    }

    function test_ButterflyCrease() public {
        _seedBoth();
        // Base far-expiry 180 call jumps to 17: 2*17 > 18.5 + 9
        vm.recordLogs();
        poolBase.setQuote(1, 2, 17e6);
        _pump(BASE);
        (, uint8 kind, uint8 e, uint8 k,,,,,,,) = barq.arbs(1);
        assertEq(kind, barq.KIND_BUTTERFLY());
        assertEq(e, 1);
        assertEq(k, 2);
        _deliverAll();
        assertEq(uint8(_status(1)), uint8(Barq.Status.DONE));
        uint256 body = poolBase.shortOf(address(execBase), 1, 2);
        assertGt(body, 0);
        assertEq(body % 2, 0, "body is always 2x");
    }

    function test_ButterflyNeverLosesAtExpiry() public {
        _seedBoth();
        vm.recordLogs();
        poolBase.setQuote(1, 2, 17e6);
        _pump(BASE);
        _deliverAll();
        uint256 start = 100_000e6;
        for (uint256 px = 140e6; px <= 220e6; px += 5e6) {
            uint256 snap = vm.snapshotState();
            poolBase.settle(1, px);
            poolUni.settle(1, px);
            for (uint8 k = 0; k < 4; k++) {
                poolBase.claim(address(execBase), 1, k);
                poolUni.claim(address(execUni), 1, k);
            }
            uint256 total = usdcBase.balanceOf(address(execBase)) + usdcUni.balanceOf(address(execUni));
            assertGt(total, start, "butterfly arb lost money at some price");
            vm.revertToState(snap);
        }
    }

    function test_CalendarCrease() public {
        _seedBoth();
        // both venues reprice the near 160 call above the far 160 call (26 > 25)
        barq.setPaused(true);
        vm.recordLogs();
        poolBase.setQuote(0, 0, 26e6);
        _pump(BASE);
        vm.recordLogs();
        poolUni.setQuote(0, 0, 26e6);
        _pump(UNI);
        barq.setPaused(false);
        barq.rescan();
        (, uint8 kind,, uint8 k,,,,,,,) = barq.arbs(1);
        assertEq(kind, barq.KIND_CALENDAR());
        assertEq(k, 0);
        _deliverAll();
        assertEq(uint8(_status(1)), uint8(Barq.Status.DONE));
    }

    function test_WidestCreaseWins() public {
        _seedBoth();
        // near 190 at 14 on Unichain breaks three rules; same-strike (14 - 4 = 10) is the widest
        vm.recordLogs();
        poolUni.setQuote(0, 3, 14e6);
        _pump(UNI);
        (, uint8 kind,,,,,,,,,) = barq.arbs(1);
        assertEq(kind, barq.KIND_SAME_STRIKE());
    }

    function test_FailedSideIsUnwound() public {
        _seedBoth();
        execUni.armChaos(true); // the sell on Unichain will fail
        vm.recordLogs();
        poolUni.setQuote(0, 3, 6e6);
        _pump(UNI);
        _deliverAll();

        assertEq(uint8(_status(1)), uint8(Barq.Status.UNWOUND));
        assertEq(poolBase.longOf(address(execBase), 0, 3), 0, "base long must be reversed");
        assertEq(poolUni.shortOf(address(execUni), 0, 3), 0);
        assertEq(barq.activeArb(), 0);
    }

    function test_OneChainArbAbortsCleanlyOnFailure() public {
        _seedBoth();
        // near 170 at 15 on Unichain: the butterfly's legs all land on Unichain
        execUni.armChaos(true);
        vm.recordLogs();
        poolUni.setQuote(0, 1, 15e6);
        _pump(UNI);
        (,,,, uint8 sides,,,,,,) = barq.arbs(1);
        assertEq(sides, 2, "single venue");
        _deliverAll();
        assertEq(uint8(_status(1)), uint8(Barq.Status.ABORTED));
        assertEq(barq.activeArb(), 0);
    }

    function test_SilentSideTimesOut() public {
        _seedBoth();
        vm.recordLogs();
        poolUni.setQuote(0, 3, 6e6);
        _pump(UNI);

        // deliver only the Base side; the Unichain callback is lost
        ISystemContract.CallbackConfiguration_V_1_0[] memory q = sys.drain();
        for (uint256 i = 0; i < q.length; i++) {
            if (q[i].chainId != BASE) continue;
            vm.recordLogs();
            proxyBase.deliver(q[i].recipient, q[i].payload, address(barq));
            _pump(BASE);
        }
        assertEq(uint8(_status(1)), uint8(Barq.Status.PENDING));

        // a cron tick after the deadline triggers the unwind
        vm.warp(block.timestamp + 31);
        IReactive.LogRecord memory cron;
        cron.chainId = LASNA;
        cron.contractAddress = 0x0000000000000000000000000000000000fffFfF;
        cron.topic0 = 0xb49937fb8970e19fd46d48f7e3fb00d659deac0347f79cd7cb542f0fc1503c70;
        vm.prank(SYS);
        barq.react(cron);
        assertEq(uint8(_status(1)), uint8(Barq.Status.UNWINDING));

        _deliverAll();
        assertEq(uint8(_status(1)), uint8(Barq.Status.UNWOUND));
        assertEq(poolBase.longOf(address(execBase), 0, 3), 0);
    }

    function test_SlippageFailureUnwinds() public {
        _seedBoth();
        vm.recordLogs();
        poolUni.setQuote(0, 3, 6e6);
        _pump(UNI);
        // someone else hits the Unichain quote before Barq's callback lands
        poolUni.setQuote(0, 3, 4e6);
        _deliverAll();
        assertEq(uint8(_status(1)), uint8(Barq.Status.UNWOUND));
    }

    function test_OnlyProxyAndBarqCanExecute() public {
        _seedBoth();
        vm.expectRevert();
        execBase.executeLegs(address(barq), 1, 0, new Leg[](0), 0);
    }

    function test_NoPingPongWhenImpactIsLarge() public {
        _seedBoth();
        // venues with 15% impact: trading a 1 USDC gap on a 26 USDC option would overshoot
        poolBase.setImpact(1500);
        poolUni.setImpact(1500);
        barq.setParams(Barq.Params({ minEdge: 1e6, qty: 1, slippageBps: 300, timeoutSecs: 30, gasLimit: 1_500_000, cap: CAP, impactBps: 1500 }));
        barq.setPaused(true);
        vm.recordLogs();
        poolBase.setQuote(0, 0, 26e6);
        _pump(BASE);
        vm.recordLogs();
        poolUni.setQuote(0, 0, 26e6);
        _pump(UNI);
        barq.setPaused(false);
        barq.rescan();
        assertEq(barq.nextArbId(), 1, "a crease thinner than its impact must be skipped");

        // a wide crease is traded, and the chain of arbs stops instead of oscillating
        vm.recordLogs();
        poolUni.setQuote(0, 3, 9e6);
        _pump(UNI);
        _deliverAll();
        assertLt(barq.nextArbId(), 6, "must converge, not ping-pong");
        assertEq(barq.activeArb(), 0);
    }

    function test_OnlySystemCanReact() public {
        IReactive.LogRecord memory r;
        vm.expectRevert();
        barq.react(r);
    }

    function test_ArbsChainUntilSurfaceIsFlat() public {
        _seedBoth();
        poolBase.setImpact(300); // 3% impact per unit
        poolUni.setImpact(300);
        Barq.Params memory p = Barq.Params({ minEdge: 1e6, qty: 1, slippageBps: 300, timeoutSecs: 30, gasLimit: 1_500_000, cap: CAP, impactBps: 300 });
        barq.setParams(p);
        vm.recordLogs();
        poolUni.setQuote(0, 1, 18e6);
        _pump(UNI);
        _deliverAll();
        assertGt(barq.nextArbId(), 2, "should fire repeated arbs");
        assertEq(barq.activeArb(), 0);
    }
}
