// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice 资金分配策略接口。vault 只负责托管与记账，把「钱按什么比例放进哪些池子」
///         外包给一个可替换的策略合约（vault 里只存它的地址）。
/// @dev 策略是 view 的：它只算目标权重，真正 approve / deposit 仍由 vault 自己做，
///      所以资金永远不会离开 vault 的托管。
interface IAllocationStrategy {
    /// @param vault 调用方金库
    /// @param sources vault 当前的收益源列表（顺序与 vault.sources() 一致）
    /// @return 与 sources 一一对应的目标权重（bps）。总和应 <= 10000，剩余部分留作闲置缓冲。
    function targets(address vault, address[] calldata sources) external view returns (uint16[] memory);
}
