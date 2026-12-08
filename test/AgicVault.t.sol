// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AgicVault} from "../src/AgicVault.sol";
import {BaseTest} from "./BaseTest.sol";

contract AgicVaultTest is BaseTest {
    function test_metadata() public view {
        assertEq(vault.name(), "AGIC USDC");
        assertEq(vault.symbol(), "agUSDC");
        assertEq(vault.asset(), address(usdc));
        assertEq(vault.decimals(), 12); // 6 + offset 6
        assertEq(vault.treasury(), treasury);
        assertEq(vault.performanceFeeBps(), 1_000);
        assertEq(vault.sources().length, 2);
    }

    function test_deposit_shares_and_assets() public {
        uint256 shares = _deposit(alice, 1_000e6);

        assertEq(vault.totalAssets(), 1_000e6);
        assertEq(vault.totalSupply(), shares);
        assertEq(vault.balanceOf(alice), shares);
        assertEq(vault.accountedAssets(), 1_000e6);
        assertEq(vault.previewRedeem(shares), 1_000e6);
    }

    function test_redeem_all_no_yield() public {
        uint256 shares = _deposit(alice, 1_000e6);

        vm.prank(alice);
        uint256 out = vault.redeem(shares, alice, alice);

        assertApproxEqAbs(out, 1_000e6, 1);
        assertEq(vault.totalSupply(), 0);
        assertEq(vault.totalAssets(), 0);
        assertEq(usdc.balanceOf(alice), 1_000_000e6);
    }

    function test_rebalance_moves_funds() public {
        _deposit(alice, 1_000e6);

        _rebalance(address(srcA), 600e6);
        _rebalance(address(srcB), 400e6);

        assertEq(usdc.balanceOf(address(vault)), 0);
        assertEq(srcA.totalAssets(), 600e6);
        assertEq(srcB.totalAssets(), 400e6);
        assertEq(vault.totalAssets(), 1_000e6);
    }

    function test_withdraw_pulls_from_sources() public {
        uint256 shares = _deposit(alice, 1_000e6);
        _rebalance(address(srcA), 700e6);
        _rebalance(address(srcB), 300e6);

        vm.prank(alice);
        uint256 out = vault.redeem(shares, alice, alice);

        assertApproxEqAbs(out, 1_000e6, 1);
        assertEq(srcA.totalAssets(), 0);
        assertEq(srcB.totalAssets(), 0);
    }

    /// @notice 拉总闸后：不能调仓、不能 harvest，但赎回必须照常
    function test_trading_halt_blocks_trading_but_not_redeem() public {
        uint256 shares = _deposit(alice, 1_000e6);
        _rebalance(address(srcA), 1_000e6);
        srcA.simulateYield(100e6);

        vm.prank(guardian);
        vault.setTradingHalted(true);
        assertTrue(vault.tradingHalted());

        AgicVault.RebalanceCall[] memory calls = _call(address(srcB), 100e6);
        vm.prank(operator);
        vm.expectRevert(AgicVault.TradingHalted.selector);
        vault.rebalance(calls);

        vm.expectRevert(AgicVault.TradingHalted.selector);
        vault.harvest();

        // 赎回不受影响
        vm.prank(alice);
        uint256 out = vault.redeem(shares, alice, alice);
        assertGt(out, 1_000e6);
    }

    /// @notice guardian 能拉闸，但只有 admin 能合闸
    function test_only_admin_can_lift_halt() public {
        vm.prank(guardian);
        vault.setTradingHalted(true);

        vm.prank(guardian);
        vm.expectRevert(AgicVault.NotAuthorized.selector);
        vault.setTradingHalted(false);

        vm.prank(admin);
        vault.setTradingHalted(false);
        assertFalse(vault.tradingHalted());
    }

    /// @notice 应急撤资：guardian 也能把一个池子的钱全部拉回 idle
    function test_emergency_withdraw_source_pulls_funds_back() public {
        _deposit(alice, 1_000e6);
        _rebalance(address(srcA), 1_000e6);
        assertEq(srcA.totalAssets(), 1_000e6);

        vm.prank(guardian);
        uint256 received = vault.emergencyWithdrawSource(address(srcA));

        assertEq(received, 1_000e6);
        assertEq(srcA.totalAssets(), 0);
        assertEq(usdc.balanceOf(address(vault)), 1_000e6);
        assertEq(vault.totalAssets(), 1_000e6);
    }

    function test_emergency_withdraw_rejects_unknown_source() public {
        vm.prank(guardian);
        vm.expectRevert(abi.encodeWithSelector(AgicVault.UnknownSource.selector, address(0xdead)));
        vault.emergencyWithdrawSource(address(0xdead));
    }

    /// @notice 救援函数只能救杂币，绝不能把用户的本金（asset）当杂币转走
    function test_rescue_token_refuses_underlying_asset() public {
        _deposit(alice, 1_000e6);

        vm.prank(admin);
        vm.expectRevert(AgicVault.NotAuthorized.selector);
        vault.rescueToken(address(usdc), admin, 1_000e6);
    }

    function test_rebalance_cap_enforced() public {        _deposit(alice, 1_000e6);
        vm.prank(operator);
        registry.setCap(address(vault), address(srcA), 500e6);

        AgicVault.RebalanceCall[] memory calls = _call(address(srcA), 600e6);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(AgicVault.CapExceeded.selector, address(srcA), uint256(500e6)));
        vault.rebalance(calls);
    }

    function test_exit_only_blocks_deposit_allows_withdraw() public {
        _deposit(alice, 1_000e6);
        _rebalance(address(srcA), 1_000e6);

        vm.prank(guardian);
        registry.setExitOnly(address(vault), address(srcA), true);

        AgicVault.RebalanceCall[] memory depositCalls = _call(address(srcA), 1e6);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(AgicVault.SourceExitOnly.selector, address(srcA)));
        vault.rebalance(depositCalls);

        _rebalance(address(srcA), -100e6);
        assertEq(srcA.totalAssets(), 900e6);
    }

    function test_guardian_cannot_reopen_exit_only() public {
        vm.prank(guardian);
        registry.setExitOnly(address(vault), address(srcA), true);

        vm.prank(guardian);
        vm.expectRevert();
        registry.setExitOnly(address(vault), address(srcA), false);
    }

    function test_deposits_paused_blocks_deposit_not_redeem() public {
        uint256 shares = _deposit(alice, 1_000e6);

        vm.prank(guardian);
        vault.setDepositsPaused(true);

        assertEq(vault.maxDeposit(alice), 0);
        vm.prank(alice);
        vm.expectRevert();
        vault.deposit(1e6, alice);

        vm.prank(alice);
        uint256 out = vault.redeem(shares, alice, alice);
        assertApproxEqAbs(out, 1_000e6, 1);
    }

    function test_only_admin_can_unpause() public {
        vm.prank(guardian);
        vault.setDepositsPaused(true);

        vm.prank(guardian);
        vm.expectRevert(abi.encodeWithSelector(AgicVault.NotAuthorized.selector));
        vault.setDepositsPaused(false);

        vm.prank(admin);
        vault.setDepositsPaused(false);
        assertFalse(vault.depositsPaused());
    }

    function test_harvest_charges_performance_fee() public {
        _deposit(alice, 1_000e6);
        _rebalance(address(srcA), 1_000e6);
        srcA.simulateYield(100e6);

        assertEq(vault.totalAssets(), 1_100e6);

        vm.prank(admin);
        uint256 feeShares = vault.harvest();

        assertGt(feeShares, 0);
        assertApproxEqAbs(vault.convertToAssets(vault.balanceOf(treasury)), 10e6, 1);
        assertEq(vault.accountedAssets(), 1_100e6);
    }

    function test_harvest_twice_second_time_zero() public {
        _deposit(alice, 1_000e6);
        _rebalance(address(srcA), 1_000e6);
        srcA.simulateYield(100e6);

        vm.prank(admin);
        vault.harvest();

        vm.prank(admin);
        uint256 second = vault.harvest();

        assertEq(second, 0);
    }

    function test_harvest_loss_does_not_charge_fee() public {
        _deposit(alice, 1_000e6);
        _rebalance(address(srcA), 1_000e6);
        srcA.simulateLoss(200e6);

        vm.prank(admin);
        uint256 feeShares = vault.harvest();

        assertEq(feeShares, 0);
        assertEq(vault.accountedAssets(), 1_000e6); // 保留高水位
    }

    function test_nav_drop_guard() public {
        _deposit(alice, 1_000e6);
        _rebalance(address(srcA), 1_000e6);
        srcA.setPenalty(2_000); // 20% 退出罚金

        AgicVault.RebalanceCall[] memory calls = _call(address(srcA), -100e6);
        vm.prank(operator);
        vm.expectRevert();
        vault.rebalance(calls);
    }

    function test_remove_source_requires_empty() public {
        _deposit(alice, 1_000e6);
        _rebalance(address(srcA), 500e6);

        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(AgicVault.SourceHasBalance.selector, address(srcA)));
        vault.removeSource(address(srcA));

        _rebalance(address(srcA), -500e6);
        vm.prank(admin);
        vault.removeSource(address(srcA));
        assertFalse(vault.isSource(address(srcA)));
        assertEq(vault.sources().length, 1);
    }

    function test_only_operator_can_rebalance() public {
        AgicVault.RebalanceCall[] memory calls = _call(address(srcA), 0);
        vm.prank(alice);
        vm.expectRevert();
        vault.rebalance(calls);
    }

    function test_deposit_cap() public {
        vm.prank(admin);
        vault.setDepositCap(500e6);

        vm.prank(alice);
        vault.deposit(500e6, alice);

        assertEq(vault.maxDeposit(alice), 0);
        vm.prank(alice);
        vm.expectRevert();
        vault.deposit(1e6, alice);
    }

    function test_share_transfer_is_composable() public {
        uint256 shares = _deposit(alice, 1_000e6);
        uint256 half = shares / 2;

        vm.prank(alice);
        vault.transfer(bob, half);

        assertEq(vault.balanceOf(bob), half);

        vm.prank(bob);
        uint256 bobOut = vault.redeem(half, bob, bob);
        assertApproxEqAbs(bobOut, 500e6, 1);

        uint256 aliceRest = vault.balanceOf(alice);
        vm.prank(alice);
        uint256 aliceOut = vault.redeem(aliceRest, alice, alice);
        assertApproxEqAbs(aliceOut, 500e6, 1);
    }

    function testFuzz_deposit_redeem(uint256 amount) public {
        amount = bound(amount, 1e6, 100_000e6);

        uint256 shares = _deposit(alice, amount);
        vm.prank(alice);
        uint256 out = vault.redeem(shares, alice, alice);

        assertLe(out, amount);
        assertGe(out + 1, amount);
    }
}
