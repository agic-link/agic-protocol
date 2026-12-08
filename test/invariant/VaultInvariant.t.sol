// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";

import {AgicVault} from "../../src/AgicVault.sol";
import {BaseTest} from "../BaseTest.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {MockYieldSource} from "../mocks/MockYieldSource.sol";

contract VaultHandler is Test {
    AgicVault internal vault;
    MockERC20 internal usdc;
    MockYieldSource internal srcA;
    MockYieldSource internal srcB;
    address internal operator;
    address internal feeManager;
    address internal alice;
    address internal bob;

    constructor(
        AgicVault vault_,
        MockERC20 usdc_,
        MockYieldSource srcA_,
        MockYieldSource srcB_,
        address operator_,
        address feeManager_,
        address alice_,
        address bob_
    ) {
        vault = vault_;
        usdc = usdc_;
        srcA = srcA_;
        srcB = srcB_;
        operator = operator_;
        feeManager = feeManager_;
        alice = alice_;
        bob = bob_;
    }

    function deposit(uint256 userSeed, uint256 amount) external {
        address user = userSeed % 2 == 0 ? alice : bob;
        amount = bound(amount, 1e6, 20_000e6);
        if (usdc.balanceOf(user) < amount) return;
        vm.prank(user);
        try vault.deposit(amount, user) {} catch {}
    }

    function redeem(uint256 userSeed, uint256 sharesSeed) external {
        address user = userSeed % 2 == 0 ? alice : bob;
        uint256 balance = vault.balanceOf(user);
        if (balance == 0) return;
        uint256 shares = bound(sharesSeed, 1, balance);
        vm.prank(user);
        try vault.redeem(shares, user, user) {} catch {}
    }

    function rebalance(uint256 sourceSeed, uint256 amountSeed, bool isDeposit) external {
        address source = sourceSeed % 2 == 0 ? address(srcA) : address(srcB);
        uint256 amount = bound(amountSeed, 1e6, 10_000e6);

        AgicVault.RebalanceCall[] memory calls = new AgicVault.RebalanceCall[](1);
        calls[0] = AgicVault.RebalanceCall({source: source, delta: isDeposit ? int256(amount) : -int256(amount)});

        vm.prank(operator);
        try vault.rebalance(calls) {} catch {}
    }

    function harvest() external {
        vm.prank(feeManager);
        try vault.harvest() {} catch {}
    }

    function simulateYield(uint256 amount) external {
        amount = bound(amount, 1e6, 5_000e6);
        if (amount % 2 == 0) {
            srcA.simulateYield(amount);
        } else {
            srcB.simulateYield(amount);
        }
    }
}

contract VaultInvariantTest is BaseTest {
    VaultHandler internal handler;

    function setUp() public override {
        super.setUp();
        handler = new VaultHandler(vault, usdc, srcA, srcB, operator, admin, alice, bob);
        targetContract(address(handler));
    }

    /// @dev 所有份额按当前价格兑换出的资产不能超过 vault 实际资产
    function invariant_supply_backed_by_assets() public view {
        assertLe(vault.convertToAssets(vault.totalSupply()), vault.totalAssets() + 1);
    }

    /// @dev 记账基数不能超过实际资产（无亏损场景下）
    function invariant_accounted_not_exceed_assets() public view {
        assertLe(vault.accountedAssets(), vault.totalAssets() + 1);
    }

    /// @dev totalAssets 必须等于 idle + 各收益源之和
    function invariant_total_assets_components() public view {
        uint256 sum = usdc.balanceOf(address(vault)) + srcA.totalAssets() + srcB.totalAssets();
        assertEq(vault.totalAssets(), sum);
    }

    /// @dev 任何用户的份额都可被完整赎回（份额总量守恒）
    function invariant_shares_conserved() public view {
        assertEq(vault.balanceOf(alice) + vault.balanceOf(bob) + vault.balanceOf(treasury), vault.totalSupply());
    }
}
