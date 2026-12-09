// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IERC721Receiver} from "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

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
/// @notice 把「ETH 换 WETH + 授权 + 存入/买卡」压成一笔交易，钱包只弹一次。
///
/// @dev 为什么不能直接用 Multicall3：
///      `Multicall3.aggregate` 里每个子调用都是 **Multicall3 自己** 作为 msg.sender，
///      所以 `token.approve(...)` 变成替 Multicall3 授权，`vault.deposit` 也会拉 Multicall3 的钱，
///      对 EOA 完全没用（delegatecall 版本则会串存储，也不行）。
///      正确做法就是本合约这种「集中代付」：用户把 ETH 或 ERC20 交给 zap，
///      zap 持有 → 授权下游 → 调下游 → 把凭证（份额 / NFT）直接发给用户。
///
///      两种付款方式都支持：
///      - `msg.value > 0`：把 ETH wrap 成 WETH 再用（只支持 WETH 计价的目标）
///      - `msg.value == 0`：从钱包 `transferFrom` ERC20（需要先 approve 本合约）
contract AgicZap is IERC721Receiver, ReentrancyGuard {
    using SafeERC20 for IERC20;

    IWETHLike public immutable weth;

    error ZeroAddress();
    error UnexpectedToken();
    error NoValue();

    constructor(IWETHLike weth_) {
        if (address(weth_) == address(0)) revert ZeroAddress();
        weth = weth_;
    }

    /* ------------------------------- 金库 ------------------------------- */

    /// @notice 存入 ERC-4626 金库；WETH 金库可以直接给 ETH
    /// @param vault 金库地址
    /// @param assets 存入数量（给 ETH 时要与 msg.value 一致或更小，多余的会退回）
    /// @param receiver 份额接收者
    function depositTo(address vault, uint256 assets, address receiver)
        external
        payable
        nonReentrant
        returns (uint256 shares)
    {
        if (receiver == address(0)) revert ZeroAddress();
        address asset = IERC4626(vault).asset();
        _fund(asset, assets);

        IERC20(asset).forceApprove(vault, assets);
        shares = IERC4626(vault).deposit(assets, receiver);
        IERC20(asset).forceApprove(vault, 0);

        _sweep(asset);
    }

    /* ------------------------------ 利息卡 ------------------------------ */

    /// @notice 买卡；支付代币是 WETH 时可以直接给 ETH
    /// @param card 卡合约地址
    /// @param tierId 档位
    /// @param receiver 卡片接收者（合约 mint 给自己，再转给用户）
    function mintCard(address card, uint8 tierId, address receiver)
        external
        payable
        nonReentrant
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

        _sweep(token);
    }

    /* ------------------------------ 内部 ------------------------------ */

    /// @dev 备好 `amount` 个 `token` 放在本合约里。
    ///      msg.value 先 wrap 成 WETH，差额再从钱包拉 WETH/ERC20 ——
    ///      所以「钱包里一部分 WETH + 一部分 ETH」也是一笔交易搞定，不用先单独 wrap。
    function _fund(address token, uint256 amount) private {
        if (amount == 0) revert NoValue();

        uint256 value = msg.value;
        if (value > 0) {
            if (token != address(weth)) revert UnexpectedToken();
            if (value > amount) {
                weth.deposit{value: amount}();
                _refundEth(value - amount);
                return;
            }
            weth.deposit{value: value}();
        }

        uint256 rest = amount - value;
        if (rest > 0) IERC20(token).safeTransferFrom(msg.sender, address(this), rest);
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

    /// @dev 下游没拉走的余额退回给调用者，本合约不沉淀资金
    function _sweep(address token) private {
        uint256 left = IERC20(token).balanceOf(address(this));
        if (left > 0) IERC20(token).safeTransfer(msg.sender, left);
    }

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return IERC721Receiver.onERC721Received.selector;
    }
}
