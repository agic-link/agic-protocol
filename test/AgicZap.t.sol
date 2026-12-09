// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {BaseTest} from "./BaseTest.sol";
import {MockWETH} from "./mocks/MockWETH.sol";
import {AgicVault} from "../src/AgicVault.sol";
import {AgicZap, IWETHLike} from "../src/AgicZap.sol";
import {AgicDividendCard} from "../src/AgicDividendCard.sol";

/// @notice zap = 「ETH→WETH + 授权 + 存入/买卡」压成一笔
contract AgicZapTest is BaseTest {
    MockWETH internal weth;
    AgicVault internal wethVault;
    AgicZap internal zap;
    AgicDividendCard internal card;

    function setUp() public override {
        super.setUp();

        weth = new MockWETH();
        wethVault = new AgicVault(IERC20(address(weth)), "AGIC WETH", "agWETH", registry, admin, treasury, 1_000);
        zap = new AgicZap(IWETHLike(address(weth)));

        card = new AgicDividendCard(address(weth), treasury, admin, "Agic Interest Card", "AIC");
        vm.startPrank(admin);
        card.addTier(1 ether, 1, 12);
        vm.stopPrank();
    }

    /* ------------------------------ 金库 ------------------------------ */

    function test_depositTo_ethPath() public {
        vm.deal(alice, 10 ether);

        vm.prank(alice);
        uint256 shares = zap.depositTo{value: 5 ether}(address(wethVault), 5 ether, alice);

        assertGt(shares, 0, "got shares");
        assertEq(wethVault.balanceOf(alice), shares, "shares go to receiver");
        assertEq(wethVault.totalAssets(), 5 ether, "vault funded");
        assertEq(weth.balanceOf(address(zap)), 0, "zap holds nothing");
        assertEq(alice.balance, 5 ether, "rest of ETH untouched");
    }

    function test_depositTo_ethPath_refundsExcess() public {
        vm.deal(alice, 10 ether);

        vm.prank(alice);
        zap.depositTo{value: 6 ether}(address(wethVault), 5 ether, alice);

        assertEq(wethVault.totalAssets(), 5 ether, "only requested amount deposited");
        assertEq(alice.balance, 5 ether, "1 ETH refunded");
    }

    function test_depositTo_ethPath_revertsWhenTooLittleValueAndNoWeth() public {
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        vm.expectRevert(); // 差 4 WETH，钱包没 WETH 也没授权
        zap.depositTo{value: 1 ether}(address(wethVault), 5 ether, alice);
    }

    function test_depositTo_ethPath_partialEthPartialWeth() public {
        // 钱包 2 WETH + 5 ETH，存 5：只用 2 ETH 补差额，剩下 3 ETH 不动
        vm.deal(alice, 5 ether);
        vm.startPrank(alice);
        weth.deposit{value: 2 ether}();
        weth.approve(address(zap), type(uint256).max);
        zap.depositTo{value: 3 ether}(address(wethVault), 5 ether, alice);
        vm.stopPrank();

        assertEq(wethVault.totalAssets(), 5 ether, "mixed funding deposited");
        assertEq(weth.balanceOf(alice), 0, "user WETH fully used");
        assertEq(alice.balance, 0, "2 ETH wrapped earlier + 3 ETH sent here");
    }

    function test_depositTo_ethOnNonWethVaultReverts() public {
        vm.deal(alice, 10 ether);
        vm.prank(alice);
        vm.expectRevert(AgicZap.UnexpectedToken.selector);
        zap.depositTo{value: 1 ether}(address(vault), 1 ether, alice);
    }

    function test_depositTo_erc20Path() public {
        vm.prank(alice);
        usdc.approve(address(zap), 1_000e6);

        vm.prank(alice);
        uint256 shares = zap.depositTo(address(vault), 1_000e6, alice);

        assertGt(shares, 0, "got shares");
        assertEq(vault.balanceOf(alice), shares);
        assertEq(vault.totalAssets(), 1_000e6);
        assertEq(usdc.balanceOf(address(zap)), 0, "zap holds nothing");
    }

    /* ------------------------------ 利息卡 ------------------------------ */

    function test_mintCard_ethPath_mintsToReceiver() public {
        vm.deal(alice, 5 ether);

        vm.prank(alice);
        uint256 tokenId = zap.mintCard{value: 1 ether}(address(card), 0, alice);

        assertEq(card.ownerOf(tokenId), alice, "card goes to receiver");
        assertEq(weth.balanceOf(treasury), 1 ether, "payment reached treasury");
        assertEq(card.totalWeight(), 1, "weight counted");
        assertEq(weth.balanceOf(address(zap)), 0, "zap holds nothing");
        assertEq(alice.balance, 4 ether, "only price spent");
    }

    function test_mintCard_wethPath_withoutApprovalReverts() public {
        vm.deal(alice, 5 ether);
        vm.startPrank(alice);
        weth.deposit{value: 1 ether}();
        vm.expectRevert();
        zap.mintCard(address(card), 0, alice);
        vm.stopPrank();
    }

    function test_mintCard_wethPath_withApproval() public {
        vm.deal(alice, 5 ether);
        vm.startPrank(alice);
        weth.deposit{value: 1 ether}();
        weth.approve(address(zap), type(uint256).max);
        uint256 tokenId = zap.mintCard(address(card), 0, alice);
        vm.stopPrank();

        assertEq(card.ownerOf(tokenId), alice);
        assertEq(weth.balanceOf(treasury), 1 ether);
        assertEq(weth.balanceOf(alice), 0, "user's WETH was used");
    }

    function test_mintCard_refundsOverpayment() public {
        vm.deal(alice, 5 ether);
        vm.prank(alice);
        zap.mintCard{value: 3 ether}(address(card), 0, alice);

        assertEq(alice.balance, 4 ether, "2 ETH refunded");
        assertEq(weth.balanceOf(treasury), 1 ether);
    }

    function test_mintCard_soldOutRevertsAndKeepsFunds() public {
        // 12 张卖完
        vm.deal(bob, 20 ether);
        for (uint256 i; i < 12; ++i) {
            vm.prank(bob);
            zap.mintCard{value: 1 ether}(address(card), 0, bob);
        }
        vm.deal(alice, 2 ether);
        vm.prank(alice);
        vm.expectRevert(); // SoldOut
        zap.mintCard{value: 1 ether}(address(card), 0, alice);

        assertEq(alice.balance, 2 ether, "nothing charged on revert");
    }
}
