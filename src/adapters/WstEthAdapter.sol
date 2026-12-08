// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IYieldSource} from "../interfaces/IYieldSource.sol";
import {IApySource} from "../interfaces/IApySource.sol";

interface IUniswapV3PoolLike {
    function token0() external view returns (address);

    function token1() external view returns (address);

    function fee() external view returns (uint24);

    function slot0()
        external
        view
        returns (uint160 sqrtPriceX96, int24 tick, uint16 observationIndex, uint16 observationCardinality, uint16 observationCardinalityNext, uint8 feeProtocol, bool unlocked);
}

interface ISwapRouter02Like {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
}

/// @title WstEthAdapter
/// @notice 把金库里的 WETH 换成 wstETH 持有，吃 Lido 质押升值；赎回时再换回 WETH。
/// @dev wstETH 在 Base 是桥接版，没有 `stEthPerToken()`，所以汇率只能从
///      Uniswap V3 的 WETH/wstETH 池子（0.01%）读 sqrtPriceX96。
contract WstEthAdapter is IYieldSource, IApySource {
    using SafeERC20 for IERC20;

    uint256 private constant Q96 = 2 ** 96;
    /// @notice 兑换允许的滑点
    uint16 public constant MAX_SLIPPAGE_BPS = 50;
    /// @notice 单次最多动用池子 WETH 侧余额的比例，避免把池子搬空
    uint16 public constant MAX_POOL_SHARE_BPS = 2_000;
    /// @notice 两次汇率采样最小间隔
    uint64 public constant OBSERVATION_INTERVAL = 12 hours;
    /// @notice 采样过期窗口
    uint64 public constant MAX_OBSERVATION_AGE = 36 hours;
    /// @notice 年化上限，防止样本噪声
    uint16 public constant MAX_OBSERVED_APY_BPS = 2_000;

    address public immutable vault;
    IERC20 public immutable weth;
    IERC20 public immutable wsteth;
    IUniswapV3PoolLike public immutable pool;
    ISwapRouter02Like public immutable router;
    uint24 public immutable poolFee;
    /// @notice pool token0 是否是 WETH（决定汇率方向）
    bool public immutable wethIsToken0;

    /// @notice 上次记录的「1 wstETH 值多少 WETH」（1e18）
    uint256 public lastRateE18;
    uint64 public lastObservedAt;
    uint16 public observedApyBps;

    error ZeroAddress();
    error OnlyVault();
    error AssetMismatch();
    error ObservationTooSoon();
    error SwapFailed();

    constructor(address vault_, address weth_, address wsteth_, address pool_, address router_) {
        if (vault_ == address(0) || weth_ == address(0) || wsteth_ == address(0) || pool_ == address(0) || router_ == address(0)) {
            revert ZeroAddress();
        }
        vault = vault_;
        weth = IERC20(weth_);
        wsteth = IERC20(wsteth_);
        pool = IUniswapV3PoolLike(pool_);
        router = ISwapRouter02Like(router_);
        poolFee = IUniswapV3PoolLike(pool_).fee();

        address token0 = IUniswapV3PoolLike(pool_).token0();
        address token1 = IUniswapV3PoolLike(pool_).token1();
        if (!((token0 == weth_ && token1 == wsteth_) || (token0 == wsteth_ && token1 == weth_))) {
            revert AssetMismatch();
        }
        wethIsToken0 = token0 == weth_;
    }

    modifier onlyVault() {
        if (msg.sender != vault) revert OnlyVault();
        _;
    }

    /* ------------------------------- 汇率 ------------------------------- */

    /// @notice 1 wstETH 值多少 WETH（1e18），直接读池子现货价
    function rateE18() public view returns (uint256) {
        (uint160 sqrtPriceX96,,,,,,) = pool.slot0();
        uint256 priceX96 = (uint256(sqrtPriceX96) * uint256(sqrtPriceX96)) / Q96; // token1 per token0, Q96
        if (priceX96 == 0) return 0;
        // token0 = WETH：price 是 wstETH per WETH，取倒数换成 WETH per wstETH
        if (wethIsToken0) return (1e18 * Q96) / priceX96;
        return (priceX96 * 1e18) / Q96;
    }

    function _wstToWeth(uint256 wstAmount) internal view returns (uint256) {
        uint256 rate = rateE18();
        if (rate == 0) return 0;
        return (wstAmount * rate) / 1e18;
    }

    function _wethToWst(uint256 wethAmount) internal view returns (uint256) {
        uint256 rate = rateE18();
        if (rate == 0) return 0;
        return Math.mulDiv(wethAmount, 1e18, rate, Math.Rounding.Ceil);
    }

    /* ------------------------------- 视图 ------------------------------- */

    function asset() external view returns (address) {
        return address(weth);
    }

    function totalAssets() public view returns (uint256) {
        return _wstToWeth(wsteth.balanceOf(address(this)));
    }

    function maxWithdraw() external view returns (uint256) {
        uint256 held = totalAssets();
        uint256 poolWeth = weth.balanceOf(address(pool));
        uint256 cap = (poolWeth * MAX_POOL_SHARE_BPS) / 10_000;
        return held < cap ? held : cap;
    }

    /// @inheritdoc IApySource
    function apyBps() external view returns (uint256) {
        uint64 at = lastObservedAt;
        if (at == 0) return 0;
        if (block.timestamp > uint256(at) + MAX_OBSERVATION_AGE) return 0;
        return observedApyBps;
    }

    /// @notice 记录一次汇率并更新年化；间隔不足 12 小时会 revert，keeper 会跳过
    function record() external {
        uint64 at = lastObservedAt;
        if (at != 0 && block.timestamp < uint256(at) + OBSERVATION_INTERVAL) revert ObservationTooSoon();

        uint256 rate = rateE18();
        uint256 previous = lastRateE18;
        if (at != 0 && previous > 0 && rate > previous) {
            uint256 growthE18 = ((rate - previous) * 1e18) / previous;
            uint256 annualE18 = (growthE18 * 365 days) / (block.timestamp - at);
            uint256 apy = annualE18 / 1e14; // E18 -> bps
            observedApyBps = uint16(apy > MAX_OBSERVED_APY_BPS ? MAX_OBSERVED_APY_BPS : apy);
        }

        lastRateE18 = rate;
        lastObservedAt = uint64(block.timestamp);
    }

    /* ------------------------------- 存/取 ------------------------------- */

    function deposit(uint256 assets) external onlyVault returns (uint256) {
        if (assets == 0) return 0;
        weth.safeTransferFrom(vault, address(this), assets);

        // 先按现货价算出最少应得的 wstETH，留出滑点
        uint256 expected = _wethToWst(assets);
        uint256 minOut = (expected * (10_000 - MAX_SLIPPAGE_BPS)) / 10_000;

        weth.forceApprove(address(router), assets);
        uint256 out = router.exactInputSingle(
            ISwapRouter02Like.ExactInputSingleParams({
                tokenIn: address(weth),
                tokenOut: address(wsteth),
                fee: poolFee,
                recipient: address(this),
                amountIn: assets,
                amountOutMinimum: minOut,
                sqrtPriceLimitX96: 0
            })
        );
        if (out == 0) revert SwapFailed();
        weth.forceApprove(address(router), 0);
        return assets;
    }

    function withdraw(uint256 assets, address receiver) external onlyVault returns (uint256 received) {
        if (assets == 0) return 0;

        uint256 held = wsteth.balanceOf(address(this));
        uint256 wstIn = _wethToWst(assets);
        if (wstIn > held) wstIn = held;
        if (wstIn == 0) return 0;

        uint256 minOut = (assets * (10_000 - MAX_SLIPPAGE_BPS)) / 10_000;
        wsteth.forceApprove(address(router), wstIn);
        router.exactInputSingle(
            ISwapRouter02Like.ExactInputSingleParams({
                tokenIn: address(wsteth),
                tokenOut: address(weth),
                fee: poolFee,
                recipient: address(this),
                amountIn: wstIn,
                amountOutMinimum: minOut,
                sqrtPriceLimitX96: 0
            })
        );
        wsteth.forceApprove(address(router), 0);

        uint256 balance = weth.balanceOf(address(this));
        received = balance < assets ? balance : assets;
        if (received > 0) weth.safeTransfer(receiver, received);
    }
}
