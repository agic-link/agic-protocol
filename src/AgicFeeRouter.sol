// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {AgicDividendCard} from "./AgicDividendCard.sol";

/// @title AgicFeeRouter
/// @notice 把多个 vault（WETH 池 + USDC 池）的绩效费，分别按比例拆成「分红卡」与「协议 treasury」。
/// @dev 每个 venue 独立配置 cardShareBps，所以 WETH 池和 USDC 池可以有不同分账比例。
///      部署后把各 vault 的 treasury 指向本合约；harvest 铸出的费用份额在这里赎回并分发。
///      任何人都能调用 distribute()，资金去向由合约写死，不存在被挪走的风险。
contract AgicFeeRouter is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint16 public constant MAX_CARD_SHARE_BPS = 10_000;

    struct Venue {
        IERC4626 vault;
        uint16 cardShareBps;
        bool enabled;
    }

    AgicDividendCard public immutable cards;
    address public treasury;

    Venue[] private _venues;

    error ZeroAddress();
    error ShareTooHigh();
    error VenueAlreadyAdded();
    error IndexOutOfRange();
    error NotSelf();

    event VenueAdded(uint256 indexed index, address indexed vault, uint16 cardShareBps);
    event VenueShareSet(uint256 indexed index, uint16 cardShareBps);
    event VenueToggled(uint256 indexed index, bool enabled);
    event Distributed(uint256 indexed index, address indexed asset, uint256 total, uint256 toCards, uint256 toTreasury);
    event VenueSkipped(uint256 indexed index);
    event Split(address indexed asset, uint256 total, uint256 toCards, uint256 toTreasury);
    event TreasurySet(address indexed treasury);

    /// @dev owner_ 显式传入，理由同 AgicDividendCard：CREATE2 部署时 msg.sender 是工厂合约。
    constructor(address cards_, address treasury_, address owner_) Ownable(owner_) {
        if (cards_ == address(0) || treasury_ == address(0) || owner_ == address(0)) revert ZeroAddress();
        cards = AgicDividendCard(cards_);
        treasury = treasury_;
    }

    /* ------------------------------- 管理 ------------------------------- */

    /// @notice 接入一个金库（例如 WETH 池、USDC 池），并设定该池绩效费给卡片的比例
    function addVenue(address vault_, uint16 cardShareBps_) external onlyOwner {
        if (vault_ == address(0)) revert ZeroAddress();
        if (cardShareBps_ > MAX_CARD_SHARE_BPS) revert ShareTooHigh();
        for (uint256 i = 0; i < _venues.length; ++i) {
            if (address(_venues[i].vault) == vault_) revert VenueAlreadyAdded();
        }
        _venues.push(Venue({vault: IERC4626(vault_), cardShareBps: cardShareBps_, enabled: true}));
        emit VenueAdded(_venues.length - 1, vault_, cardShareBps_);
    }

    function setVenueShare(uint256 index, uint16 cardShareBps_) external onlyOwner {
        if (index >= _venues.length) revert IndexOutOfRange();
        if (cardShareBps_ > MAX_CARD_SHARE_BPS) revert ShareTooHigh();
        _venues[index].cardShareBps = cardShareBps_;
        emit VenueShareSet(index, cardShareBps_);
    }

    function setVenueEnabled(uint256 index, bool enabled) external onlyOwner {
        if (index >= _venues.length) revert IndexOutOfRange();
        _venues[index].enabled = enabled;
        emit VenueToggled(index, enabled);
    }

    function setTreasury(address treasury_) external onlyOwner {
        if (treasury_ == address(0)) revert ZeroAddress();
        treasury = treasury_;
        emit TreasurySet(treasury_);
    }

    /// @notice 把**已经到账本合约**的一笔绩效费，当场拆成「卡池 + 协议」
    ///
    /// 这是金库 `sync()` 的配套入口：绩效费以现金转过来，这里立刻按该资产的
    /// cardShareBps 分账，不需要任何人再去赎回份额，也不需要后台进程。
    /// 资金本来就是给卡池/协议的，所以不限制调用者。
    function split(address asset, uint256 amount) external nonReentrant {
        if (amount == 0) return;

        uint256 len = _venues.length;
        uint16 share = MAX_CARD_SHARE_BPS; // 找不到对应 venue 时全给协议
        bool matched;
        for (uint256 i; i < len; ++i) {
            if (!_venues[i].enabled) continue;
            if (_venues[i].vault.asset() != asset) continue;
            share = _venues[i].cardShareBps;
            matched = true;
            break;
        }

        uint256 toCards = matched && cards.isRewardToken(asset) ? (amount * share) / MAX_CARD_SHARE_BPS : 0;
        uint256 toTreasury = amount - toCards;

        if (toCards > 0) {
            IERC20(asset).forceApprove(address(cards), toCards);
            cards.fundDividends(asset, toCards);
            IERC20(asset).forceApprove(address(cards), 0);
        }
        if (toTreasury > 0) IERC20(asset).safeTransfer(treasury, toTreasury);

        emit Split(asset, amount, toCards, toTreasury);
    }

    /* ------------------------------- 分账 ------------------------------- */

    /// @notice 把本合约在名个 venue 积累的绩效费份额赎回，按各自比例分给分红卡与 treasury
    /// @dev 没有周期概念：任何时候调用都会把当前累积的全部分掉
    /// @return cardsTotal 分给分红卡的各资产合计（各资产分别计价，不是同一单位）
    /// @return treasuryTotal 分给 treasury 的各资产合计
    function distribute() external nonReentrant returns (uint256 cardsTotal, uint256 treasuryTotal) {
        uint256 length = _venues.length;
        for (uint256 i = 0; i < length; ++i) {
            if (!_venues[i].enabled) continue;
            if (_venues[i].vault.balanceOf(address(this)) == 0) continue;

            // 单个 venue 失败（上游暂停、卡片没注册该资产）不能拖垮其它 venue 的分账
            try this.distributeVenue(i) returns (uint256 toCards, uint256 toTreasury) {
                cardsTotal += toCards;
                treasuryTotal += toTreasury;
            } catch {
                emit VenueSkipped(i);
            }
        }
    }

    /// @notice 单独结算第 index 个 venue，仅供 distribute 通过自调用包裹 try/catch 使用
    /// @dev 限制 `msg.sender == this`，外部无法直接调用；重入由 distribute 的锁保护
    function distributeVenue(uint256 index) external returns (uint256 toCards, uint256 toTreasury) {
        if (msg.sender != address(this)) revert NotSelf();
        if (index >= _venues.length) revert IndexOutOfRange();

        Venue storage venue = _venues[index];
        IERC4626 vault = venue.vault;
        uint256 shares = vault.balanceOf(address(this));
        if (shares == 0) return (0, 0);

        uint256 assets = vault.redeem(shares, address(this), address(this));
        if (assets == 0) return (0, 0);

        address asset = vault.asset();
        // 卡片没登记这个资产时分给卡片的那部分直接跳过，不让整笔分账 revert
        toCards = cards.isRewardToken(asset) ? (assets * venue.cardShareBps) / MAX_CARD_SHARE_BPS : 0;
        toTreasury = assets - toCards;

        if (toCards > 0) {
            IERC20(asset).forceApprove(address(cards), toCards);
            cards.fundDividends(asset, toCards);
            IERC20(asset).forceApprove(address(cards), 0);
        }
        if (toTreasury > 0) {
            IERC20(asset).safeTransfer(treasury, toTreasury);
        }

        emit Distributed(index, asset, assets, toCards, toTreasury);
    }

    /* ------------------------------- 视图 ------------------------------- */

    function venueCount() external view returns (uint256) {
        return _venues.length;
    }

    function venueAt(uint256 index) external view returns (Venue memory) {
        if (index >= _venues.length) revert IndexOutOfRange();
        return _venues[index];
    }

    /// @notice 各 venue 当前累积的待分发份额，前端/keeper 用来判断要不要调用 distribute()
    function pendingShares() external view returns (uint256[] memory shares) {
        shares = new uint256[](_venues.length);
        for (uint256 i = 0; i < _venues.length; ++i) {
            shares[i] = _venues[i].vault.balanceOf(address(this));
        }
    }
}
