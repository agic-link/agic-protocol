// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {IYieldSource} from "../interfaces/IYieldSource.sol";
import {IApySource} from "../interfaces/IApySource.sol";

interface ICToken {
    function mint(uint256 mintAmount) external returns (uint256);

    function redeemUnderlying(uint256 redeemAmount) external returns (uint256);

    function balanceOf(address owner) external view returns (uint256);

    function exchangeRateStored() external view returns (uint256);

    function underlying() external view returns (address);

    function getCash() external view returns (uint256);

    function supplyRatePerBlock() external view returns (uint256);
}

/// @title CompoundV2Adapter
/// @notice Compound V2 系（Moonwell、Venus 等）适配器：mint / redeemUnderlying。
contract CompoundV2Adapter is IYieldSource, IApySource {
    using SafeERC20 for IERC20;

    uint256 private constant EXCHANGE_RATE_SCALE = 1e18;
    /// @dev Base 实测出块约 0.2s；若启用 Moonwell 需按当时出块时间复核此值
    uint256 private constant BLOCKS_PER_YEAR = 157_680_000;

    address public immutable vault;
    ICToken public immutable cToken;
    IERC20 public immutable underlying;

    error ZeroAddress();
    error OnlyVault();
    error AssetMismatch();
    error OperationFailed(uint256 code);

    constructor(address vault_, address cToken_, address asset_) {
        if (vault_ == address(0) || cToken_ == address(0) || asset_ == address(0)) revert ZeroAddress();
        if (ICToken(cToken_).underlying() != asset_) revert AssetMismatch();

        vault = vault_;
        cToken = ICToken(cToken_);
        underlying = IERC20(asset_);
    }

    modifier onlyVault() {
        if (msg.sender != vault) revert OnlyVault();
        _;
    }

    function asset() external view returns (address) {
        return address(underlying);
    }

    function totalAssets() external view returns (uint256) {
        return (cToken.balanceOf(address(this)) * cToken.exchangeRateStored()) / EXCHANGE_RATE_SCALE;
    }

    function maxWithdraw() external view returns (uint256) {
        uint256 assets = (cToken.balanceOf(address(this)) * cToken.exchangeRateStored()) / EXCHANGE_RATE_SCALE;
        uint256 cash = cToken.getCash();
        return assets < cash ? assets : cash;
    }

    function deposit(uint256 assets) external onlyVault returns (uint256) {
        underlying.safeTransferFrom(vault, address(this), assets);
        underlying.forceApprove(address(cToken), assets);

        uint256 code = cToken.mint(assets);
        if (code != 0) revert OperationFailed(code);
        return assets;
    }

    function withdraw(uint256 assets, address receiver) external onlyVault returns (uint256 received) {
        uint256 before = underlying.balanceOf(address(this));
        uint256 code = cToken.redeemUnderlying(assets);
        if (code != 0) revert OperationFailed(code);

        received = underlying.balanceOf(address(this)) - before;
        underlying.safeTransfer(receiver, received);
    }

    /// @inheritdoc IApySource
    /// @dev supplyRatePerBlock 是 1e18 计价的每块利率
    function apyBps() external view returns (uint256) {
        uint256 ratePerBlock = cToken.supplyRatePerBlock();
        return (ratePerBlock * BLOCKS_PER_YEAR * 10_000) / 1e18;
    }
}
