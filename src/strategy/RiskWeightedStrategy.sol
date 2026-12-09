// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {IAllocationStrategy} from "../interfaces/IAllocationStrategy.sol";
import {IPoolRegistry} from "../interfaces/IPoolRegistry.sol";

/// @title RiskWeightedStrategy
/// @notice 配比 = 各池风险权重归一化：`target_i = riskBps_i / Σ riskBps`。
///         **完全不看 APY** —— 池子能拿多少钱只由它的风险等级决定，
///         风险权重（registry.riskBpsOf）一改，下一次存款/allocate 就按新比例走。
/// @dev 只算比例，不碰钱。总和会因为向下取整略小于 10000，
///      差额（最多每池 1 bps）自然变成 vault 的赎回缓冲。
contract RiskWeightedStrategy is IAllocationStrategy, Ownable {
    IPoolRegistry public immutable registry;

    error ZeroAddress();

    constructor(IPoolRegistry registry_, address owner_) Ownable(owner_) {
        if (address(registry_) == address(0)) revert ZeroAddress();
        registry = registry_;
    }

    function targets(address vault, address[] calldata sources) external view returns (uint16[] memory out) {
        uint256 len = sources.length;
        out = new uint16[](len);

        uint256 total;
        for (uint256 i; i < len; ++i) {
            total += registry.riskBpsOf(vault, sources[i]);
        }
        if (total == 0) return out; // 全都没配风险权重：不分配

        for (uint256 i; i < len; ++i) {
            uint256 risk = registry.riskBpsOf(vault, sources[i]);
            if (risk == 0) continue;
            out[i] = uint16((risk * 10_000) / total);
        }
    }
}
