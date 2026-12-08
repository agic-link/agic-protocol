// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

struct PoolConfig {
    bool listed;
    bool exitOnly;
    uint96 cap;
    /// @notice 风险权重，0-10000；0 表示明确不投，10000 表示不打折
    uint16 riskBps;
}

interface IPoolRegistry {
    function getPoolConfig(address vault, address source) external view returns (PoolConfig memory);

    function isListed(address vault, address source) external view returns (bool);

    function isExitOnly(address vault, address source) external view returns (bool);

    function capOf(address vault, address source) external view returns (uint256);

    function riskBpsOf(address vault, address source) external view returns (uint256);
}
