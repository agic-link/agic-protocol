// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {IYieldSource} from "../../src/interfaces/IYieldSource.sol";
import {IApySource} from "../../src/interfaces/IApySource.sol";
import {MockERC20} from "./MockERC20.sol";

/// @notice 最小收益源：资产原样存放，可模拟收益/亏损/退出罚金与年化
contract MockYieldSource is IYieldSource, IApySource {
    IERC20 public immutable underlying;
    address public immutable vault;
    uint256 public penaltyBps;
    uint256 public reportedApyBps;
    bool public depositReverts;

    constructor(address asset_, address vault_) {
        underlying = IERC20(asset_);
        vault = vault_;
    }

    modifier onlyVault() {
        require(msg.sender == vault, "only vault");
        _;
    }

    function setPenalty(uint256 bps) external {
        penaltyBps = bps;
    }

    /// @notice 模拟上游池子坏掉（满仓/暂停/被攻破），用于验证 vault 的单池容错
    function setDepositRevert(bool value) external {
        depositReverts = value;
    }

    function setApyBps(uint256 bps) external {
        reportedApyBps = bps;
    }

    function apyBps() external view returns (uint256) {
        return reportedApyBps;
    }

    function asset() external view returns (address) {
        return address(underlying);
    }

    function totalAssets() external view returns (uint256) {
        return underlying.balanceOf(address(this));
    }

    function maxWithdraw() external view returns (uint256) {
        return underlying.balanceOf(address(this));
    }

    function deposit(uint256 assets) external onlyVault returns (uint256) {
        require(!depositReverts, "deposit reverted");
        underlying.transferFrom(vault, address(this), assets);
        return assets;
    }

    function withdraw(uint256 assets, address receiver) external onlyVault returns (uint256 received) {
        uint256 balance = underlying.balanceOf(address(this));
        uint256 payout = assets < balance ? assets : balance;
        uint256 penalty = (payout * penaltyBps) / 10_000;
        if (penalty > 0) MockERC20(address(underlying)).burn(address(this), penalty);
        received = payout - penalty;
        underlying.transfer(receiver, received);
    }

    function simulateYield(uint256 amount) external {
        MockERC20(address(underlying)).mint(address(this), amount);
    }

    function simulateLoss(uint256 amount) external {
        MockERC20(address(underlying)).burn(address(this), amount);
    }
}
