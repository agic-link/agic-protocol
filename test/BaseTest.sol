// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {AgicVault} from "../../src/AgicVault.sol";
import {PoolRegistry} from "../../src/PoolRegistry.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockYieldSource} from "./mocks/MockYieldSource.sol";

abstract contract BaseTest is Test {
    MockERC20 internal usdc;
    PoolRegistry internal registry;
    AgicVault internal vault;
    MockYieldSource internal srcA;
    MockYieldSource internal srcB;

    address internal admin = makeAddr("admin");
    address internal guardian = makeAddr("guardian");
    address internal operator = makeAddr("operator");
    address internal treasury = makeAddr("treasury");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    uint256 internal constant CAP = 10_000_000e6;

    function setUp() public virtual {
        usdc = new MockERC20("USD Coin", "USDC", 6);
        registry = new PoolRegistry(admin);
        vault = new AgicVault(IERC20(address(usdc)), "AGIC USDC", "agUSDC", registry, admin, treasury, 1_000);

        srcA = new MockYieldSource(address(usdc), address(vault));
        srcB = new MockYieldSource(address(usdc), address(vault));

        vm.startPrank(admin);
        registry.grantRole(registry.OPERATOR_ROLE(), operator);
        registry.grantRole(registry.GUARDIAN_ROLE(), guardian);
        vault.grantRole(vault.OPERATOR_ROLE(), operator);
        vault.grantRole(vault.GUARDIAN_ROLE(), guardian);
        registry.listPool(address(vault), address(srcA), uint96(CAP));
        registry.listPool(address(vault), address(srcB), uint96(CAP));
        vault.addSource(address(srcA));
        vault.addSource(address(srcB));
        vm.stopPrank();

        usdc.mint(alice, 1_000_000e6);
        usdc.mint(bob, 1_000_000e6);

        vm.prank(alice);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(bob);
        usdc.approve(address(vault), type(uint256).max);
    }

    function _deposit(address user, uint256 amount) internal returns (uint256 shares) {
        vm.prank(user);
        shares = vault.deposit(amount, user);
    }

    function _call(address source, int256 delta) internal pure returns (AgicVault.RebalanceCall[] memory calls) {
        calls = new AgicVault.RebalanceCall[](1);
        calls[0] = AgicVault.RebalanceCall({source: source, delta: delta});
    }

    function _rebalance(address source, int256 delta) internal {
        AgicVault.RebalanceCall[] memory calls = _call(source, delta);
        vm.prank(operator);
        vault.rebalance(calls);
    }
}
