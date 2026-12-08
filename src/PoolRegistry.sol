// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";

import {IPoolRegistry, PoolConfig} from "./interfaces/IPoolRegistry.sol";

/// @title PoolRegistry
/// @notice 每个 vault 的收益源准入、额度上限、退出模式。
/// @dev 权限分层：
///      - DEFAULT_ADMIN（timelock/Safe）：新增/移除池子
///      - OPERATOR（keeper）：改 cap、可开可关 exit-only
///      - GUARDIAN：只能把池子切成 exit-only（出事时止血），不能放开
contract PoolRegistry is IPoolRegistry, AccessControl {
    bytes32 public constant OPERATOR_ROLE = keccak256("AGIC_OPERATOR_ROLE");
    bytes32 public constant GUARDIAN_ROLE = keccak256("AGIC_GUARDIAN_ROLE");

    mapping(address vault => mapping(address source => PoolConfig)) private _pools;

    error ZeroAddress();
    error AlreadyListed(address vault, address source);
    error NotListed(address vault, address source);
    error NotAuthorized();
    error GuardianCanOnlyEnableExitOnly();
    error RiskBpsTooHigh();

    uint16 public constant MAX_RISK_BPS = 10_000;

    event PoolListed(address indexed vault, address indexed source, uint96 cap);
    event PoolDelisted(address indexed vault, address indexed source);
    event CapSet(address indexed vault, address indexed source, uint256 cap);
    event RiskBpsSet(address indexed vault, address indexed source, uint16 riskBps);
    event ExitOnlySet(address indexed vault, address indexed source, bool exitOnly);

    constructor(address admin) {
        if (admin == address(0)) revert ZeroAddress();
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(OPERATOR_ROLE, admin);
        _grantRole(GUARDIAN_ROLE, admin);
    }

    function listPool(address vault, address source, uint96 cap) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (vault == address(0) || source == address(0)) revert ZeroAddress();
        PoolConfig storage p = _pools[vault][source];
        if (p.listed) revert AlreadyListed(vault, source);
        p.listed = true;
        p.cap = cap;
        p.riskBps = MAX_RISK_BPS; // 默认不打折，风险权重由 admin 随后下调
        emit PoolListed(vault, source, cap);
    }

    function delistPool(address vault, address source) external onlyRole(DEFAULT_ADMIN_ROLE) {
        PoolConfig storage p = _pools[vault][source];
        if (!p.listed) revert NotListed(vault, source);
        delete _pools[vault][source];
        emit PoolDelisted(vault, source);
    }

    function setCap(address vault, address source, uint96 cap) external onlyRole(OPERATOR_ROLE) {
        PoolConfig storage p = _pools[vault][source];
        if (!p.listed) revert NotListed(vault, source);
        p.cap = cap;
        emit CapSet(vault, source, cap);
    }

    /// @notice 风险权重：0 = 明确不给它投钱，10000 = 年化不打折
    function setRiskBps(address vault, address source, uint16 riskBps) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (riskBps > MAX_RISK_BPS) revert RiskBpsTooHigh();
        PoolConfig storage p = _pools[vault][source];
        if (!p.listed) revert NotListed(vault, source);
        p.riskBps = riskBps;
        emit RiskBpsSet(vault, source, riskBps);
    }

    function setExitOnly(address vault, address source, bool exitOnly) external {
        bool isOperator = hasRole(OPERATOR_ROLE, msg.sender);
        bool isGuardian = hasRole(GUARDIAN_ROLE, msg.sender) || hasRole(DEFAULT_ADMIN_ROLE, msg.sender);
        if (!isOperator && !isGuardian) revert NotAuthorized();
        if (!isOperator && !exitOnly) revert GuardianCanOnlyEnableExitOnly();

        PoolConfig storage p = _pools[vault][source];
        if (!p.listed) revert NotListed(vault, source);
        p.exitOnly = exitOnly;
        emit ExitOnlySet(vault, source, exitOnly);
    }

    function getPoolConfig(address vault, address source) external view returns (PoolConfig memory) {
        return _pools[vault][source];
    }

    function isListed(address vault, address source) external view returns (bool) {
        return _pools[vault][source].listed;
    }

    function isExitOnly(address vault, address source) external view returns (bool) {
        return _pools[vault][source].exitOnly;
    }

    function capOf(address vault, address source) external view returns (uint256) {
        return _pools[vault][source].cap;
    }

    function riskBpsOf(address vault, address source) external view returns (uint256) {
        return _pools[vault][source].riskBps;
    }
}
