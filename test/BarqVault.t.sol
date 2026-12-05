// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { BarqVault } from "../src/BarqVault.sol";
import { BarqHarness } from "./BarqHarness.sol";

contract BarqVaultTest is BarqHarness {
    address alice = address(0xA11CE);

    /// The Unichain executor reports its NAV; Barq relays it to the vault on Base; the operator initializes.
    function _initVault() internal {
        vm.recordLogs();
        execUni.pokeNav();
        _pump(UNI);
        _deliverAll();
        vault.initialize();
    }

    function _deposit(address who, uint256 amount) internal returns (uint256 shares) {
        usdcBase.mint(who, amount);
        vm.startPrank(who);
        usdcBase.approve(address(vault), amount);
        shares = vault.deposit(amount);
        vm.stopPrank();
    }

    function test_RemoteNavIsRelayedByBarq() public {
        assertEq(vault.remoteNav(), 0);
        vm.recordLogs();
        execUni.pokeNav();
        _pump(UNI);
        _deliverAll();
        assertEq(vault.remoteNav(), 50_000e6, "Unichain NAV should arrive on Base through Barq");
        assertGt(vault.remoteUpdatedAt(), 0);
    }

    function test_InitializeNeedsRemoteNav() public {
        vm.expectRevert(BarqVault.NotInitialized.selector);
        vault.initialize();
        _initVault();
        assertEq(vault.totalSupply(), 100_000e6, "operator shares = capital on both chains");
        assertEq(vault.sharePrice(), 1e6);
    }

    function test_DepositBeforeInitReverts() public {
        usdcBase.mint(alice, 1000e6);
        vm.startPrank(alice);
        usdcBase.approve(address(vault), 1000e6);
        vm.expectRevert(BarqVault.NotInitialized.selector);
        vault.deposit(1000e6);
        vm.stopPrank();
    }

    function test_DepositAndWithdraw() public {
        _initVault();
        uint256 shares = _deposit(alice, 1000e6);
        assertEq(shares, 1000e6, "1 share per USDC at launch");
        assertEq(usdcBase.balanceOf(address(execBase)), 51_000e6, "deposit becomes trading capital");

        vm.prank(alice);
        uint256 out = vault.withdraw(shares);
        assertEq(out, 1000e6);
        assertEq(usdcBase.balanceOf(alice), 1000e6);
        assertEq(vault.balanceOf(alice), 0);
        assertEq(vault.principalOf(alice), 0);
    }

    function test_DepositorsEarnFromArbs() public {
        _seedBoth();
        _initVault();
        _deposit(alice, 10_000e6);
        uint256 priceBefore = vault.sharePrice();

        vm.recordLogs();
        poolUni.setQuote(0, 3, 6e6);
        _pump(UNI);
        _deliverAll();

        assertGt(vault.sharePrice(), priceBefore, "share price must rise after Barq closes a crease");
        (, uint256 value, uint256 principal,,,) = vault.positionOf(alice);
        assertGt(value, principal, "depositor should be in profit");
    }

    function test_WithdrawLimitedToBaseLiquidity() public {
        _initVault();
        // the operator owns ~100k of value but only ~50k sits on Base
        uint256 all = vault.balanceOf(address(this));
        vm.expectRevert();
        vault.withdraw(all);
        // a withdrawal within Base liquidity works
        vault.withdraw(10_000e6);
    }

    function test_OnlyBarqCanReportRemote() public {
        vm.expectRevert();
        vault.reportRemote(address(barq), 1, 1);
        vm.prank(address(proxyBase));
        vm.expectRevert();
        vault.reportRemote(address(0xBAD), 1, 1);
    }

    function test_LateDepositorDoesNotStealProfit() public {
        _seedBoth();
        _initVault();
        _deposit(alice, 10_000e6);
        vm.recordLogs();
        poolUni.setQuote(0, 3, 6e6);
        _pump(UNI);
        _deliverAll();

        address bob = address(0xB0B);
        uint256 bobShares = _deposit(bob, 10_000e6);
        assertLt(bobShares, 10_000e6, "late depositor buys in at the higher share price");
        assertApproxEqAbs(vault.convertToAssets(bobShares), 10_000e6, 1, "and gets exactly what he paid");
    }
}
