// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {IYieldSource} from "../interfaces/IYieldSource.sol";
import {IApySource} from "../interfaces/IApySource.sol";

interface IAaveV3Pool {
    struct ReserveData {
        uint256 configuration;
        uint128 liquidityIndex;
        uint128 currentLiquidityRate;
        uint128 variableBorrowIndex;
        uint128 currentVariableBorrowRate;
        uint128 currentStableBorrowRate;
        uint40 lastUpdateTimestamp;
        uint16 id;
        address aTokenAddress;
        address stableDebtTokenAddress;
        address variableDebtTokenAddress;
        address interestRateStrategyAddress;
        uint128 accruedToTreasury;
        uint128 unbacked;
        uint128 isolationModeTotalDebt;
    }

    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode) external;

    function withdraw(address asset, uint256 amount, address to) external returns (uint256);

    function getReserveData(address asset) external view returns (ReserveData memory);
}

interface IATokenLike {
    function UNDERLYING_ASSET_ADDRESS() external view returns (address);
}

/// @title AaveV3Adapter
/// @notice Aave V3 供应适配器：存入即拿 aToken，利息体现在 aToken 余额增长。
contract AaveV3Adapter is IYieldSource, IApySource {
    using SafeERC20 for IERC20;

    address public immutable vault;
    IAaveV3Pool public immutable pool;
    IERC20 public immutable underlying;
    IERC20 public immutable aToken;

    error ZeroAddress();
    error OnlyVault();
    error AssetMismatch();

    constructor(address vault_, address pool_, address asset_, address aToken_) {
        if (vault_ == address(0) || pool_ == address(0) || asset_ == address(0) || aToken_ == address(0)) {
            revert ZeroAddress();
        }
        if (IATokenLike(aToken_).UNDERLYING_ASSET_ADDRESS() != asset_) revert AssetMismatch();

        vault = vault_;
        pool = IAaveV3Pool(pool_);
        underlying = IERC20(asset_);
        aToken = IERC20(aToken_);
    }

    modifier onlyVault() {
        if (msg.sender != vault) revert OnlyVault();
        _;
    }

    function asset() external view returns (address) {
        return address(underlying);
    }

    function totalAssets() external view returns (uint256) {
        return aToken.balanceOf(address(this));
    }

    function maxWithdraw() external view returns (uint256) {
        uint256 balance = aToken.balanceOf(address(this));
        uint256 poolLiquidity = underlying.balanceOf(address(aToken));
        return balance < poolLiquidity ? balance : poolLiquidity;
    }

    function deposit(uint256 assets) external onlyVault returns (uint256) {
        underlying.safeTransferFrom(vault, address(this), assets);
        underlying.forceApprove(address(pool), assets);
        pool.supply(address(underlying), assets, address(this), 0);
        return assets;
    }

    function withdraw(uint256 assets, address receiver) external onlyVault returns (uint256 received) {
        received = pool.withdraw(address(underlying), assets, receiver);
    }

    /// @inheritdoc IApySource
    /// @dev currentLiquidityRate 是 ray(1e27) 计价的年化 APR，换算成 bps 再用二级泰勒近似复利
    function apyBps() external view returns (uint256) {
        IAaveV3Pool.ReserveData memory data = pool.getReserveData(address(underlying));
        uint256 aprBps = uint256(data.currentLiquidityRate) / 1e23;
        return aprBps + (aprBps * aprBps) / 20_000;
    }
}
