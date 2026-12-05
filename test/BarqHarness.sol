// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test, Vm } from "forge-std/Test.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { Barq } from "../src/Barq.sol";
import { BarqPool } from "../src/BarqPool.sol";
import { BarqExecutor } from "../src/BarqExecutor.sol";
import { MockUSDC } from "../src/mocks/MockUSDC.sol";
import { BarqVault } from "../src/BarqVault.sol";
import { IBarqPool, IERC20Min, IBarqExecutor, Leg } from "../src/interfaces/IBarq.sol";

/// Stands in for Reactive's system contract: records subscriptions and callback requests.
contract MockSystem {
    struct Sub { uint256 chainId; address c; uint256 t0; }
    Sub[] public subs;
    ISystemContract.CallbackConfiguration_V_1_0[] internal _queue;

    function subscribe(uint256 chainId, address c, uint256 t0, uint256, uint256, uint256) external {
        subs.push(Sub(chainId, c, t0));
    }

    function unsubscribe(uint256, address, uint256, uint256, uint256, uint256) external {}

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 memory cfg) external {
        _queue.push(cfg);
    }

    function debt(address) external pure returns (uint256) { return 0; }

    function subCount() external view returns (uint256) { return subs.length; }

    function drain() external returns (ISystemContract.CallbackConfiguration_V_1_0[] memory out) {
        out = _queue;
        delete _queue;
    }

    receive() external payable {}
}

/// Stands in for a destination chain's callback proxy: injects the reactive sender into the payload.
contract MockProxy {
    function deliver(address recipient, bytes memory payload, address rvm) external returns (bool ok) {
        assembly { mstore(add(payload, 36), rvm) } // overwrite first arg (after 4-byte selector)
        (ok,) = recipient.call(payload);
    }

    function debt(address) external pure returns (uint256) { return 0; }
    receive() external payable {}
}

abstract contract BarqHarness is Test {
    address constant SYS = 0x8888888888888888888888888888888888888888;
    uint256 constant BASE = 84532;
    uint256 constant UNI = 1301;
    uint256 constant LASNA = 5318007;

    MockSystem sys;
    MockProxy proxyBase;
    MockProxy proxyUni;
    MockUSDC usdcBase;
    MockUSDC usdcUni;
    BarqPool poolBase;
    BarqPool poolUni;
    BarqExecutor execBase;
    BarqExecutor execUni;
    Barq barq;
    BarqVault vault;

    uint256 constant CAP = 500e6;

    // base surface: near expiry row then far expiry row, strikes 160/170/180/190, spot 175
    uint256[8] baseSurface = [uint256(19e6), 12e6, 7e6, 4e6, 25e6, 18.5e6, 13e6, 9e6];

    function setUp() public {
        vm.warp(1_765_000_000);
        MockSystem impl = new MockSystem();
        vm.etch(SYS, address(impl).code);
        sys = MockSystem(payable(SYS));

        proxyBase = new MockProxy();
        proxyUni = new MockProxy();
        usdcBase = new MockUSDC();
        usdcUni = new MockUSDC();

        uint64[2] memory exps = [uint64(block.timestamp + 7 days), uint64(block.timestamp + 30 days)];
        uint256[4] memory ks = [uint256(160e6), 170e6, 180e6, 190e6];
        poolBase = new BarqPool(IERC20Min(address(usdcBase)), "Base Sepolia", 175e6, CAP, 50, exps, ks);
        poolUni = new BarqPool(IERC20Min(address(usdcUni)), "Unichain Sepolia", 175e6, CAP, 50, exps, ks);
        usdcBase.mint(address(poolBase), 1_000_000e6);
        usdcUni.mint(address(poolUni), 1_000_000e6);

        execBase = new BarqExecutor(IPayable(payable(address(proxyBase))), IBarqPool(address(poolBase)));
        execUni = new BarqExecutor(IPayable(payable(address(proxyUni))), IBarqPool(address(poolUni)));
        usdcBase.mint(address(execBase), 50_000e6);
        usdcUni.mint(address(execUni), 50_000e6);

        vault = new BarqVault(IPayable(payable(address(proxyBase))), IERC20Min(address(usdcBase)), IBarqExecutor(address(execBase)));
        execBase.setVault(address(vault));

        barq = new Barq(
            Barq.Venue(BASE, address(poolBase), address(execBase)),
            Barq.Venue(UNI, address(poolUni), address(execUni)),
            Barq.Params({ minEdge: 1e6, qty: 1, slippageBps: 300, timeoutSecs: 30, gasLimit: 1_500_000, cap: CAP, impactBps: 50 }),
            [uint256(50_000e6), 50_000e6],
            address(vault)
        );
        vault.setBarq(address(barq));
        execBase.setBarq(address(barq));
        execUni.setBarq(address(barq));

        assertEq(sys.subCount(), 10);
    }

    // ------------------------------------------------------------ relay harness

    /// Feeds recorded logs from a chain into Barq, as Reactive would, then delivers any callbacks.
    function _pump(uint256 chainId) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            Vm.Log memory l = logs[i];
            if (!_subscribed(chainId, l.emitter, uint256(l.topics[0]))) continue;
            IReactive.LogRecord memory r;
            r.chainId = chainId;
            r.contractAddress = l.emitter;
            r.topic0 = uint256(l.topics[0]);
            if (l.topics.length > 1) r.topic1 = uint256(l.topics[1]);
            if (l.topics.length > 2) r.topic2 = uint256(l.topics[2]);
            if (l.topics.length > 3) r.topic3 = uint256(l.topics[3]);
            r.data = l.data;
            vm.prank(SYS);
            barq.react(r);
        }
    }

    function _subscribed(uint256 chainId, address c, uint256 t0) internal view returns (bool) {
        for (uint256 i = 0; i < sys.subCount(); i++) {
            (uint256 cid, address sc, uint256 st0) = sys.subs(i);
            if (cid == chainId && sc == c && st0 == t0) return true;
        }
        return false;
    }

    /// Delivers queued callbacks and feeds the resulting executor events back to Barq.
    function _deliverAll() internal returns (uint256 delivered) {
        for (uint256 round = 0; round < 400; round++) {
            ISystemContract.CallbackConfiguration_V_1_0[] memory q = sys.drain();
            if (q.length == 0) return delivered;
            for (uint256 i = 0; i < q.length; i++) {
                MockProxy p = q[i].chainId == BASE ? proxyBase : proxyUni;
                vm.recordLogs();
                bool ok = p.deliver(q[i].recipient, q[i].payload, address(barq));
                assertTrue(ok, "callback reverted");
                _pump(q[i].chainId);
                delivered++;
            }
        }
    }

    function _seedBoth() internal {
        vm.recordLogs();
        poolBase.setSurface(baseSurface);
        _pump(BASE);
        vm.recordLogs();
        poolUni.setSurface(baseSurface);
        _pump(UNI);
        assertEq(barq.seenMask(), 0xFFFF);
        assertEq(barq.activeArb(), 0, "flat surface must not trigger");
    }

    function _status(uint256 id) internal view returns (Barq.Status s) {
        (s,,,,,,,,,,) = barq.arbs(id);
    }
}
