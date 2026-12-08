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

interface IAerodromePoolLike {
    function token0() external view returns (address);

    function token1() external view returns (address);

    function getAmountOut(uint256 amountIn, address tokenIn) external view returns (uint256);

    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
}

/// @title WstEthAdapter
/// @notice 把 WETH 换成 wstETH 持有，吃 Lido 质押升值；赎回时换回 WETH。
/// @dev 做的是**两个 DEX 的小聚合**：
///      - Uniswap V3 WETH/wstETH 0.01%（费低，适合小额）
///      - Aerodrome volatile WETH/wstETH（深度大，适合大额）
///      兑换时两条路径分别报价取更优那条；记账价取两家的平均，再叠加 ±1% 漂移钳制，
///      避免单池被瞬间砸盘/拉盘时把金库 NAV 带偏。
contract WstEthAdapter is IYieldSource, IApySource {
    using SafeERC20 for IERC20;

    uint256 private constant Q96 = 2 ** 96;
    uint256 private constant ONE = 1e18;

    /// @notice 单次兑换允许的滑点
    uint16 public constant MAX_SLIPPAGE_BPS = 50;
    /// @notice 单次最多动用池子 WETH 侧余额的比例
    uint16 public constant MAX_POOL_SHARE_BPS = 2_000;
    /// @notice 记账价相对上次采样的最大偏离（超过就钳制）
    uint16 public constant MAX_RATE_DRIFT_BPS = 100;
    /// @notice 两次汇率采样最小间隔
    uint64 public constant OBSERVATION_INTERVAL = 12 hours;
    /// @notice 采样过期窗口
    uint64 public constant MAX_OBSERVATION_AGE = 36 hours;
    /// @notice 年化上限，防止样本噪声
    uint16 public constant MAX_OBSERVED_APY_BPS = 2_000;

    address public immutable vault;
    IERC20 public immutable weth;
    IERC20 public immutable wsteth;

    IUniswapV3PoolLike public immutable uniPool;
    uint24 public immutable uniFee;
    IAerodromePoolLike public immutable aeroPool;
    ISwapRouter02Like public immutable router;

    /// @notice 两个池子的 token0 是否都是 WETH（决定汇率方向）
    bool public immutable wethIsToken0;

    /// @notice 上次采样到的「1 wstETH 值多少 WETH」（1e18）
    uint256 public lastRateE18;
    uint64 public lastObservedAt;
    uint16 public observedApyBps;

    error ZeroAddress();
    error OnlyVault();
    error AssetMismatch();
    error ObservationTooSoon();
    error SwapFailed();

    constructor(
        address vault_,
        address weth_,
        address wsteth_,
        address uniPool_,
        address aeroPool_,
        address router_
    ) {
        if (
            vault_ == address(0) || weth_ == address(0) || wsteth_ == address(0) || uniPool_ == address(0)
                || aeroPool_ == address(0) || router_ == address(0)
        ) {
            revert ZeroAddress();
        }
        vault = vault_;
        weth = IERC20(weth_);
        wsteth = IERC20(wsteth_);

        IUniswapV3PoolLike uni = IUniswapV3PoolLike(uniPool_);
        IAerodromePoolLike aero = IAerodromePoolLike(aeroPool_);
        uniPool = uni;
        aeroPool = aero;
        uniFee = uni.fee();
        router = ISwapRouter02Like(router_);

        bool uniOk = _pairMatches(uni.token0(), uni.token1(), weth_, wsteth_);
        bool aeroOk = _pairMatches(aero.token0(), aero.token1(), weth_, wsteth_);
        if (!uniOk || !aeroOk) revert AssetMismatch();
        // 两个池子方向一致才能共用一套换算
        if ((uni.token0() == weth_) != (aero.token0() == weth_)) revert AssetMismatch();
        wethIsToken0 = uni.token0() == weth_;
    }

    function _pairMatches(address token0, address token1, address a, address b) private pure returns (bool) {
        return (token0 == a && token1 == b) || (token0 == b && token1 == a);
    }

    modifier onlyVault() {
        if (msg.sender != vault) revert OnlyVault();
        _;
    }

    /* ------------------------------- 定价 ------------------------------- */

    /// @notice Uniswap V3 现货价：1 wstETH 值多少 WETH（1e18）
    function uniswapRateE18() public view returns (uint256) {
        (uint160 sqrtPriceX96,,,,,,) = uniPool.slot0();
        uint256 priceX96 = (uint256(sqrtPriceX96) * uint256(sqrtPriceX96)) / Q96; // token1 per token0, Q96
        if (priceX96 == 0) return 0;
        return wethIsToken0 ? (ONE * Q96) / priceX96 : (priceX96 * ONE) / Q96;
    }

    /// @notice Aerodrome 实际报价：拿 1 wstETH 去换能得多少 WETH
    function aerodromeRateE18() public view returns (uint256) {
        try aeroPool.getAmountOut(ONE, address(wsteth)) returns (uint256 out) {
            return out;
        } catch {
            return 0;
        }
    }

    /// @notice 两家报价取**较低**的那个做记账价
    /// @dev 会计上宁可低估也不高估：高估会让新存款人吃亏、让 harvest 多提费用。
    ///      单池被砸盘最多把 NAV 压低，再由下面的 ±1% 钳制兜住。
    function rawRateE18() public view returns (uint256) {
        uint256 uni = uniswapRateE18();
        uint256 aero = aerodromeRateE18();
        if (uni == 0) return aero;
        if (aero == 0) return uni;
        return uni < aero ? uni : aero;
    }

    /// @notice 对外记账价：相对上次采样偏离超过 MAX_RATE_DRIFT_BPS 就钳到边界
    /// @dev wstETH/WETH 是稳定锚定，12 小时真实变动 < 0.01%，1% 的窗口足够宽，
    ///      但能把闪电贷级别的瞬时价格冲击限制在 1% 以内。
    function rateE18() public view returns (uint256) {
        uint256 raw = rawRateE18();
        uint256 base = lastRateE18;
        if (raw == 0 || base == 0) return raw;

        uint256 hi = base + (base * MAX_RATE_DRIFT_BPS) / 10_000;
        uint256 lo = base - (base * MAX_RATE_DRIFT_BPS) / 10_000;
        if (raw > hi) return hi;
        if (raw < lo) return lo;
        return raw;
    }

    function _wstToWeth(uint256 wstAmount) internal view returns (uint256) {
        uint256 rate = rateE18();
        if (rate == 0) return 0;
        return (wstAmount * rate) / ONE;
    }

    function _wethToWst(uint256 wethAmount) internal view returns (uint256) {
        uint256 rate = rateE18();
        if (rate == 0) return 0;
        return Math.mulDiv(wethAmount, ONE, rate, Math.Rounding.Ceil);
    }

    /* ------------------------------- 视图 ------------------------------- */

    function asset() external view returns (address) {
        return address(weth);
    }

    function totalAssets() public view returns (uint256) {
        return _wstToWeth(wsteth.balanceOf(address(this)));
    }

    /// @dev 两条路径的可承接量之和，再保守取 20%
    function maxWithdraw() external view returns (uint256) {
        uint256 held = totalAssets();
        uint256 uniLiquidity = weth.balanceOf(address(uniPool));
        uint256 aeroLiquidity = _aeroWethReserve();
        uint256 cap = ((uniLiquidity + aeroLiquidity) * MAX_POOL_SHARE_BPS) / 10_000;
        return held < cap ? held : cap;
    }

    function _aeroWethReserve() internal view returns (uint256 reserve) {
        (bool ok, bytes memory data) = address(aeroPool).staticcall(abi.encodeWithSignature("getReserves()"));
        if (!ok || data.length < 64) return 0;
        (uint256 r0, uint256 r1) = abi.decode(data, (uint256, uint256));
        reserve = wethIsToken0 ? r0 : r1;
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

        uint256 rate = rawRateE18();
        uint256 previous = lastRateE18;
        if (at != 0 && previous > 0 && rate > previous) {
            uint256 growthE18 = ((rate - previous) * ONE) / previous;
            uint256 annualE18 = (growthE18 * 365 days) / (block.timestamp - at);
            uint256 apy = annualE18 / 1e14; // E18 -> bps
            observedApyBps = uint16(apy > MAX_OBSERVED_APY_BPS ? MAX_OBSERVED_APY_BPS : apy);
        }

        lastRateE18 = rate;
        lastObservedAt = uint64(block.timestamp);
    }

    /* ------------------------------- 兑换 ------------------------------- */

    /// @notice 两条路径分别报价，返回更优那条能换到的数量
    function _quoteWethToWst(uint256 amountIn) internal view returns (uint256 best, bool viaUniswap) {
        uint256 uniOut = _uniswapQuote(amountIn, true);
        uint256 aeroOut = _aerodromeQuote(amountIn, true);
        if (aeroOut > uniOut) return (aeroOut, false);
        return (uniOut, true);
    }

    function _quoteWstToWeth(uint256 amountIn) internal view returns (uint256 best, bool viaUniswap) {
        uint256 uniOut = _uniswapQuote(amountIn, false);
        uint256 aeroOut = _aerodromeQuote(amountIn, false);
        if (aeroOut > uniOut) return (aeroOut, false);
        return (uniOut, true);
    }

    /// @dev Uniswap V3 用现货价线性估算，只用于比较两条路径谁更好；
    ///      单笔超过池子 WETH 余额 1% 时线性估算会严重高估，直接判定不可用
    /// @param wethToWst true = 估算「WETH 换 wstETH」的输出，false = 反向
    function _uniswapQuote(uint256 amountIn, bool wethToWst) internal view returns (uint256) {
        uint256 poolWeth = weth.balanceOf(address(uniPool));
        if (poolWeth == 0 || amountIn > poolWeth / 100) return 0;
        (uint160 sqrtPriceX96,,,,,,) = uniPool.slot0();
        uint256 priceX96 = (uint256(sqrtPriceX96) * uint256(sqrtPriceX96)) / Q96; // token1 per token0
        if (priceX96 == 0) return 0;
        // 1e18 上手续费 0.01%
        uint256 afterFee = (amountIn * 9_999) / 10_000;
        // price 是 token1/token0：wethIsToken0 时 WETH→wstETH 是乘 price，反向是除
        if (wethToWst) {
            return wethIsToken0 ? (afterFee * priceX96) / Q96 : (afterFee * Q96) / priceX96;
        }
        return wethIsToken0 ? (afterFee * Q96) / priceX96 : (afterFee * priceX96) / Q96;
    }

    /// @dev Aerodrome 直接问池子 getAmountOut（含手续费与曲线）
    /// @param wethToWst true = 卖出 WETH，false = 卖出 wstETH
    function _aerodromeQuote(uint256 amountIn, bool wethToWst) internal view returns (uint256) {
        address tokenIn = wethToWst ? address(weth) : address(wsteth);
        try aeroPool.getAmountOut(amountIn, tokenIn) returns (uint256 out) {
            return out;
        } catch {
            return 0;
        }
    }

    function _swapWethToWst(uint256 amountIn, uint256 minOut, bool viaUniswap) internal returns (uint256 out) {
        if (viaUniswap) {
            weth.forceApprove(address(router), amountIn);
            out = router.exactInputSingle(
                ISwapRouter02Like.ExactInputSingleParams({
                    tokenIn: address(weth),
                    tokenOut: address(wsteth),
                    fee: uniFee,
                    recipient: address(this),
                    amountIn: amountIn,
                    amountOutMinimum: minOut,
                    sqrtPriceLimitX96: 0
                })
            );
            weth.forceApprove(address(router), 0);
        } else {
            uint256 before = wsteth.balanceOf(address(this));
            weth.safeTransfer(address(aeroPool), amountIn);
            if (wethIsToken0) {
                aeroPool.swap(0, minOut, address(this), "");
            } else {
                aeroPool.swap(minOut, 0, address(this), "");
            }
            out = wsteth.balanceOf(address(this)) - before;
        }
        if (out == 0 || out < minOut) revert SwapFailed();
    }

    function _swapWstToWeth(uint256 amountIn, uint256 minOut, bool viaUniswap) internal returns (uint256 out) {
        if (viaUniswap) {
            wsteth.forceApprove(address(router), amountIn);
            out = router.exactInputSingle(
                ISwapRouter02Like.ExactInputSingleParams({
                    tokenIn: address(wsteth),
                    tokenOut: address(weth),
                    fee: uniFee,
                    recipient: address(this),
                    amountIn: amountIn,
                    amountOutMinimum: minOut,
                    sqrtPriceLimitX96: 0
                })
            );
            wsteth.forceApprove(address(router), 0);
        } else {
            uint256 before = weth.balanceOf(address(this));
            wsteth.safeTransfer(address(aeroPool), amountIn);
            if (wethIsToken0) {
                aeroPool.swap(minOut, 0, address(this), "");
            } else {
                aeroPool.swap(0, minOut, address(this), "");
            }
            out = weth.balanceOf(address(this)) - before;
        }
        if (out == 0 || out < minOut) revert SwapFailed();
    }

    /* ------------------------------- 存/取 ------------------------------- */

    function deposit(uint256 assets) external onlyVault returns (uint256) {
        if (assets == 0) return 0;
        weth.safeTransferFrom(vault, address(this), assets);

        // 滑点上限基于「实际要走的那条路径」的报价，而不是平均价
        (uint256 expected, bool viaUniswap) = _quoteWethToWst(assets);
        uint256 minOut = (expected * (10_000 - MAX_SLIPPAGE_BPS)) / 10_000;
        _swapWethToWst(assets, minOut, viaUniswap);
        return assets;
    }

    function withdraw(uint256 assets, address receiver) external onlyVault returns (uint256 received) {
        if (assets == 0) return 0;

        uint256 held = wsteth.balanceOf(address(this));
        uint256 wstIn = _wethToWst(assets);
        if (wstIn > held) wstIn = held;
        if (wstIn == 0) return 0;

        (uint256 expectedOut, bool viaUniswap) = _quoteWstToWeth(wstIn);
        uint256 minOut = (expectedOut * (10_000 - MAX_SLIPPAGE_BPS)) / 10_000;
        _swapWstToWeth(wstIn, minOut, viaUniswap);

        uint256 balance = weth.balanceOf(address(this));
        received = balance < assets ? balance : assets;
        if (received > 0) weth.safeTransfer(receiver, received);
    }
}
