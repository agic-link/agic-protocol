// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {BaseTest} from "./BaseTest.sol";
import {MockWETH} from "./mocks/MockWETH.sol";
import {AgicVault} from "../src/AgicVault.sol";
import {AgicDividendCard} from "../src/AgicDividendCard.sol";
import {Multicall} from "../src/base/Multicall.sol";

/// @notice 主合约自带 multicall：ETH 直接存、多个动作合成一笔（不再需要独立的聚合合约）
contract MulticallActionsTest is BaseTest {
    MockWETH internal weth;
    AgicVault internal wethVault;
    AgicDividendCard internal card;

    function setUp() public override {
        super.setUp();

        weth = new MockWETH();
        wethVault = new AgicVault(IERC20(address(weth)), "AGIC WETH", "agWETH", registry, admin, treasury, 1_000);

        card = new AgicDividendCard(address(weth), treasury, admin, "Agic Interest Card", "AIC");
        vm.startPrank(admin);
        card.addTier(1 ether, 1, 12);
        card.addTier(3 ether, 3, 6);
        vm.stopPrank();
    }

    /* ------------------------------ 金库：ETH 存入 ------------------------------ */

    function test_depositEth_singleTx() public {
        vm.deal(alice, 5 ether);

        vm.prank(alice);
        uint256 shares = wethVault.depositEth{value: 2 ether}(2 ether, alice);

        assertGt(shares, 0, "got shares");
        assertEq(wethVault.balanceOf(alice), shares);
        assertEq(wethVault.totalAssets(), 2 ether);
        assertEq(wethVault.accountedAssets(), 2 ether);
        assertEq(alice.balance, 3 ether, "only requested amount spent");
        assertEq(address(wethVault).balance, 0, "no ETH left in vault");
    }

    function test_depositEth_refundsExcessValue() public {
        vm.deal(alice, 5 ether);

        vm.prank(alice);
        wethVault.depositEth{value: 5 ether}(2 ether, alice);

        assertEq(wethVault.totalAssets(), 2 ether);
        assertEq(alice.balance, 3 ether, "3 ETH refunded");
    }

    function test_depositEth_mixedWithWalletWeth() public {
        vm.deal(alice, 5 ether);
        vm.startPrank(alice);
        weth.deposit{value: 1 ether}();
        weth.approve(address(wethVault), type(uint256).max);
        wethVault.depositEth{value: 2 ether}(3 ether, alice);
        vm.stopPrank();

        assertEq(wethVault.totalAssets(), 3 ether, "1 WETH + 2 ETH combined");
        assertEq(weth.balanceOf(alice), 0, "wallet WETH consumed too");
        assertEq(alice.balance, 2 ether, "1 ETH wrapped earlier + 2 ETH sent here");
    }

    function test_depositEth_onNonWethVaultReverts() public {
        vm.deal(alice, 5 ether);
        vm.prank(alice);
        vm.expectRevert(AgicVault.NotWethVault.selector);
        vault.depositEth{value: 1 ether}(1_000e6, alice);
    }

    function test_depositEth_emitsDepositEvent() public {
        vm.deal(alice, 5 ether);
        vm.prank(alice);
        uint256 shares = wethVault.previewDeposit(2 ether);

        vm.expectEmit(true, true, false, true, address(wethVault));
        emit Deposit(alice, alice, 2 ether, shares);
        vm.prank(alice);
        wethVault.depositEth{value: 2 ether}(2 ether, alice);
    }

    event Deposit(address indexed sender, address indexed owner, uint256 assets, uint256 shares);

    /* ------------------------------ 金库：multicall ------------------------------ */

    function test_multicall_twoDepositsOneTx() public {
        vm.deal(alice, 5 ether);
        bytes[] memory calls = new bytes[](2);
        calls[0] = abi.encodeWithSignature("depositEth(uint256,address)", 1 ether, alice);
        calls[1] = abi.encodeWithSignature("depositEth(uint256,address)", 2 ether, alice);

        vm.prank(alice);
        wethVault.multicall{value: 3 ether}(calls);

        assertEq(wethVault.totalAssets(), 3 ether, "both deposits executed");
        assertEq(alice.balance, 2 ether);
    }

    function test_multicall_innerRevertBubbles() public {
        vm.deal(alice, 5 ether);
        bytes[] memory calls = new bytes[](1);
        calls[0] = abi.encodeWithSignature("depositEth(uint256,address)", 0, alice);

        vm.prank(alice);
        vm.expectRevert(AgicVault.ZeroAssets.selector);
        wethVault.multicall{value: 1 ether}(calls);
    }

    function test_multicall_nestedReverts() public {
        bytes[] memory empty = new bytes[](0);
        bytes[] memory calls = new bytes[](1);
        calls[0] = abi.encodeWithSignature("multicall(bytes[])", empty);

        vm.prank(alice);
        vm.expectRevert(Multicall.MulticallNested.selector);
        wethVault.multicall(calls);
    }

    /* ------------------------------ 利息卡：ETH + multicall ------------------------------ */

    function test_cardMint_withEth() public {
        vm.deal(alice, 5 ether);

        vm.prank(alice);
        uint256 tokenId = card.mint{value: 1 ether}(0);

        assertEq(card.ownerOf(tokenId), alice, "card minted to payer");
        assertEq(weth.balanceOf(treasury), 1 ether, "treasury got WETH");
        assertEq(alice.balance, 4 ether);
        assertEq(address(card).balance, 0, "no ETH left in card");
    }

    function test_cardMint_refundsExcess() public {
        vm.deal(alice, 5 ether);
        vm.prank(alice);
        card.mint{value: 3 ether}(0);

        assertEq(weth.balanceOf(treasury), 1 ether);
        assertEq(alice.balance, 4 ether, "2 ETH refunded");
    }

    function test_cardMulticall_twoMintsOneTx() public {
        vm.deal(alice, 10 ether);
        bytes[] memory calls = new bytes[](2);
        calls[0] = abi.encodeWithSignature("mint(uint8)", uint8(0));
        calls[1] = abi.encodeWithSignature("mint(uint8)", uint8(1));

        vm.prank(alice);
        card.multicall{value: 4 ether}(calls);

        assertEq(card.balanceOf(alice), 2, "two cards");
        assertEq(card.totalWeight(), 4, "1x + 3x");
        assertEq(weth.balanceOf(treasury), 4 ether);
        assertEq(alice.balance, 6 ether);
    }

    function test_cardMint_wethPathStillWorks() public {
        vm.deal(alice, 5 ether);
        vm.startPrank(alice);
        weth.deposit{value: 1 ether}();
        weth.approve(address(card), type(uint256).max);
        uint256 tokenId = card.mint(0);
        vm.stopPrank();

        assertEq(card.ownerOf(tokenId), alice);
        assertEq(weth.balanceOf(alice), 0, "wallet WETH used");
    }
}
