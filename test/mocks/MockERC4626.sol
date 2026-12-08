// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";

import {MockERC20} from "./MockERC20.sol";

/// @notice 标准 ERC-4626 假池，用于验证通用适配器
contract MockERC4626 is ERC4626 {
    constructor(IERC20 asset_) ERC4626(asset_) ERC20("Mock 4626", "M4626") {}

    function simulateYield(uint256 amount) external {
        MockERC20(address(asset())).mint(address(this), amount);
    }
}
