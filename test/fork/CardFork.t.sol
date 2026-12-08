// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {AgicDividendCard} from "../../src/AgicDividendCard.sol";

/// @notice 用 Base 上真实的 WETH 验证分红卡铸造/分红路径
contract CardForkTest is Test {
    uint256 internal constant BASE_CHAIN_ID = 8453;
    address internal constant WETH = 0x4200000000000000000000000000000000000006;

    uint32 internal constant STREAM = 30 days;

    address internal treasury = makeAddr("treasury");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    bool internal forked;
    AgicDividendCard internal card;

    function setUp() public {
        string memory rpc = vm.envOr("BASE_RPC_URL", string(""));
        if (bytes(rpc).length == 0) return;
        vm.createSelectFork(rpc);
        require(block.chainid == BASE_CHAIN_ID, "not Base");
        forked = true;

        card = new AgicDividendCard(WETH, treasury, address(this), "AGIC Dividend Card", "AIC");
        card.addTier(1 ether, 1, 14);
        card.addTier(3 ether, 3, 7);
        card.addRewardToken(WETH);

        deal(WETH, alice, 10 ether);
        deal(WETH, bob, 10 ether);
        vm.prank(alice);
        IERC20(WETH).approve(address(card), type(uint256).max);
        vm.prank(bob);
        IERC20(WETH).approve(address(card), type(uint256).max);
    }

    modifier onlyFork() {
        if (!forked) {
            vm.skip(true);
            return;
        }
        _;
    }

    function test_fork_mint_with_real_weth() public onlyFork {
        vm.prank(alice);
        uint256 tokenId = card.mint(0);

        assertEq(card.ownerOf(tokenId), alice);
        assertEq(IERC20(WETH).balanceOf(treasury), 1 ether);
    }

    function test_fork_dividend_split_with_real_weth() public onlyFork {
        vm.prank(alice);
        uint256 one = card.mint(0);
        vm.prank(bob);
        uint256 three = card.mint(1);

        deal(WETH, address(this), 4 ether);
        IERC20(WETH).approve(address(card), 4 ether);
        card.fundDividends(WETH, 4 ether);

        assertApproxEqAbs(card.pendingOf(one, WETH), 1 ether, 10);
        assertApproxEqAbs(card.pendingOf(three, WETH), 3 ether, 10);

        vm.prank(bob);
        uint256 got = card.claim(three, WETH);
        assertApproxEqAbs(got, 3 ether, 10);
        assertEq(IERC20(WETH).balanceOf(bob), 10 ether - 3 ether + got);
    }
}

