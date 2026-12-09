// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MockYieldSource} from "./mocks/MockYieldSource.sol";
import {RiskWeightedStrategy} from "../src/strategy/RiskWeightedStrategy.sol";

/// @notice 配比 = 风险权重归一化，与 APY 无关
contract RiskWeightedStrategyTest is BaseTest {
    RiskWeightedStrategy internal strategy;
    MockYieldSource internal srcC;

    address[] internal srcs;

    function setUp() public override {
        super.setUp();

        srcC = new MockYieldSource(address(usdc), address(vault));
        vm.startPrank(admin);
        registry.listPool(address(vault), address(srcC), uint96(CAP));
        vault.addSource(address(srcC));
        registry.setRiskBps(address(vault), address(srcA), 10_000);
        registry.setRiskBps(address(vault), address(srcB), 5_000);
        registry.setRiskBps(address(vault), address(srcC), 2_500);
        vm.stopPrank();

        srcs = [address(srcA), address(srcB), address(srcC)];

        strategy = new RiskWeightedStrategy(registry, admin);
    }

    function _targets() private view returns (uint16[] memory) {
        return strategy.targets(address(vault), srcs);
    }

    function test_targetsAreNormalizedRisk() public view {
        uint16[] memory out = _targets();
        // 10000 / 17500 = 5714, 5000 / 17500 = 2857, 2500 / 17500 = 1428
        assertEq(out[0], 5_714, "highest risk gets biggest share");
        assertEq(out[1], 2_857, "half the risk, half the share");
        assertEq(out[2], 1_428, "lowest risk gets smallest share");
    }

    function test_shareScalesWithRisk_only() public {
        // 抬高 srcC 风险 -> 份额上升
        vm.prank(admin);
        registry.setRiskBps(address(vault), address(srcC), 10_000);

        uint16[] memory out = _targets();
        // 10000 / 25000 = 4000 each
        assertEq(out[0], 4_000);
        assertEq(out[1], 2_000);
        assertEq(out[2], 4_000);
    }

    function test_zeroRiskGetsNothing() public {
        vm.prank(admin);
        registry.setRiskBps(address(vault), address(srcB), 0);

        uint16[] memory out = _targets();
        assertEq(out[1], 0, "risk 0 -> target 0");
        // 10000/12500 = 8000, 2500/12500 = 2000
        assertEq(out[0], 8_000);
        assertEq(out[2], 2_000);
    }

    function test_allZeroRisk_returnsZeros() public {
        vm.startPrank(admin);
        registry.setRiskBps(address(vault), address(srcA), 0);
        registry.setRiskBps(address(vault), address(srcB), 0);
        registry.setRiskBps(address(vault), address(srcC), 0);
        vm.stopPrank();

        uint16[] memory out = _targets();
        assertEq(out.length, 3);
        assertEq(out[0] + out[1] + out[2], 0, "no risk configured -> no allocation");
    }

    function test_vaultAllocatesByRisk() public {
        // 单池上限 50%（合约硬顶），所以风险归一化后每池都 <= 50% 才不会被截断
        vm.startPrank(admin);
        vault.setPokeParams(1 hours, 1_000, 25, vault.MAX_SOURCE_SHARE_BPS());
        vault.setAllocBuffer(0);
        vault.setStrategy(address(strategy));
        registry.setRiskBps(address(vault), address(srcA), 5_000);
        registry.setRiskBps(address(vault), address(srcB), 5_000);
        registry.setRiskBps(address(vault), address(srcC), 2_500);
        vm.stopPrank();

        _deposit(alice, 1_000_000e6);

        assertApproxEqAbs(srcA.totalAssets(), 400_000e6, 4, "A: 40%");
        assertApproxEqAbs(srcB.totalAssets(), 400_000e6, 4, "B: 40%");
        assertApproxEqAbs(srcC.totalAssets(), 200_000e6, 4, "C: 20%");
        assertApproxEqAbs(usdc.balanceOf(address(vault)), 0, 4, "fully deployed");
    }
}
