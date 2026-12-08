// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MockERC20} from "./MockERC20.sol";

/// @notice 最小 Compound V2 cToken 模拟：mint / redeemUnderlying / exchangeRate
contract MockCToken {
    IERC20 public immutable underlying;
    uint256 public exchangeRateStored;
    uint8 public constant decimals = 8;

    mapping(address => uint256) public balanceOf;

    constructor(address underlying_, uint256 exchangeRate_) {
        underlying = IERC20(underlying_);
        exchangeRateStored = exchangeRate_;
    }

    function getCash() external view returns (uint256) {
        return underlying.balanceOf(address(this));
    }

    function mint(uint256 mintAmount) external returns (uint256) {
        underlying.transferFrom(msg.sender, address(this), mintAmount);
        uint256 tokens = (mintAmount * 1e18) / exchangeRateStored;
        balanceOf[msg.sender] += tokens;
        return 0;
    }

    function redeemUnderlying(uint256 redeemAmount) external returns (uint256) {
        uint256 tokens = (redeemAmount * 1e18 + exchangeRateStored - 1) / exchangeRateStored;
        require(balanceOf[msg.sender] >= tokens, "insufficient ctokens");
        require(underlying.balanceOf(address(this)) >= redeemAmount, "insufficient cash");

        balanceOf[msg.sender] -= tokens;
        underlying.transfer(msg.sender, redeemAmount);
        return 0;
    }

    function simulateYield(uint256 bps) external {
        exchangeRateStored = exchangeRateStored + (exchangeRateStored * bps) / 10_000;
    }

    function simulateCashDrop(uint256 amount) external {
        MockERC20(address(underlying)).burn(address(this), amount);
    }

    function simulateCashIn(uint256 amount) external {
        MockERC20(address(underlying)).mint(address(this), amount);
    }
}
