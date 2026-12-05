// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test } from "forge-std/Test.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { BarqSpot } from "../src/spot/BarqSpot.sol";
import { MockSystem } from "./BarqHarness.sol";

contract SpotLogicTest is Test {
    address constant SYS = 0x8888888888888888888888888888888888888888;
    uint256 constant SWAP_T0 = uint256(keccak256("Swap(address,address,int256,int256,uint160,uint128,int24)"));
    uint256 constant FILLED_T0 = uint256(keccak256("Filled(uint256,uint8,uint256,uint256,uint256,uint256)"));
    uint256 constant FAILED_T0 = uint256(keccak256("Failed(uint256,uint8,uint256,uint256,bytes)"));
    uint256 constant UNWOUND_T0 = uint256(keccak256("Unwound(uint256,uint8,bool,uint256)"));
    address poolA = address(0xA1); address exA = address(0xA2);
    address poolB = address(0xB1); address exB = address(0xB2);
    BarqSpot spot; MockSystem sys;
    // sqrt prices for ~3,260 and ~30,000 USDC per ETH (token0 = USDC 6dp, token1 = WETH 18dp)
    uint160 constant SP_CHEAP = 1387650000000000000000000000000000;
    uint160 constant SP_RICH = 457400000000000000000000000000000;

    function setUp() public {
        vm.etch(SYS, address(new MockSystem()).code);
        sys = MockSystem(payable(SYS));
        spot = new BarqSpot(BarqSpot.Venue(84532, poolA, exA), BarqSpot.Venue(1301, poolB, exB), 500, 3e6, 5e14, 1_000_000, 0);
    }

    function _swap(uint256 chain, address pool, address sender, uint160 sp) internal {
        IReactive.LogRecord memory r;
        r.chainId = chain; r.contractAddress = pool; r.topic0 = SWAP_T0; r.topic1 = uint256(uint160(sender));
        r.data = abi.encode(int256(1), int256(-1), sp, uint128(1), int24(0));
        r.txHash = 0xabc;
        vm.prank(SYS); spot.react(r);
    }

    function _exec(uint256 chain, address ex, uint256 t0, uint256 id, uint8 side, bytes memory data) internal {
        IReactive.LogRecord memory r;
        r.chainId = chain; r.contractAddress = ex; r.topic0 = t0; r.topic1 = id; r.topic2 = side; r.data = data;
        vm.prank(SYS); spot.react(r);
    }

    function _status(uint256 id) internal view returns (uint8 s) { (BarqSpot.Status st,,,,,,,) = spot.arbs(id); s = uint8(st); }

    function test_GapTriggersBothLegs() public {
        _swap(84532, poolA, address(0x1234), SP_CHEAP);
        _swap(1301, poolB, address(0x1234), SP_RICH);
        assertEq(spot.activeArb(), 1);
        ISystemContract.CallbackConfiguration_V_1_0[] memory q = sys.drain();
        assertEq(q.length, 2);
        _exec(84532, exA, FILLED_T0, 1, 0, abi.encode(uint256(0), uint256(0), uint256(3e6), uint256(9e14)));
        _exec(1301, exB, FILLED_T0, 1, 1, abi.encode(uint256(0), uint256(0), uint256(5e14), uint256(15e6)));
        assertEq(_status(1), uint8(BarqSpot.Status.DONE));
        assertEq(spot.activeArb(), 0);
    }

    function test_OwnSwapsDoNotTrigger() public {
        _swap(84532, poolA, exA, SP_CHEAP);
        _swap(1301, poolB, exB, SP_RICH);
        assertEq(spot.activeArb(), 0, "Barq must ignore its own executors' swaps");
    }

    function test_SmallGapIgnored() public {
        _swap(84532, poolA, address(1), SP_CHEAP);
        _swap(1301, poolB, address(1), SP_CHEAP);
        assertEq(spot.activeArb(), 0);
    }

    function test_FailureUnwindsFilledSide() public {
        _swap(84532, poolA, address(1), SP_CHEAP);
        _swap(1301, poolB, address(1), SP_RICH);
        sys.drain();
        _exec(84532, exA, FILLED_T0, 1, 0, abi.encode(uint256(0), uint256(0), uint256(3e6), uint256(9e14)));
        _exec(1301, exB, FAILED_T0, 1, 1, abi.encode(uint256(0), uint256(0), bytes("x")));
        ISystemContract.CallbackConfiguration_V_1_0[] memory q = sys.drain();
        assertEq(q.length, 1, "one unwind sent");
        assertEq(q[0].chainId, 84532);
        _exec(84532, exA, UNWOUND_T0, 1, 0, abi.encode(true, uint256(3e6)));
        assertEq(_status(1), uint8(BarqSpot.Status.UNWOUND));
        assertEq(spot.activeArb(), 0);
    }

    function test_PriceMath() public view {
        uint256 p = spot.ethPriceE6(SP_CHEAP);
        assertGt(p, 3000e6); assertLt(p, 3500e6);
    }
}
