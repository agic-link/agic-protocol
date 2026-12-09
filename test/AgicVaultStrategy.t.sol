// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MockYieldSource} from "./mocks/MockYieldSource.sol";
import {TargetWeightStrategy} from "../src/strategy/TargetWeightStrategy.sol";

/// @notice 存款当场按策略铺进池子：不再留 idle、单池失败不影响整笔存款
/// @dev 目标权重必须 <= maxSourceShareBps(34%)，所以这里用 3 个池子凑满 100%：
///      34% + 33% + 33%。缓冲设为 0，方便断言精确值。
contract AgicVaultStrategyTest is BaseTest {
    TargetWeightStrategy internal strategy;
    MockYieldSource internal srcC;

    function setUp() public override {
        super.setUp();

        srcC = new MockYieldSource(address(usdc), address(vault));
        vm.startPrank(admin);
        registry.listPool(address(vault), address(srcC), uint96(CAP));
        vault.addSource(address(srcC));
        vault.setAllocBuffer(0);
        vm.stopPrank();

        strategy = new TargetWeightStrategy(admin);
        address[] memory srcs = new address[](3);
        srcs[0] = address(srcA);
        srcs[1] = address(srcB);
        srcs[2] = address(srcC);
        uint16[] memory bps = new uint16[](3);
        bps[0] = 3_400;
        bps[1] = 3_300;
        bps[2] = 3_300;
        vm.prank(admin);
        strategy.setTargets(address(vault), srcs, bps);

        vm.prank(admin);
        vault.setStrategy(address(strategy));
    }

    function test_deposit_allocatesImmediately() public {
        _deposit(alice, 1_000_000e6);

        assertEq(srcA.totalAssets(), 340_000e6, "A gets 34%");
        assertEq(srcB.totalAssets(), 330_000e6, "B gets 33%");
        assertEq(srcC.totalAssets(), 330_000e6, "C gets 33%");
        assertEq(usdc.balanceOf(address(vault)), 0, "nothing left idle");
        assertApproxEqAbs(vault.totalAssets(), 1_000_000e6, 2);
    }

    function test_deposit_topsUpToTarget() public {
        _deposit(alice, 1_000_000e6);
        _deposit(bob, 1_000_000e6);

        assertEq(srcA.totalAssets(), 680_000e6, "A at 34%");
        assertEq(srcB.totalAssets(), 660_000e6, "B at 33%");
        assertEq(srcC.totalAssets(), 660_000e6, "C at 33%");
        assertEq(usdc.balanceOf(address(vault)), 0, "still fully deployed");
    }

    function test_singleSourceFailure_doesNotRevertDeposit() public {
        srcA.setDepositRevert(true);

        _deposit(alice, 1_000_000e6);

        assertEq(srcA.totalAssets(), 0, "failed source gets nothing");
        assertEq(srcB.totalAssets(), 330_000e6, "other sources still funded");
        assertEq(srcC.totalAssets(), 330_000e6, "other sources still funded");
        assertEq(usdc.balanceOf(address(vault)), 340_000e6, "unspent stays in vault");
    }

    function test_noStrategy_leavesIdle() public {
        vm.prank(admin);
        vault.setStrategy(address(0));

        _deposit(alice, 1_000_000e6);

        assertEq(srcA.totalAssets(), 0);
        assertEq(usdc.balanceOf(address(vault)), 1_000_000e6, "all idle without strategy");
    }

    function test_allocate_catchesUpAfterWithdraw() public {
        _deposit(alice, 1_000_000e6);

        // 赎回会先从 srcA 抽走，比例被打破
        vm.prank(alice);
        vault.withdraw(300_000e6, alice, alice);
        assertLt(srcA.totalAssets(), 100_000e6, "A drained by withdrawal");

        _deposit(bob, 500_000e6);

        uint256 nav = vault.totalAssets();
        assertApproxEqRel(srcA.totalAssets(), (nav * 3_400) / 10_000, 0.01e18, "A back to 34%");
        assertApproxEqRel(srcB.totalAssets(), (nav * 3_300) / 10_000, 0.01e18, "B back to 33%");
        assertApproxEqRel(srcC.totalAssets(), (nav * 3_300) / 10_000, 0.01e18, "C back to 33%");
    }

    function test_setTargets_rejectsOverAllocation() public {
        address[] memory srcs = new address[](2);
        srcs[0] = address(srcA);
        srcs[1] = address(srcB);
        uint16[] memory bps = new uint16[](2);
        bps[0] = 6_000;
        bps[1] = 5_000;
        vm.prank(admin);
        vm.expectRevert(TargetWeightStrategy.BpsTooHigh.selector);
        strategy.setTargets(address(vault), srcs, bps);
    }
}
