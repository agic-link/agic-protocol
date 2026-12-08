// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {AgicVault} from "../src/AgicVault.sol";
import {PoolRegistry} from "../src/PoolRegistry.sol";
import {ERC4626Adapter} from "../src/adapters/ERC4626Adapter.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockERC4626} from "./mocks/MockERC4626.sol";

contract ERC4626AdapterTest is Test {
    MockERC20 internal usdc;
    MockERC4626 internal target;
    ERC4626Adapter internal adapter;
    PoolRegistry internal registry;
    AgicVault internal vault;

    address internal admin = makeAddr("admin");
    address internal alice = makeAddr("alice");

    function setUp() public {
        usdc = new MockERC20("USD Coin", "USDC", 6);
        registry = new PoolRegistry(admin);
        vault = new AgicVault(IERC20(address(usdc)), "AGIC USDC", "agUSDC", registry, admin, admin, 0);
        target = new MockERC4626(IERC20(address(usdc)));
        adapter = new ERC4626Adapter(address(vault), address(target));

        vm.startPrank(admin);
        registry.listPool(address(vault), address(adapter), type(uint96).max);
        vault.addSource(address(adapter));
        vm.stopPrank();

        usdc.mint(alice, 1_000_000e6);
        vm.prank(alice);
        usdc.approve(address(vault), type(uint256).max);
    }

    function _rebalance(uint256 amount) internal {
        AgicVault.RebalanceCall[] memory calls = new AgicVault.RebalanceCall[](1);
        calls[0] = AgicVault.RebalanceCall({source: address(adapter), delta: int256(amount)});
        vm.prank(admin);
        vault.rebalance(calls);
    }

    function test_deposit_and_yield() public {
        vm.prank(alice);
        uint256 shares = vault.deposit(1_000e6, alice);

        _rebalance(800e6);

        assertEq(target.balanceOf(address(adapter)), 800e6);
        assertEq(adapter.totalAssets(), 800e6);
        assertEq(vault.totalAssets(), 1_000e6);

        target.simulateYield(80e6);

        assertApproxEqAbs(adapter.totalAssets(), 880e6, 1);
        assertApproxEqAbs(vault.totalAssets(), 1_080e6, 1);

        vm.prank(alice);
        uint256 out = vault.redeem(shares, alice, alice);
        assertApproxEqAbs(out, 1_080e6, 2);
        assertLe(target.balanceOf(address(adapter)), 1);
    }

    function test_max_withdraw_is_zero_when_empty() public view {
        assertEq(adapter.maxWithdraw(), 0);
        assertEq(adapter.totalAssets(), 0);
    }

    function test_only_vault_can_deposit() public {
        vm.expectRevert(abi.encodeWithSelector(ERC4626Adapter.OnlyVault.selector));
        adapter.deposit(1e6);
    }

    function test_adapter_rejects_zero_address() public {
        vm.expectRevert(abi.encodeWithSelector(ERC4626Adapter.ZeroAddress.selector));
        new ERC4626Adapter(address(0), address(target));
    }

    function test_apy_is_zero_before_sampling() public view {
        assertEq(adapter.apyBps(), 0);
    }

    function test_apy_from_two_samples() public {
        // 先让底层池子有份额，否则份额价恒为 1
        vm.prank(alice);
        vault.deposit(1_000_000e6, alice);
        _rebalance(1_000_000e6);

        adapter.record(); // 第一次采样：只有基准，没有年化
        assertEq(adapter.apyBps(), 0);

        vm.expectRevert(abi.encodeWithSelector(ERC4626Adapter.ObservationTooSoon.selector));
        adapter.record();

        // 12 小时后资产涨了 0.1% → 年化远超上限，被裁剪到 MAX_OBSERVED_APY_BPS
        target.simulateYield(1_000e6);
        vm.warp(block.timestamp + 12 hours);
        adapter.record();

        uint256 apy = adapter.apyBps();
        assertGt(apy, 0);
        assertEq(apy, adapter.MAX_OBSERVED_APY_BPS());

        // 采样过期后视为未知
        vm.warp(block.timestamp + 37 hours);
        assertEq(adapter.apyBps(), 0);
    }

    function test_apy_zero_when_price_flat() public {
        adapter.record();
        vm.warp(block.timestamp + 12 hours);
        adapter.record();

        assertEq(adapter.apyBps(), 0);
    }
}
