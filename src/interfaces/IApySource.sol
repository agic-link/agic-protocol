// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice 可选的年化视图。实现它的适配器才能参与 vault 的链上自动调仓（poke）。
/// @dev 返回 bps（450 = 4.5%）。拿不到可靠数据时返回 0，vault 会跳过该来源。
interface IApySource {
    function apyBps() external view returns (uint256);
}
