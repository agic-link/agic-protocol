// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AgicDividendCard} from "../src/AgicDividendCard.sol";
import {AgicFeeRouter} from "../src/AgicFeeRouter.sol";
import {BaseTest} from "./BaseTest.sol";

contract AgicFeeRouterTest is BaseTest {
    AgicDividendCard internal card;
    AgicFeeRouter internal router;
    uint256 internal cardTokenId;

    function setUp() public override {
        super.setUp();

        card = new AgicDividendCard(address(usdc), treasury, address(this), "AGIC Dividend Card", "AIC");
        card.addTier(1e6, 1, 12);
        card.addRewardToken(address(usdc));

        router = new AgicFeeRouter(address(card), treasury, address(this));
        router.addVenue(address(vault), 6_000);

        vm.prank(admin);
        vault.setTreasury(address(router));

        vm.prank(bob);
        usdc.approve(address(card), type(uint256).max);
        vm.prank(bob);
        cardTokenId = card.mint(0);
    }

    function test_router_sees_no_shares_before_harvest() public view {
        assertEq(vault.balanceOf(address(router)), 0);
    }

    function test_distribute_without_shares_is_noop() public {
        (uint256 toCards, uint256 toTreasury) = router.distribute();
        assertEq(toCards, 0);
        assertEq(toTreasury, 0);
    }

    function test_distribute_is_permissionless_and_instant() public {
        _deposit(alice, 1_000e6);
        _rebalance(address(srcA), 1_000e6);
        srcA.simulateYield(100e6);

        vm.prank(admin);
        vault.harvest();

        assertGt(vault.balanceOf(address(router)), 0);

        uint256 treasuryBefore = usdc.balanceOf(treasury);
        (uint256 toCards, uint256 toTreasury) = router.distribute();

        // 60% 给卡池，40% 给协议
        assertApproxEqAbs(toCards, 6e6, 2);
        assertApproxEqAbs(toTreasury, 4e6, 2);
        assertEq(usdc.balanceOf(treasury) - treasuryBefore, toTreasury);

        // 分账即入账，没有释放周期，马上可领
        assertApproxEqAbs(card.pendingOf(cardTokenId, address(usdc)), toCards, 2);

        // 可以在同一分钟内再来一轮，没有周期限制
        srcA.simulateYield(50e6);
        vm.prank(admin);
        vault.harvest();
        (uint256 again,) = router.distribute();
        assertGt(again, 0);
    }

    /// @notice 卡片没登记该资产时，分给卡片的那部分跳过、其余照常给 treasury，
    ///         不能让一个未注册的 token 把整轮分账卡死
    function test_distribute_does_not_revert_when_card_rejects_asset() public {
        AgicDividendCard bare = new AgicDividendCard(address(usdc), treasury, address(this), "Bare Card", "BARE");
        // 故意不 addRewardToken(address(usdc))
        AgicFeeRouter bareRouter = new AgicFeeRouter(address(bare), treasury, address(this));
        bareRouter.addVenue(address(vault), 6_000);

        vm.prank(admin);
        vault.setTreasury(address(bareRouter));

        _deposit(alice, 1_000e6);
        _rebalance(address(srcA), 1_000e6);
        srcA.simulateYield(100e6);

        vm.prank(admin);
        vault.harvest();
        assertGt(vault.balanceOf(address(bareRouter)), 0);

        (uint256 toCards, uint256 toTreasury) = bareRouter.distribute();

        // 卡片收不了 → 卡片那份为 0，全部进 treasury，且整笔交易不 revert
        assertEq(toCards, 0);
        assertGt(toTreasury, 0);
        assertEq(usdc.balanceOf(address(bareRouter)), 0);
    }

    function test_pending_shares_view() public {
        _deposit(alice, 1_000e6);
        _rebalance(address(srcA), 1_000e6);
        srcA.simulateYield(100e6);

        vm.prank(admin);
        vault.harvest();

        uint256[] memory shares = router.pendingShares();
        assertEq(shares.length, 1);
        assertEq(shares[0], vault.balanceOf(address(router)));
    }

    function test_card_share_is_configurable() public {
        router.setVenueShare(0, 10_000);
        assertEq(router.venueAt(0).cardShareBps, 10_000);
    }

    function test_only_owner_configures() public {
        vm.prank(alice);
        vm.expectRevert();
        router.setVenueShare(0, 1_000);

        vm.prank(alice);
        vm.expectRevert();
        router.addVenue(address(0xBEEF), 5_000);
    }

    function test_venue_cannot_be_added_twice() public {
        vm.expectRevert(AgicFeeRouter.VenueAlreadyAdded.selector);
        router.addVenue(address(vault), 5_000);
    }
}
