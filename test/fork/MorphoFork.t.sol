// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {AgicVault} from "../../src/AgicVault.sol";
import {PoolRegistry} from "../../src/PoolRegistry.sol";
import {ERC4626Adapter} from "../../src/adapters/ERC4626Adapter.sol";

/// @notice Base 上真实 Morpho (MetaMorpho) 金库的存取验证
contract MorphoForkTest is Test {
    uint256 internal constant BASE_CHAIN_ID = 8453;
    address internal constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant GAUNTLET_USDC = 0xeE8F4eC5672F09119b96Ab6fB59C27E1b7e44b61;
    address internal constant STEAKHOUSE_HY_USDC = 0xBEEFA7B88064FeEF0cEe02AAeBBd95D30df3878F;
    address internal constant YEARN_OG_USDC = 0xef417a2512C5a41f69AE4e021648b69a7CdE5D03;

    address internal admin = makeAddr("admin");
    address internal alice = makeAddr("alice");
    address internal treasury = makeAddr("treasury");

    bool internal forked;
    PoolRegistry internal registry;
    AgicVault internal vault;
    ERC4626Adapter internal adapter;

    function setUp() public {
        string memory rpc = vm.envOr("BASE_RPC_URL", string(""));
        if (bytes(rpc).length == 0) return;
        vm.createSelectFork(rpc);
        require(block.chainid == BASE_CHAIN_ID, "not Base");
        forked = true;

        PoolRegistry registry_ = new PoolRegistry(admin);
        registry = registry_;
        vault = new AgicVault(IERC20(USDC), "AGIC USDC", "agUSDC", registry_, admin, treasury, 0);
        adapter = new ERC4626Adapter(address(vault), GAUNTLET_USDC);

        vm.startPrank(admin);
        registry.listPool(address(vault), address(adapter), type(uint96).max);
        vault.addSource(address(adapter));
        vm.stopPrank();
    }

    modifier onlyFork() {
        if (!forked) {
            vm.skip(true);
            return;
        }
        _;
    }

    function test_fork_morpho_deposit_and_redeem() public onlyFork {
        uint256 amount = 1_000e6;
        deal(USDC, alice, amount);
        vm.startPrank(alice);
        IERC20(USDC).approve(address(vault), amount);
        uint256 shares = vault.deposit(amount, alice);
        vm.stopPrank();

        AgicVault.RebalanceCall[] memory calls = new AgicVault.RebalanceCall[](1);
        calls[0] = AgicVault.RebalanceCall({source: address(adapter), delta: 800e6});
        vm.prank(admin);
        vault.rebalance(calls);

        assertGt(IERC20(GAUNTLET_USDC).balanceOf(address(adapter)), 0);
        assertApproxEqAbs(vault.totalAssets(), amount, 2);
        assertApproxEqAbs(vault.maxWithdraw(alice), amount, 2);

        vm.prank(alice);
        uint256 out = vault.redeem(shares, alice, alice);
        assertApproxEqAbs(out, amount, 1e6); // MetaMorpho 可能有微小退出损耗
    }

    /// @dev Steakhouse / Yearn 同样走 ERC4626Adapter，各跑一遍存→取
    function _roundTrip(address target) internal returns (uint256 out) {
        ERC4626Adapter source = new ERC4626Adapter(address(vault), target);
        vm.startPrank(admin);
        registry.listPool(address(vault), address(source), type(uint96).max);
        vault.addSource(address(source));
        vm.stopPrank();

        uint256 amount = 500e6;
        deal(USDC, alice, amount);
        vm.startPrank(alice);
        IERC20(USDC).approve(address(vault), amount);
        uint256 shares = vault.deposit(amount, alice);
        vm.stopPrank();

        AgicVault.RebalanceCall[] memory calls = new AgicVault.RebalanceCall[](1);
        calls[0] = AgicVault.RebalanceCall({source: address(source), delta: int256(amount)});
        vm.prank(admin);
        vault.rebalance(calls);

        assertGt(source.totalAssets(), 0, "source should hold assets");
        assertApproxEqAbs(vault.totalAssets(), amount, 2);

        vm.prank(alice);
        out = vault.redeem(shares, alice, alice);
    }

    function test_fork_steakhouse_high_yield_usdc() public onlyFork {
        uint256 out = _roundTrip(STEAKHOUSE_HY_USDC);
        assertApproxEqAbs(out, 500e6, 1e6);
    }

    function test_fork_yearn_og_usdc() public onlyFork {
        uint256 out = _roundTrip(YEARN_OG_USDC);
        assertApproxEqAbs(out, 500e6, 1e6);
    }
}
