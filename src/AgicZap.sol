// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IERC721Receiver} from "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";

interface IWETHLike is IERC20 {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
}

/// @dev 只用到 paymentToken / tierInfo / mint / transferFrom，布局与 AgicDividendCard 一致
interface IAgicCardLike {
    struct Tier {
        uint96 price;
        uint8 weight;
        uint16 maxSupply;
        uint16 minted;
    }

    function paymentToken() external view returns (address);
    function tierInfo(uint8 tierId) external view returns (Tier memory);
    function mint(uint8 tierId) external returns (uint256 tokenId);
    function transferFrom(address from, address to, uint256 tokenId) external;
}

/// @title AgicZap
/// @notice 用户跟金库 / 利息卡之间的统一入口：ETH 与 WETH 都支持，并且可以把多个动作
///         合成**一笔交易**（钱包只弹一次）。
///
/// @dev 为什么不是 Multicall3：
///      `Multicall3.aggregate` 的每个子调用都是 Multicall3 自己作为 msg.sender，
///      替 EOA 授权 / 拉款是错的。这里用的是 Uniswap V3 periphery、MakerDAO 那一套
///      **自委托 multicall**：`address(this).delegatecall(data[i])`，
///      msg.sender 仍是用户、存储仍是本合约 —— 所以可以任意组合本合约自己的函数，
///      不需要为每个聚合场景写专门的函数。
///
///      用法举例（一笔交易）：
///        multicall{value: 2 ether}([
///          depositTo(wethVault, 1 ether, me), // 1 ETH 直接存进 WETH 金库
///          mintCard(card, 0, me)              // 剩下的 1 ETH 买一张 1x 卡
///        ])
///
///      ETH 预算：multicall 是 payable，msg.value 记进 `_ethBudget`，
///      wrapEth / _fund 都从这里扣，退出时把没花完的 ETH 原路退回。
contract AgicZap is IERC721Receiver {
    using SafeERC20 for IERC20;

    IWETHLike public immutable weth;

    /// @dev 本次交易还能花的 ETH（顶层调用时等于 msg.value）
    uint256 private _ethBudget;
    /// @dev 正在 multicall 中：内层函数不再重复记账 / 上锁
    bool private _batching;
    /// @dev 极简重入锁（multicall 与内层函数共享同一份存储，不能用标准 ReentrancyGuard）
    uint256 private _locked;

    error ZeroAddress();
    error NoValue();
    error TooLittleValue();
    error Reentrant();
    error NestedMulticall();

    constructor(IWETHLike weth_) {
        if (address(weth_) == address(0)) revert ZeroAddress();
        weth = IWETHLike(weth_);
    }

    /* ------------------------------ 组合入口 ------------------------------ */

    /// @notice 把本合约的多个函数合成一笔交易。子调用用 delegatecall 执行，
    ///         msg.sender 仍是用户，所以每个子函数的行为与外层直接调用完全一致。
    function multicall(bytes[] calldata data) external payable returns (bytes[] memory results) {
        if (_locked != 0) revert Reentrant();

        _locked = 1;
        _batching = true;
        _ethBudget = msg.value;
        results = new bytes[](data.length);

        for (uint256 i; i < data.length; ++i) {
            (bool ok, bytes memory res) = address(this).delegatecall(data[i]);
            if (!ok) {
                // 原样冒泡 revert 数据，前端能拿到和直接调用一样的错误
                assembly {
                    revert(add(res, 32), mload(res))
                }
            }
            results[i] = res;
        }

        _batching = false;
        uint256 left = _ethBudget;
        _ethBudget = 0;
        _locked = 0;
        if (left > 0) _refundEth(left);
        _sweepWeth();
    }

    /* ------------------------------ 原子操作 ------------------------------ */

    /// @notice 把本次交易携带的 ETH 里的一部分换成 WETH 放在本合约里。
    /// @dev 单独调用意义不大（残留的 WETH 会在退出时退回），主要是给 multicall 当备料。
    function wrapEth(uint256 amount) external payable topLevel {
        if (amount > _ethBudget) revert TooLittleValue();
        _ethBudget -= amount;
        weth.deposit{value: amount}();
    }

    /// @notice 存入 ERC-4626 金库；WETH 金库可以直接给 ETH
    /// @param vault 金库地址
    /// @param assets 存入数量
    /// @param receiver 份额接收者
    function depositTo(address vault, uint256 assets, address receiver)
        external
        payable
        topLevel
        returns (uint256 shares)
    {
        if (receiver == address(0)) revert ZeroAddress();
        address asset = IERC4626(vault).asset();
        _fund(asset, assets);

        IERC20(asset).forceApprove(vault, assets);
        shares = IERC4626(vault).deposit(assets, receiver);
        IERC20(asset).forceApprove(vault, 0);
    }

    /// @notice 买卡；支付代币是 WETH 时可以直接给 ETH
    /// @param card 卡合约地址
    /// @param tierId 档位
    /// @param receiver 卡片接收者（合约 mint 给自己，再转给用户）
    function mintCard(address card, uint8 tierId, address receiver)
        external
        payable
        topLevel
        returns (uint256 tokenId)
    {
        if (receiver == address(0)) revert ZeroAddress();
        address token = IAgicCardLike(card).paymentToken();
        uint256 price = IAgicCardLike(card).tierInfo(tierId).price;
        _fund(token, price);

        IERC20(token).forceApprove(card, price);
        tokenId = IAgicCardLike(card).mint(tierId);
        IERC20(token).forceApprove(card, 0);

        // mint 发给 msg.sender（本合约），再转给真正的买家
        IAgicCardLike(card).transferFrom(address(this), receiver, tokenId);
    }

    /* ------------------------------ 修饰器 ------------------------------ */

    /// @dev 顶层入口：把 msg.value 记成 ETH 预算并上锁；退出时退多余 ETH、把残留 WETH 退回用户。
    ///      在 multicall 内部（delegatecall）时什么都不做 —— 预算和锁都由 multicall 管。
    modifier topLevel() {
        bool top = !_batching;
        if (top) {
            if (_locked != 0) revert Reentrant();
            _locked = 1;
            _ethBudget = msg.value;
        }
        _;
        if (top) {
            uint256 left = _ethBudget;
            _ethBudget = 0;
            _locked = 0;
            if (left > 0) _refundEth(left);
            // 单独调用 wrapEth 之类会留下 WETH：退出时退回，本合约不沉淀资金
            _sweepWeth();
        }
    }

    /* ------------------------------ 内部 ------------------------------ */

    /// @dev 备好 `amount` 个 `token` 放在本合约里。优先级：
    ///      1. 合约里已经有的（上一个子调用 wrap 出来的 / 剩下的）
    ///      2. ETH 预算现场 wrap（仅 WETH）
    ///      3. 差额从钱包 transferFrom
    ///      所以「一部分 WETH + 一部分 ETH」也是一笔交易搞定，不用先单独 wrap。
    function _fund(address token, uint256 amount) private {
        if (amount == 0) revert NoValue();

        uint256 held = IERC20(token).balanceOf(address(this));
        if (held >= amount) return;

        uint256 missing = amount - held;
        if (token == address(weth) && _ethBudget > 0) {
            uint256 use = missing < _ethBudget ? missing : _ethBudget;
            _ethBudget -= use;
            weth.deposit{value: use}();
            held += use;
            if (held >= amount) return;
            missing = amount - held;
        }

        IERC20(token).safeTransferFrom(msg.sender, address(this), missing);
    }

    /// @dev 多余的 ETH 原路退回；退不回去（收款方拒收）就换成 WETH 给他
    function _refundEth(uint256 amount) private {
        if (amount == 0) return;
        (bool ok,) = msg.sender.call{value: amount}("");
        if (!ok) {
            weth.deposit{value: amount}();
            IERC20(address(weth)).safeTransfer(msg.sender, amount);
        }
    }

    function _sweepWeth() private {
        uint256 dust = weth.balanceOf(address(this));
        if (dust > 0) IERC20(address(weth)).safeTransfer(msg.sender, dust);
    }

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return IERC721Receiver.onERC721Received.selector;
    }

    receive() external payable {}
}
