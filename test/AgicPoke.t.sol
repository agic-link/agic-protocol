// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AgicVault} from "../src/AgicVault.sol";
import {PoolRegistry} from "../src/PoolRegistry.sol";
import {BaseTest} from "./BaseTest.sol";

/// @notice 免许可 harvest 与 poke（收敛式自动调仓）
contract AgicPokeTest is BaseTest {
    function setUp() public override {
        super.setUp();
        // 默认护栏：冷却 1 小时、单步 10%、至少多 25bps、单池最多 34%
        vm.prank(admin);
        vault.setPokeParams(0, 1_000, 25, 3_400);
    }

    function test_harvest_is_permissionless() public {
        _deposit(alice, 1_000e6);
        _rebalance(address(srcA), 1_000e6);
        srcA.simulateYield(100e6); // 10% 收益

        // 任意用户都能结算，费用只由链上状态决定
        vm.prank(bob);
        uint256 feeShares = vault.harvest();

        assertGt(feeShares, 0);
        assertEq(vault.accountedAssets(), vault.totalAssets());
        assertEq(vault.balanceOf(treasury), feeShares);
    }

    function test_poke_uses_idle_into_best_source() public {
        _deposit(alice, 1_000e6);
        srcA.setApyBps(300);
        srcB.setApyBps(500);

        vm.prank(bob);
        (address from, address to, uint256 amount) = vault.poke();

        assertEq(from, address(0));
        assertEq(to, address(srcB));
        assertEq(amount, 100e6); // 单步上限 10%
        assertEq(srcB.totalAssets(), 100e6);
    }

    function test_poke_moves_from_worst_to_best() public {
        _deposit(alice, 1_000e6);
        _rebalance(address(srcA), 1_000e6);

        srcA.setApyBps(200);
        srcB.setApyBps(500);

        vm.prank(bob);
        (address from, address to, uint256 amount) = vault.poke();

        assertEq(from, address(srcA));
        assertEq(to, address(srcB));
        assertEq(amount, 100e6);
        assertEq(srcB.totalAssets(), 100e6);
        assertEq(srcA.totalAssets(), 900e6);
    }

    function test_poke_skips_small_gain() public {
        _deposit(alice, 1_000e6);
        _rebalance(address(srcA), 1_000e6);

        srcA.setApyBps(490);
        srcB.setApyBps(500); // 只差 10bps，低于 minApyGainBps

        vm.prank(bob);
        (address from, address to, uint256 amount) = vault.poke();

        assertEq(from, address(0));
        assertEq(to, address(0));
        assertEq(amount, 0);
        assertEq(srcA.totalAssets(), 1_000e6);
    }

    function test_poke_ignores_unknown_apy() public {
        _deposit(alice, 1_000e6);
        _rebalance(address(srcA), 1_000e6);

        // 两个池都不报年化 → 不做任何事
        vm.prank(bob);
        (address from, address to, uint256 amount) = vault.poke();

        assertEq(from, address(0));
        assertEq(to, address(0));
        assertEq(amount, 0);
    }

    function test_poke_respects_source_share_cap() public {
        _deposit(alice, 1_000e6);
        srcA.setApyBps(100);
        srcB.setApyBps(600);

        // 单池最多 34%，需要多轮 poke 才能填满；填满后剩余闲置会流向次优但仍有额度的池
        for (uint256 i; i < 5; ++i) {
            vm.prank(bob);
            vault.poke();
        }

        assertEq(srcB.totalAssets(), 340e6);
        assertEq(srcA.totalAssets(), 100e6);
        assertEq(usdc.balanceOf(address(vault)), 560e6);
    }

    function test_poke_cooldown() public {
        _deposit(alice, 1_000e6);
        srcA.setApyBps(100);
        srcB.setApyBps(500);

        vm.prank(admin);
        vault.setPokeParams(1 hours, 1_000, 25, 3_400);
        vm.warp(block.timestamp + 1 hours);

        vm.prank(bob);
        vault.poke();

        vm.prank(bob);
        vm.expectRevert(AgicVault.RebalanceCooldown.selector);
        vault.poke();
    }

    function test_poke_blocked_when_paused() public {
        _deposit(alice, 1_000e6);
        srcA.setApyBps(100);
        srcB.setApyBps(500);

        vm.prank(guardian);
        vault.setDepositsPaused(true);

        vm.prank(bob);
        vm.expectRevert(AgicVault.PokeDisabled.selector);
        vault.poke();
    }

    function test_poke_respects_registry_cap() public {
        _deposit(alice, 1_000e6);
        srcA.setApyBps(100);
        srcB.setApyBps(600);

        vm.prank(operator);
        registry.setCap(address(vault), address(srcB), 50e6);

        vm.prank(bob);
        vault.poke();

        assertEq(srcB.totalAssets(), 50e6);
    }

    function test_poke_skips_exit_only_source() public {
        _deposit(alice, 1_000e6);
        srcA.setApyBps(100);
        srcB.setApyBps(600);

        vm.prank(operator);
        registry.setExitOnly(address(vault), address(srcB), true);

        // 利率最高的源被标为仅退出 → 资金只能进次优的 srcA
        vm.prank(bob);
        (address from, address to, uint256 amount) = vault.poke();

        assertEq(from, address(0));
        assertEq(to, address(srcA));
        assertEq(amount, 100e6);
        assertEq(srcB.totalAssets(), 0);
    }

    function test_set_poke_params_bounds() public {
        vm.prank(admin);
        vm.expectRevert(AgicVault.PokeParamTooHigh.selector);
        vault.setPokeParams(0, 5_000, 25, 3_400);
    }

    function test_poke_ranks_by_risk_weighted_apy() public {
        _deposit(alice, 1_000e6);
        srcA.setApyBps(400);
        srcB.setApyBps(600);

        // srcB 名义年化更高，但风险权重 50% → 有效 300bps，低于 srcA 的 400bps
        vm.prank(admin);
        registry.setRiskBps(address(vault), address(srcB), 5_000);

        vm.prank(bob);
        (address from, address to, uint256 amount) = vault.poke();

        assertEq(from, address(0));
        assertEq(to, address(srcA));
        assertEq(amount, 100e6);
    }

    function test_poke_skips_zero_risk_source() public {
        _deposit(alice, 1_000e6);
        srcA.setApyBps(400);
        srcB.setApyBps(600);

        vm.prank(admin);
        registry.setRiskBps(address(vault), address(srcB), 0);

        vm.prank(bob);
        (, address to,) = vault.poke();

        assertEq(to, address(srcA));
    }

    function test_registry_risk_bps_defaults_and_bounds() public {
        assertEq(registry.riskBpsOf(address(vault), address(srcA)), 10_000);

        vm.prank(admin);
        vm.expectRevert(PoolRegistry.RiskBpsTooHigh.selector);
        registry.setRiskBps(address(vault), address(srcA), 10_001);
    }
}
