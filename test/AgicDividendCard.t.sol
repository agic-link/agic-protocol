// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";

import {AgicDividendCard} from "../src/AgicDividendCard.sol";
import {MockERC20} from "./mocks/MockERC20.sol";

contract AgicDividendCardTest is Test {
    MockERC20 internal weth;
    MockERC20 internal usdc;
    AgicDividendCard internal card;

    address internal treasury = makeAddr("treasury");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    function setUp() public {
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        card = new AgicDividendCard(address(weth), treasury, address(this), "AGIC Dividend Card", "AIC");

        card.addTier(1 ether, 1, 12);
        card.addTier(3 ether, 3, 6);
        card.addTier(5 ether, 5, 2);
        card.addRewardToken(address(weth));
        card.addRewardToken(address(usdc));

        weth.mint(alice, 1_000 ether);
        weth.mint(bob, 1_000 ether);
        vm.prank(alice);
        weth.approve(address(card), type(uint256).max);
        vm.prank(bob);
        weth.approve(address(card), type(uint256).max);
    }

    function _mint(address to, uint8 tierId) internal returns (uint256 tokenId) {
        vm.prank(to);
        tokenId = card.mint(tierId);
    }

    function _fund(MockERC20 token, uint256 amount) internal {
        token.mint(address(this), amount);
        token.approve(address(card), type(uint256).max);
        card.fundDividends(address(token), amount);
    }

    /* ------------------------------ 铸造 ------------------------------ */

    function test_mint_pays_treasury() public {
        uint256 tokenId = _mint(alice, 0);

        assertEq(card.ownerOf(tokenId), alice);
        assertEq(card.tierOf(tokenId), 0);
        assertEq(weth.balanceOf(treasury), 1 ether);
        assertEq(card.totalWeight(), 1);
        // 链上生成的 metadata：JSON 里内嵌 SVG
        bytes memory uri = bytes(card.tokenURI(tokenId));
        assertGt(uri.length, 200);
        assertEq(_startsWith(uri, "data:application/json;base64,"), true);
    }

    function _startsWith(bytes memory haystack, string memory needle) internal pure returns (bool) {
        bytes memory prefix = bytes(needle);
        if (haystack.length < prefix.length) return false;
        for (uint256 i = 0; i < prefix.length; ++i) {
            if (haystack[i] != prefix[i]) return false;
        }
        return true;
    }

    function test_cap_enforced() public {
        for (uint256 i = 0; i < 12; ++i) {
            _mint(alice, 0);
        }
        vm.prank(alice);
        vm.expectRevert(AgicDividendCard.SoldOut.selector);
        card.mint(0);
    }

    function test_zero_weight_rejected() public {
        vm.expectRevert(AgicDividendCard.InvalidShare.selector);
        card.addTier(1 ether, 0, 1);
    }

    function test_unknown_tier_rejected() public {
        vm.prank(alice);
        vm.expectRevert(AgicDividendCard.TierNotSet.selector);
        card.mint(9);
    }

    function test_mint_to_7702_delegated_eoa() public {
        address delegated = makeAddr("delegated");
        vm.etch(delegated, abi.encodePacked(hex"ef0100", address(0xBEEF)));

        weth.mint(delegated, 1 ether);
        vm.prank(delegated);
        weth.approve(address(card), 1 ether);
        vm.prank(delegated);
        uint256 tokenId = card.mint(0);

        assertEq(card.ownerOf(tokenId), delegated);
    }

    /* ------------------------------ 分红 ------------------------------ */

    /// 注入即按权入账，没有释放周期，随时可领
    function test_dividends_split_by_weight_immediately() public {
        uint256 one = _mint(alice, 0); // weight 1
        uint256 three = _mint(bob, 1); // weight 3

        _fund(weth, 400 ether);

        assertEq(card.pendingOf(one, address(weth)), 100 ether);
        assertEq(card.pendingOf(three, address(weth)), 300 ether);

        vm.prank(alice);
        assertEq(card.claim(one, address(weth)), 100 ether);
        assertEq(weth.balanceOf(alice), 1_000 ether - 1 ether + 100 ether);
    }

    /// 多次注入是累加的
    function test_repeated_funding_accumulates() public {
        uint256 one = _mint(alice, 0);

        _fund(weth, 10 ether);
        assertEq(card.pendingOf(one, address(weth)), 10 ether);

        _fund(weth, 5 ether);
        assertEq(card.pendingOf(one, address(weth)), 15 ether);
        assertEq(card.totalFunded(address(weth)), 15 ether);
    }

    /// 第二张卡不追认历史分红
    function test_second_mint_does_not_claim_history() public {
        uint256 first = _mint(alice, 0);
        _fund(weth, 10 ether);

        uint256 second = _mint(bob, 0);

        assertEq(card.pendingOf(first, address(weth)), 10 ether);
        assertEq(card.pendingOf(second, address(weth)), 0);
    }

    /// 还没有卡时进来的分红先挂 carry，归首张卡
    function test_pre_mint_dividends_go_to_first_card() public {
        _fund(weth, 50 ether);
        assertEq(card.carry(address(weth)), 50 ether);

        uint256 tokenId = _mint(alice, 0);

        assertEq(card.carry(address(weth)), 0);
        assertEq(card.pendingOf(tokenId, address(weth)), 50 ether);
    }

    /// 双池：WETH 与 USDC 各自独立累计
    function test_multi_asset() public {
        uint256 one = _mint(alice, 0);

        _fund(weth, 10 ether);
        _fund(usdc, 1_000e6);

        assertEq(card.pendingOf(one, address(weth)), 10 ether);
        assertEq(card.pendingOf(one, address(usdc)), 1_000e6);

        (address[] memory tokens, uint256[] memory amounts) = card.pendingAll(one);
        assertEq(tokens.length, 2);
        assertEq(amounts[0], 10 ether);
        assertEq(amounts[1], 1_000e6);

        vm.prank(alice);
        card.claimAll(one);
        assertEq(weth.balanceOf(alice), 1_000 ether - 1 ether + 10 ether);
        assertEq(usdc.balanceOf(alice), 1_000e6);
    }

    function test_transfer_carries_pending() public {
        uint256 tokenId = _mint(alice, 0);
        _fund(weth, 10 ether);

        vm.prank(alice);
        card.transferFrom(alice, bob, tokenId);

        assertEq(card.pendingOf(tokenId, address(weth)), 10 ether);

        // 任何人都能代领，但钱只能进卡主口袋
        vm.prank(alice);
        assertEq(card.claim(tokenId, address(weth)), 10 ether);
        assertEq(weth.balanceOf(bob), 1_000 ether + 10 ether);
        assertEq(weth.balanceOf(alice), 1_000 ether - 1 ether);
    }

    function test_claim_without_rewards_returns_zero() public {
        uint256 tokenId = _mint(alice, 0);

        vm.prank(alice);
        assertEq(card.claim(tokenId, address(weth)), 0);

        vm.prank(alice);
        assertEq(card.claimAll(tokenId), 0);

        // 名单外的资产同样返回 0
        vm.prank(alice);
        assertEq(card.claim(tokenId, address(0xdead)), 0);
    }

    function test_claim_all_tokens_sweeps_every_card() public {
        uint256 first = _mint(alice, 0);
        uint256 second = _mint(alice, 1);
        _fund(weth, 8 ether);

        uint256[] memory ids = new uint256[](2);
        ids[0] = first;
        ids[1] = second;

        uint256 before = weth.balanceOf(alice);
        vm.prank(alice);
        card.claimAllTokens(ids);

        // 1x + 3x 共 4 份权重，总权重 4 → 两张卡的待领都被清空
        assertEq(card.pendingOf(first, address(weth)), 0);
        assertEq(card.pendingOf(second, address(weth)), 0);
        assertEq(weth.balanceOf(alice) - before, 8 ether);
    }

    function test_claim_all_tokens_works_for_foreign_cards() public {
        uint256 mine = _mint(alice, 0);
        uint256 others = _mint(bob, 0);
        _fund(weth, 2 ether);

        uint256[] memory ids = new uint256[](2);
        ids[0] = mine;
        ids[1] = others;

        // alice 帮 bob 一起领，钱分别进各自的口袋
        uint256 aliceBefore = weth.balanceOf(alice);
        uint256 bobBefore = weth.balanceOf(bob);
        vm.prank(alice);
        card.claimAllTokens(ids);

        assertEq(weth.balanceOf(alice) - aliceBefore, 1 ether);
        assertEq(weth.balanceOf(bob) - bobBefore, 1 ether);
        assertEq(card.pendingOf(mine, address(weth)), 0);
        assertEq(card.pendingOf(others, address(weth)), 0);
    }

    /* ------------------------------ 配置 ------------------------------ */

    function test_unknown_reward_token_rejected() public {
        MockERC20 dai = new MockERC20("Dai", "DAI", 18);
        dai.mint(address(this), 1 ether);
        dai.approve(address(card), 1 ether);

        vm.expectRevert(AgicDividendCard.UnsupportedToken.selector);
        card.fundDividends(address(dai), 1 ether);
    }

    function test_reward_token_cannot_be_added_twice() public {
        vm.expectRevert(AgicDividendCard.TokenAlreadyAdded.selector);
        card.addRewardToken(address(weth));
    }

    function test_only_owner_configures() public {
        vm.prank(alice);
        vm.expectRevert();
        card.addRewardToken(address(0xdead));

        vm.prank(alice);
        vm.expectRevert();
        card.addTier(1 ether, 1, 1);
    }
}
