// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @title Multicall
/// @notice 把本合约自己的多个函数合成**一笔交易**执行（Uniswap V3 periphery / MakerDAO 的同款模式）。
///
/// @dev 关键点：用 `address(this).delegatecall(data[i])`，代码与存储都是本合约的，
///      `msg.sender` 仍是用户 —— 所以子函数行为和直接调用完全一致。
///      （`Multicall3.aggregate` 会把 msg.sender 变成 Multicall3 自己，替 EOA 授权/扣款是错的。）
///
///      ETH 预算：multicall 是 payable，`msg.value` 记进 `_ethBudget`；
///      需要花 ETH 的函数用 `_takeEth(amount)` 从预算里取（delegatecall 里 msg.value 是共享的，
///      不记账就会重复使用同一份 ETH）。退出时把没花完的 ETH 原路退回。
///
///      重入：不能用 OZ 的 `ReentrancyGuard` 当批次锁 —— 内层函数自己也带 `nonReentrant`，
///      delegatecall 会撞同一份 storage 直接 revert。这里用独立的 `_batchDepth` 标记。
abstract contract Multicall {
    /// @dev 本次交易还可以花的 ETH
    uint256 private _ethBudget;
    /// @dev 1 表示正在 multicall 内部（内层函数不再重置预算）
    uint256 private _batchDepth;
    /// @dev 防嵌套 multicall
    uint256 private _batchLock;

    error MulticallReentrant();
    error MulticallNested();
    error EthRefundFailed();

    /// @notice 批量执行本合约的函数，任一子调用失败则整笔回滚
    function multicall(bytes[] calldata data) external payable returns (bytes[] memory results) {
        if (_batchLock != 0) revert MulticallNested();

        _batchLock = 1;
        _batchDepth = 1;
        _ethBudget = msg.value;
        results = new bytes[](data.length);

        for (uint256 i; i < data.length; ++i) {
            (bool ok, bytes memory res) = address(this).delegatecall(data[i]);
            if (!ok) {
                // 原样冒泡，前端拿到的错误与直接调用一致
                assembly {
                    revert(add(res, 32), mload(res))
                }
            }
            results[i] = res;
        }

        _batchDepth = 0;
        uint256 left = _ethBudget;
        _ethBudget = 0;
        _batchLock = 0;
        if (left > 0) _refundEth(left);
    }

    /// @dev 顶层入口：把 msg.value 记成预算，退出时退回没花完的 ETH。
    ///      在 multicall 内部（delegatecall）时什么都不做，预算由 multicall 统一管。
    modifier budgeted() {
        bool top = _batchDepth == 0;
        if (top) {
            if (_batchLock != 0) revert MulticallReentrant();
            _batchLock = 1;
            _ethBudget = msg.value;
        }
        _;
        if (top) {
            uint256 left = _ethBudget;
            _ethBudget = 0;
            _batchLock = 0;
            if (left > 0) _refundEth(left);
        }
    }

    /// @dev 从 ETH 预算里取 `want`（不够就有多少取多少），返回实际取到的量
    function _takeEth(uint256 want) internal returns (uint256 taken) {
        uint256 budget = _ethBudget;
        taken = want < budget ? want : budget;
        if (taken > 0) _ethBudget = budget - taken;
    }

    /// @dev 退还多余的 ETH；退不回去就整笔回滚（宁可失败，也不把用户的 ETH 留在合约里）
    function _refundEth(uint256 amount) private {
        (bool ok,) = msg.sender.call{value: amount}("");
        if (!ok) revert EthRefundFailed();
    }
}
