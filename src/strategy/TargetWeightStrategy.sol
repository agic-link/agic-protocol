// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {IAllocationStrategy} from "../interfaces/IAllocationStrategy.sol";

/// @title TargetWeightStrategy
/// @notice 固定目标占比表：每个金库的每个收益源一个 bps。**资金进来就按这张表铺满**，
///         不再靠 poke 一轮轮搬。改配比 = 改这张表（owner 一次交易），换策略 = 换合约地址。
/// @dev 只算比例，不碰钱；vault 拿到 targets 后自己 approve + deposit。
///      `bps` 之和若 < 10000，剩余部分由 vault 留作赎回缓冲；> 10000 直接拒绝。
contract TargetWeightStrategy is IAllocationStrategy, Ownable {
    /// @notice vault → source → 目标权重（bps）
    mapping(address vault => mapping(address source => uint16)) private _bps;

    /// @notice 每个金库配比之和，方便前端/运维一眼看出是否配满
    mapping(address vault => uint256) public totalBpsOf;

    event TargetsSet(address indexed vault, address[] sources, uint16[] bps);
    event TargetSet(address indexed vault, address indexed source, uint16 bps);

    error LengthMismatch();
    error BpsTooHigh();

    /// @dev 显式传 owner，理由同其它合约：CREATE2 部署时 msg.sender 是工厂
    constructor(address owner_) Ownable(owner_) {}

    /// @notice 批量设置某个金库的配比；`sources` 与 `bps` 长度必须一致
    /// @dev 传 0 表示这个池子不投（vault 侧也会跳过 exitOnly / riskBps=0 的池子）
    function setTargets(address vault, address[] calldata sources, uint16[] calldata bps) external onlyOwner {
        if (sources.length != bps.length) revert LengthMismatch();
        uint256 total;
        for (uint256 i; i < sources.length; ++i) {
            _bps[vault][sources[i]] = bps[i];
            total += bps[i];
            emit TargetSet(vault, sources[i], bps[i]);
        }
        if (total > 10_000) revert BpsTooHigh();
        totalBpsOf[vault] = total;
        emit TargetsSet(vault, sources, bps);
    }

    /// @notice 按金库自己的 sources() 顺序设置配比，省得对外重复传一遍地址
    /// @dev vault 必须实现 `sources() returns (address[])`
    function setTargetsForVault(address vault, uint16[] calldata bps) external onlyOwner {
        address[] memory sources = _sourcesOf(vault);
        if (sources.length != bps.length) revert LengthMismatch();
        uint256 total;
        for (uint256 i; i < sources.length; ++i) {
            _bps[vault][sources[i]] = bps[i];
            total += bps[i];
            emit TargetSet(vault, sources[i], bps[i]);
        }
        if (total > 10_000) revert BpsTooHigh();
        totalBpsOf[vault] = total;
        emit TargetsSet(vault, sources, bps);
    }

    function targets(address vault, address[] calldata sources) external view returns (uint16[] memory out) {
        out = new uint16[](sources.length);
        for (uint256 i; i < sources.length; ++i) {
            out[i] = _bps[vault][sources[i]];
        }
    }

    function targetOf(address vault, address source) external view returns (uint16) {
        return _bps[vault][source];
    }

    function _sourcesOf(address vault) private view returns (address[] memory) {
        (bool ok, bytes memory data) = vault.staticcall(abi.encodeWithSignature("sources()"));
        if (!ok || data.length < 64) return new address[](0);
        return abi.decode(data, (address[]));
    }
}
