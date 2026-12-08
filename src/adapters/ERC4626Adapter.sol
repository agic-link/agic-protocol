// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {IYieldSource} from "../interfaces/IYieldSource.sol";
import {IApySource} from "../interfaces/IApySource.sol";

/// @title ERC4626Adapter
/// @notice 通用适配器：任何符合 ERC-4626 的池子（MetaMorpho、sUSDS、其他 vault ）都能直接接。
/// @dev ERC-4626 没有利率视图，年化靠定期记录份额价推算；`record()` 任何人可调。
contract ERC4626Adapter is IYieldSource, IApySource {
    using SafeERC20 for IERC20;

    /// @notice 两次采样最小间隔，太短的差值是噪声
    uint64 public constant OBSERVATION_INTERVAL = 12 hours;
    /// @notice 采样过期窗口；超过就当作「年化未知」，避免拿陈旧数据做决策
    uint64 public constant MAX_OBSERVATION_AGE = 36 hours;
    /// @notice 年化上限，防止异常样本把分配打满
    uint16 public constant MAX_OBSERVED_APY_BPS = 5_000;

    address public immutable vault;
    IERC4626 public immutable target;
    IERC20 public immutable underlying;

    /// @notice 上次记录的份额价（1e18 精度放大，比 convertToAssets(1e18) 更细）
    uint256 public lastSharePriceE18;
    uint64 public lastObservedAt;
    uint16 public observedApyBps;

    error ZeroAddress();
    error OnlyVault();
    error AssetMismatch();
    error ObservationTooSoon();

    constructor(address vault_, address target_) {
        if (vault_ == address(0) || target_ == address(0)) revert ZeroAddress();
        vault = vault_;
        target = IERC4626(target_);
        underlying = IERC20(IERC4626(target_).asset());
        if (address(underlying) == address(0)) revert ZeroAddress();
        if (IERC4626(target_).asset() != address(underlying)) revert AssetMismatch();
    }

    modifier onlyVault() {
        if (msg.sender != vault) revert OnlyVault();
        _;
    }

    function asset() external view returns (address) {
        return address(underlying);
    }

    function totalAssets() external view returns (uint256) {
        return target.convertToAssets(target.balanceOf(address(this)));
    }

    function maxWithdraw() external view returns (uint256) {
        uint256 assets = target.convertToAssets(target.balanceOf(address(this)));
        uint256 limit = target.maxWithdraw(address(this));
        return assets < limit ? assets : limit;
    }

    function deposit(uint256 assets) external onlyVault returns (uint256) {
        underlying.safeTransferFrom(vault, address(this), assets);
        underlying.forceApprove(address(target), assets);
        target.deposit(assets, address(this));
        return assets;
    }

    function withdraw(uint256 assets, address receiver) external onlyVault returns (uint256 received) {
        uint256 before = underlying.balanceOf(receiver);
        target.withdraw(assets, receiver, address(this));
        received = underlying.balanceOf(receiver) - before;
    }

    /// @notice 当前份额价（放大 1e18），精度比 convertToAssets(1e18) 高
    function sharePriceE18() public view returns (uint256) {
        uint256 supply = target.totalSupply();
        if (supply == 0) return 1e18;
        return (target.totalAssets() * 1e18) / supply;
    }

    /// @notice 记录一次份额价并更新年化估算；任何人都可以调，两次需间隔 OBSERVATION_INTERVAL
    function record() external {
        uint64 at = lastObservedAt;
        if (at != 0 && block.timestamp < uint256(at) + OBSERVATION_INTERVAL) revert ObservationTooSoon();

        uint256 price = sharePriceE18();
        uint256 previousPrice = lastSharePriceE18;
        if (at != 0 && previousPrice > 0 && price > previousPrice) {
            uint256 growthE18 = ((price - previousPrice) * 1e18) / previousPrice;
            uint256 annualE18 = (growthE18 * 365 days) / (block.timestamp - at);
            uint256 apy = annualE18 / 1e14;
            observedApyBps = uint16(apy > MAX_OBSERVED_APY_BPS ? MAX_OBSERVED_APY_BPS : apy);
        }

        lastSharePriceE18 = price;
        lastObservedAt = uint64(block.timestamp);
    }

    /// @inheritdoc IApySource
    /// @dev 采样过期（或从未采样）时返回 0，vault 会当作「未知」并跳过
    function apyBps() external view returns (uint256) {
        uint64 at = lastObservedAt;
        if (at == 0) return 0;
        if (block.timestamp > uint256(at) + MAX_OBSERVATION_AGE) return 0;
        return observedApyBps;
    }
}
