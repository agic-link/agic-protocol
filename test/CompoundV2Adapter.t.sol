// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {CompoundV2Adapter} from "../src/adapters/CompoundV2Adapter.sol";
import {BaseTest} from "./BaseTest.sol";
import {MockCToken} from "./mocks/MockCToken.sol";

contract CompoundV2AdapterTest is BaseTest {
    MockCToken internal cToken;
    CompoundV2Adapter internal adapter;

    function setUp() public override {
        super.setUp();

        // USDC 6 位；Compound V2 初始 exchangeRate 约定为 2e14
        cToken = new MockCToken(address(usdc), 2e14);
        adapter = new CompoundV2Adapter(address(vault), address(cToken), address(usdc));

        vm.startPrank(admin);
        registry.listPool(address(vault), address(adapter), type(uint96).max);
        vault.addSource(address(adapter));
        vm.stopPrank();
    }

    function test_deposit_yield_withdraw() public {
        _deposit(alice, 1_000e6);
        _rebalance(address(adapter), 600e6);

        assertGt(cToken.balanceOf(address(adapter)), 0);
        assertApproxEqAbs(adapter.totalAssets(), 600e6, 1);
        assertEq(vault.totalAssets(), 1_000e6);

        cToken.simulateYield(1_000); // +10%
        cToken.simulateCashIn(60e6); // 利息对应现金流入，否则取款受 cash 限制
        assertApproxEqAbs(adapter.totalAssets(), 660e6, 1_000);
        assertApproxEqAbs(vault.totalAssets(), 1_060e6, 1_000);

        uint256 shares = vault.balanceOf(alice);
        vm.prank(alice);
        uint256 out = vault.redeem(shares, alice, alice);
        assertApproxEqAbs(out, 1_060e6, 2_000);
    }

    function test_max_withdraw_limited_by_cash() public {
        _deposit(alice, 1_000e6);
        _rebalance(address(adapter), 600e6);

        cToken.simulateCashDrop(500e6);
        assertEq(adapter.maxWithdraw(), 100e6);
    }

    function test_only_vault() public {
        vm.expectRevert(abi.encodeWithSelector(CompoundV2Adapter.OnlyVault.selector));
        adapter.deposit(1e6);
    }

    function test_asset_mismatch_rejected() public {
        MockCToken other = new MockCToken(address(usdc), 2e14);
        vm.expectRevert(abi.encodeWithSelector(CompoundV2Adapter.AssetMismatch.selector));
        new CompoundV2Adapter(address(vault), address(other), address(0xBEEF));
    }
}
