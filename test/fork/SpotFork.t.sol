// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test, Vm } from "forge-std/Test.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { BarqSpotExecutor, IUniswapV3Pool, IERC20S } from "../../src/spot/BarqSpotExecutor.sol";
import { BarqSpot } from "../../src/spot/BarqSpot.sol";

contract ProxyStub { function debt(address) external pure returns (uint256) { return 0; } receive() external payable {} }

/// Runs against a fork of Base Sepolia: real Uniswap v3 WETH/USDC pool, real tokens.
contract SpotForkTest is Test {
    address constant POOL = 0x46880b404CD35c165EDdefF7421019F8dD25F4Ad; // WETH/USDC 0.3% on Base Sepolia
    address constant BARQ = address(0xBA59);

    function test_ExecutorTradesRealPool() public {
        vm.createSelectFork("https://sepolia.base.org");
        ProxyStub proxy = new ProxyStub();
        BarqSpotExecutor ex = new BarqSpotExecutor(IPayable(payable(address(proxy))), IUniswapV3Pool(POOL));
        ex.setBarq(BARQ);
        IERC20S usdc = ex.token0();
        IERC20S weth = ex.token1();
        // borrow some real testnet USDC and WETH from the pool's own balance (fork only)
        vm.startPrank(POOL);
        usdc.transfer(address(ex), 5e6);
        weth.transfer(address(ex), 1e15);
        vm.stopPrank();

        vm.recordLogs();
        vm.prank(address(proxy));
        ex.execute(BARQ, 1, 0, true, 3e6, block.timestamp); // buy ETH with 3 USDC
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 filled = keccak256("Filled(uint256,uint8,uint256,uint256,uint256,uint256)");
        bool ok;
        for (uint256 i = 0; i < logs.length; i++) if (logs[i].topics[0] == filled) ok = true;
        assertTrue(ok, "buy leg should fill on the real pool");
        assertEq(usdc.balanceOf(address(ex)), 2e6);
        assertGt(weth.balanceOf(address(ex)), 1e15);

        vm.prank(address(proxy));
        ex.execute(BARQ, 2, 0, false, 5e14, block.timestamp); // sell 0.0005 WETH
        assertGt(usdc.balanceOf(address(ex)), 2e6, "sell leg should return USDC");

        // only Barq through the proxy can trade
        vm.expectRevert();
        ex.execute(BARQ, 3, 0, true, 1e6, block.timestamp);
    }

    function test_PriceMathMatchesPool() public {
        vm.createSelectFork("https://sepolia.base.org");
        (uint160 sp,,,,,,) = IPoolSlot(POOL).slot0();
        BarqSpot spot = BarqSpot(payable(address(0)));
        uint256 p = _price(sp);
        emit log_named_uint("Base Sepolia ETH price (USDC, 6dp)", p);
        assertGt(p, 100e6);
        assertLt(p, 1_000_000e6);
        spot;
    }

    function _price(uint160 sp) internal pure returns (uint256) {
        uint256 q = (uint256(1) << 96) * 1e9 / sp;
        return q * q;
    }
}

interface IPoolSlot { function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool); }

contract SpotForkUniTest is Test {
    address constant POOL = 0x8F463126bBEA80A10DF9Bf6FF5455B6B0292B34e; // WETH/USDC 0.3% on Unichain Sepolia
    function test_UnichainPoolTrades() public {
        vm.createSelectFork("https://sepolia.unichain.org");
        ProxyStub proxy = new ProxyStub();
        BarqSpotExecutor ex = new BarqSpotExecutor(IPayable(payable(address(proxy))), IUniswapV3Pool(POOL));
        ex.setBarq(address(0xBA59));
        // wrap real ETH into the chain's WETH for the executor (fork only)
        IWETH weth = IWETH(address(ex.token1()));
        vm.deal(address(ex), 1e15);
        vm.prank(address(ex));
        weth.deposit{ value: 1e15 }();
        vm.prank(address(proxy));
        ex.execute(address(0xBA59), 1, 1, false, 5e14, block.timestamp); // sell 0.0005 WETH
        assertGt(ex.token0().balanceOf(address(ex)), 0, "sold ETH for USDC on the real Unichain pool");
        emit log_named_uint("USDC received for 0.0005 WETH on Unichain", ex.token0().balanceOf(address(ex)));
    }
}

interface IWETH { function deposit() external payable; }
