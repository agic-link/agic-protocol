// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AgicVault} from "../src/AgicVault.sol";
import {PoolRegistry} from "../src/PoolRegistry.sol";
import {MockYieldSource} from "./mocks/MockYieldSource.sol";
import {BaseTest} from "./BaseTest.sol";

/// @notice 一次交易完成多池搬运：rebalanceTo（目标权重）与 rebalance 的顺序无关性
contract AgicRebalanceToTest is BaseTest {
    MockYieldSource internal srcC;

    function setUp() public override {
        super.setUp();
        srcC = new MockYieldSource(address(usdc), address(vault));
        vm.startPrank(admin);
        registry.listPool(address(vault), address(srcC), uint96(CAP));
        vault.addSource(address(srcC));
        vm.stopPrank();
    }

    function _to(address[] memory sources, uint16[] memory bps) internal {
        vm.prank(operator);
        vault.rebalanceTo(sources, bps);
    }

    function test_rebalance_to_sets_weights() public {
        _deposit(alice, 1_000e6);

        address[] memory sources = new address[](2);
        sources[0] = address(srcA);
        sources[1] = address(srcB);
        uint16[] memory bps = new uint16[](2);
        bps[0] = 6_000;
        bps[1] = 4_000;

        _to(sources, bps);

        assertEq(srcA.totalAssets(), 600e6);
        assertEq(srcB.totalAssets(), 400e6);
        assertEq(usdc.balanceOf(address(vault)), 0);
        assertEq(vault.totalAssets(), 1_000e6);
    }

    /// @dev 核心用例：从两个池全部撤出、一次性投进第三个池（原来需要两三次 poke）
    function test_rebalance_to_consolidates_in_one_tx() public {
        _deposit(alice, 1_000e6);
        _rebalance(address(srcA), 500e6);
        _rebalance(address(srcB), 500e6);

        address[] memory sources = new address[](3);
        sources[0] = address(srcA);
        sources[1] = address(srcB);
        sources[2] = address(srcC);
        uint16[] memory bps = new uint16[](3);
        bps[0] = 0;
        bps[1] = 0;
        bps[2] = 10_000;

        _to(sources, bps);

        assertEq(srcA.totalAssets(), 0);
        assertEq(srcB.totalAssets(), 0);
        assertEq(srcC.totalAssets(), 1_000e6);
    }

    /// @dev 存入写在撤资前面也应该成功（旧实现会因为 vault 没有现金而失败）
    function test_rebalance_is_order_independent() public {
        _deposit(alice, 1_000e6);
        _rebalance(address(srcA), 1_000e6);

        AgicVault.RebalanceCall[] memory calls = new AgicVault.RebalanceCall[](2);
        calls[0] = AgicVault.RebalanceCall({source: address(srcB), delta: 400e6}); // 先存入
        calls[1] = AgicVault.RebalanceCall({source: address(srcA), delta: -400e6}); // 后撤资

        vm.prank(operator);
        vault.rebalance(calls);

        assertEq(srcB.totalAssets(), 400e6);
        assertEq(srcA.totalAssets(), 600e6);
    }

    function test_rebalance_to_clamps_to_cap() public {
        _deposit(alice, 1_000e6);
        vm.prank(operator);
        registry.setCap(address(vault), address(srcB), 300e6);

        address[] memory sources = new address[](2);
        sources[0] = address(srcA);
        sources[1] = address(srcB);
        uint16[] memory bps = new uint16[](2);
        bps[0] = 2_000;
        bps[1] = 8_000;

        _to(sources, bps);

        assertEq(srcA.totalAssets(), 200e6);
        assertEq(srcB.totalAssets(), 300e6); // 被 cap 截断
        assertEq(usdc.balanceOf(address(vault)), 500e6); // 剩下的留在 idle
    }

    function test_rebalance_to_rejects_weights_over_10000() public {
        _deposit(alice, 1_000e6);

        address[] memory sources = new address[](2);
        sources[0] = address(srcA);
        sources[1] = address(srcB);
        uint16[] memory bps = new uint16[](2);
        bps[0] = 6_000;
        bps[1] = 5_000;

        vm.prank(operator);
        vm.expectRevert(AgicVault.WeightsTooHigh.selector);
        vault.rebalanceTo(sources, bps);
    }

    function test_rebalance_to_rejects_length_mismatch() public {
        _deposit(alice, 1_000e6);

        address[] memory sources = new address[](2);
        sources[0] = address(srcA);
        sources[1] = address(srcB);
        uint16[] memory bps = new uint16[](1);
        bps[0] = 5_000;

        vm.prank(operator);
        vm.expectRevert(AgicVault.LengthMismatch.selector);
        vault.rebalanceTo(sources, bps);
    }

    function test_rebalance_to_only_operator() public {
        _deposit(alice, 1_000e6);

        address[] memory sources = new address[](1);
        sources[0] = address(srcA);
        uint16[] memory bps = new uint16[](1);
        bps[0] = 5_000;

        vm.prank(alice);
        vm.expectRevert();
        vault.rebalanceTo(sources, bps);
    }

    function test_rebalance_to_respects_exit_only() public {
        _deposit(alice, 1_000e6);
        vm.prank(operator);
        registry.setExitOnly(address(vault), address(srcC), true);

        address[] memory sources = new address[](1);
        sources[0] = address(srcC);
        uint16[] memory bps = new uint16[](1);
        bps[0] = 5_000;

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(AgicVault.SourceExitOnly.selector, address(srcC)));
        vault.rebalanceTo(sources, bps);
    }
}
