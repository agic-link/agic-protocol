// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice 统一的收益源适配器接口。所有池子（Aave / Morpho / Compound / 任意 4626）
///         都通过这个接口接入 vault，vault 不关心底层协议细节。
interface IYieldSource {
    /// @notice 底层资产地址，必须与 vault 的 asset 一致
    function asset() external view returns (address);

    /// @notice 该适配器当前管理的资产总量（按底层资产计价）
    function totalAssets() external view returns (uint256);

    /// @notice 当前可立即取回的资产上限
    function maxWithdraw() external view returns (uint256);

    /// @notice 由 vault 调用，把资产存入底层池
    /// @dev 调用前 vault 已 approve 本合约
    function deposit(uint256 assets) external returns (uint256);

    /// @notice 由 vault 调用，取回资产并转给 receiver
    /// @return received 实际到账的资产数量
    function withdraw(uint256 assets, address receiver) external returns (uint256 received);
}
