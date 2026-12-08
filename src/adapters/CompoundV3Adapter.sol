// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {IYieldSource} from "../interfaces/IYieldSource.sol";
import {IApySource} from "../interfaces/IApySource.sol";

interface IComet {
    function supply(address asset, uint256 amount) external;

    function withdraw(address asset, uint256 amount) external;

    function balanceOf(address account) external view returns (uint256);

    function baseToken() external view returns (address);

    function getUtilization() external view returns (uint64);

    function getSupplyRate(uint256 utilization) external view returns (uint64);
}

/// @title CompoundV3Adapter
/// @notice Compound V3 (Comet) 适配器。Comet 的 balanceOf 即本金的 base 计价。
contract CompoundV3Adapter is IYieldSource, IApySource {
    using SafeERC20 for IERC20;

    address public immutable vault;
    IComet public immutable comet;
    IERC20 public immutable underlying;

    error ZeroAddress();
    error OnlyVault();
    error AssetMismatch();

    constructor(address vault_, address comet_, address asset_) {
        if (vault_ == address(0) || comet_ == address(0) || asset_ == address(0)) revert ZeroAddress();
        if (IComet(comet_).baseToken() != asset_) revert AssetMismatch();

        vault = vault_;
        comet = IComet(comet_);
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
        return comet.balanceOf(address(this));
    }

    function maxWithdraw() external view returns (uint256) {
        uint256 balance = comet.balanceOf(address(this));
        uint256 liquidity = underlying.balanceOf(address(comet));
        return balance < liquidity ? balance : liquidity;
    }

    function deposit(uint256 assets) external onlyVault returns (uint256) {
        underlying.safeTransferFrom(vault, address(this), assets);
        underlying.forceApprove(address(comet), assets);
        comet.supply(address(underlying), assets);
        return assets;
    }

    function withdraw(uint256 assets, address receiver) external onlyVault returns (uint256 received) {
        comet.withdraw(address(underlying), assets);
        uint256 balance = underlying.balanceOf(address(this));
        received = assets < balance ? assets : balance;
        underlying.safeTransfer(receiver, received);
    }

    /// @inheritdoc IApySource
    /// @dev getSupplyRate 是 1e18 计价的每秒利率
    function apyBps() external view returns (uint256) {
        uint256 ratePerSecond = comet.getSupplyRate(comet.getUtilization());
        return (ratePerSecond * 31_536_000 * 10_000) / 1e18;
    }
}
