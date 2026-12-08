// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";

import {PoolRegistry} from "../src/PoolRegistry.sol";
import {PoolConfig} from "../src/interfaces/IPoolRegistry.sol";

contract PoolRegistryTest is Test {
    PoolRegistry internal registry;

    address internal admin = makeAddr("admin");
    address internal operator = makeAddr("operator");
    address internal guardian = makeAddr("guardian");
    address internal stranger = makeAddr("stranger");
    address internal vault = makeAddr("vault");
    address internal source = makeAddr("source");

    function setUp() public {
        registry = new PoolRegistry(admin);
        vm.startPrank(admin);
        registry.grantRole(registry.OPERATOR_ROLE(), operator);
        registry.grantRole(registry.GUARDIAN_ROLE(), guardian);
        vm.stopPrank();
    }

    function test_list_and_read() public {
        vm.prank(admin);
        registry.listPool(vault, source, 1_000e6);

        PoolConfig memory cfg = registry.getPoolConfig(vault, source);
        assertTrue(cfg.listed);
        assertFalse(cfg.exitOnly);
        assertEq(cfg.cap, 1_000e6);
        assertTrue(registry.isListed(vault, source));
    }

    function test_only_admin_can_list() public {
        vm.prank(operator);
        vm.expectRevert();
        registry.listPool(vault, source, 1_000e6);

        vm.prank(guardian);
        vm.expectRevert();
        registry.listPool(vault, source, 1_000e6);
    }

    function test_only_operator_can_set_cap() public {
        vm.prank(admin);
        registry.listPool(vault, source, 1_000e6);

        vm.prank(admin);
        registry.setCap(vault, source, 2_000e6);
        assertEq(registry.capOf(vault, source), 2_000e6);

        vm.prank(guardian);
        vm.expectRevert();
        registry.setCap(vault, source, 3_000e6);
    }

    function test_guardian_exit_only_one_way() public {
        vm.prank(admin);
        registry.listPool(vault, source, 1_000e6);

        vm.prank(guardian);
        registry.setExitOnly(vault, source, true);
        assertTrue(registry.isExitOnly(vault, source));

        vm.prank(guardian);
        vm.expectRevert(abi.encodeWithSelector(PoolRegistry.GuardianCanOnlyEnableExitOnly.selector));
        registry.setExitOnly(vault, source, false);

        vm.prank(operator);
        registry.setExitOnly(vault, source, false);
        assertFalse(registry.isExitOnly(vault, source));
    }

    function test_stranger_cannot_set_exit_only() public {
        vm.prank(admin);
        registry.listPool(vault, source, 1_000e6);

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(PoolRegistry.NotAuthorized.selector));
        registry.setExitOnly(vault, source, true);
    }

    function test_cannot_list_twice() public {
        vm.prank(admin);
        registry.listPool(vault, source, 1_000e6);

        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(PoolRegistry.AlreadyListed.selector, vault, source));
        registry.listPool(vault, source, 2_000e6);
    }
}
