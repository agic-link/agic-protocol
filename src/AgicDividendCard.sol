// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {ERC721Enumerable} from "@openzeppelin/contracts/token/ERC721/extensions/ERC721Enumerable.sol";
import {ERC721Utils} from "@openzeppelin/contracts/token/ERC721/utils/ERC721Utils.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Base64} from "@openzeppelin/contracts/utils/Base64.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";

import {Multicall} from "./base/Multicall.sol";

interface IWETHDeposit {
    function deposit() external payable;
}

/// @title AgicDividendCard
/// @notice Agic Interest Card（AIC）：ERC-721，按卡权重实时瓜分多个金库不断注入的分红。
/// @dev 分红随上游收益持续进来，所以这里不做任何「周期 / 释放进度」；
///      注入即按权重入账，持卡人任何时候都能把已累计的部分领走。
///      权重 1x / 3x / 5x，三档共 40 份。
///      集成 `Multicall`，且 `mint` 直接收 ETH（支付代币是 WETH 时），一笔交易成单。
contract AgicDividendCard is ERC721, ERC721Enumerable, Ownable, ReentrancyGuard, Multicall {
    using SafeERC20 for IERC20;

    uint256 private constant ACC_PRECISION = 1e18;
    uint256 public constant MAX_REWARD_TOKENS = 4;

    struct Tier {
        uint96 price;
        uint8 weight;
        uint16 maxSupply;
        uint16 minted;
    }

    IERC20 public immutable paymentToken;
    address public treasury;

    Tier[] private _tiers;
    address[] private _rewardTokens;
    mapping(address token => bool) public isRewardToken;

    /// @notice 每个资产「每份权重已累计」的分红（1e18 放大）
    mapping(address token => uint256) public accPerWeight;
    /// @notice 还没有任何卡时进来的分红，等第一张卡
    mapping(address token => uint256) public carry;
    /// @notice 累计注入量，供页面展示
    mapping(address token => uint256) public totalFunded;

    uint256 public totalWeight;

    mapping(uint256 tokenId => uint8 tierId) public tierOf;
    mapping(uint256 tokenId => mapping(address token => uint256)) public rewardDebt;
    mapping(uint256 tokenId => mapping(address token => uint256)) public claimedAmount;

    uint256 private _nextTokenId;

    error ZeroAddress();
    error TierNotSet();
    error SoldOut();
    error NoRewards();
    error NotCardOwner();
    error InvalidShare();
    error NotWethPayment();
    error UnsupportedToken();
    error TokenAlreadyAdded();
    error TooManyTokens();

    event TierAdded(uint8 indexed tierId, uint96 price, uint8 weight, uint16 maxSupply);
    event CardMinted(address indexed to, uint256 indexed tokenId, uint8 tierId, uint256 price);
    event RewardTokenAdded(address indexed token);
    event DividendsFunded(address indexed from, address indexed token, uint256 amount);
    event Claimed(address indexed owner, uint256 indexed tokenId, address indexed token, uint256 amount);
    event TreasurySet(address indexed treasury);

    /// @dev owner_ 显式传入：CREATE2 部署时 msg.sender 是工厂合约（0x4e59b4…），
    ///      若用 msg.sender 当 owner，addTier 之类的 onlyOwner 调用会直接 revert。
    constructor(address paymentToken_, address treasury_, address owner_, string memory name_, string memory symbol_)
        ERC721(name_, symbol_)
        Ownable(owner_)
    {
        if (paymentToken_ == address(0) || treasury_ == address(0) || owner_ == address(0)) revert ZeroAddress();
        paymentToken = IERC20(paymentToken_);
        treasury = treasury_;
    }

    /* ------------------------------- 管理 ------------------------------- */

    function addTier(uint96 price, uint8 weight, uint16 maxSupply) external onlyOwner {
        if (weight == 0) revert InvalidShare();
        _tiers.push(Tier({price: price, weight: weight, maxSupply: maxSupply, minted: 0}));
        emit TierAdded(uint8(_tiers.length - 1), price, weight, maxSupply);
    }

    /// @notice 允许某个资产作为分红发放（WETH / USDC …）
    function addRewardToken(address token) external onlyOwner {
        if (token == address(0)) revert ZeroAddress();
        if (isRewardToken[token]) revert TokenAlreadyAdded();
        if (_rewardTokens.length >= MAX_REWARD_TOKENS) revert TooManyTokens();
        isRewardToken[token] = true;
        _rewardTokens.push(token);
        emit RewardTokenAdded(token);
    }

    function setTreasury(address treasury_) external onlyOwner {
        if (treasury_ == address(0)) revert ZeroAddress();
        treasury = treasury_;
        emit TreasurySet(treasury_);
    }

    /* ------------------------------- 铸造 ------------------------------- */

    function mint(uint8 tierId) external payable nonReentrant budgeted returns (uint256 tokenId) {
        if (tierId >= _tiers.length) revert TierNotSet();
        Tier storage tier = _tiers[tierId];
        if (tier.minted >= tier.maxSupply) revert SoldOut();

        tier.minted += 1;
        // 支付代币是 WETH 时可以直接给 ETH：msg.value 先 wrap，差额再从钱包拉
        _collectPayment(tier.price);

        tokenId = _nextTokenId++;
        _safeMint(msg.sender, tokenId);
        tierOf[tokenId] = tierId;

        uint256 weight = tier.weight;
        // 新卡只参与此后的分红
        for (uint256 i = 0; i < _rewardTokens.length; ++i) {
            address token = _rewardTokens[i];
            rewardDebt[tokenId][token] = (weight * accPerWeight[token]) / ACC_PRECISION;
        }

        totalWeight += weight;

        // carry 只会在 totalWeight == 0 时产生，所以受益的是首张卡
        for (uint256 i = 0; i < _rewardTokens.length; ++i) {
            address token = _rewardTokens[i];
            uint256 carried = carry[token];
            if (carried > 0) {
                carry[token] = 0;
                accPerWeight[token] += (carried * ACC_PRECISION) / totalWeight;
            }
        }

        emit CardMinted(msg.sender, tokenId, tierId, tier.price);
    }

    /// @dev 收付款：优先用本次交易携带的 ETH（wrap 成支付代币），差额再从钱包拉。
    ///      ETH 与 WETH 可以混用，所以「一笔交易买卡」不需要先单独 wrap + approve。
    function _collectPayment(uint256 price) private {
        uint256 fromEth = _takeEth(price);
        if (fromEth > 0) {
            try IWETHDeposit(address(paymentToken)).deposit{value: fromEth}() {}
            catch {
                revert NotWethPayment();
            }
            paymentToken.safeTransfer(treasury, fromEth);
        }
        uint256 rest = price - fromEth;
        if (rest > 0) paymentToken.safeTransferFrom(msg.sender, treasury, rest);
    }

    /* ------------------------------- 分红 ------------------------------- */

    /// @notice 注入一笔分红，立即按当前权重累计；任何人都能调用
    function fundDividends(address token, uint256 amount) external nonReentrant {
        if (!isRewardToken[token]) revert UnsupportedToken();
        if (amount == 0) return;

        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);
        totalFunded[token] += amount;

        if (totalWeight == 0) {
            carry[token] += amount;
        } else {
            accPerWeight[token] += (amount * ACC_PRECISION) / totalWeight;
        }

        emit DividendsFunded(msg.sender, token, amount);
    }

    /// @notice 领取单张卡某个资产的待领分红
    /// @dev 不限制调用者：收益永远打给卡片当前所有者，所以任何人都能代领（代付 gas）
    function claim(uint256 tokenId, address token) external nonReentrant returns (uint256 amount) {
        address cardOwner = ownerOf(tokenId);
        amount = pendingOf(tokenId, token);
        if (amount == 0) revert NoRewards();

        rewardDebt[tokenId][token] = (uint256(_tiers[tierOf[tokenId]].weight) * accPerWeight[token]) / ACC_PRECISION;
        claimedAmount[tokenId][token] += amount;
        IERC20(token).safeTransfer(cardOwner, amount);

        emit Claimed(cardOwner, tokenId, token, amount);
    }

    /// @notice 一次领走这张卡上所有资产的待领分红（前端只发一笔交易）
    function claimAll(uint256 tokenId) external nonReentrant returns (uint256 total) {
        address cardOwner = ownerOf(tokenId);
        uint256 weight = _tiers[tierOf[tokenId]].weight;

        for (uint256 i = 0; i < _rewardTokens.length; ++i) {
            address token = _rewardTokens[i];
            uint256 amount = pendingOf(tokenId, token);
            if (amount == 0) continue;

            rewardDebt[tokenId][token] = (weight * accPerWeight[token]) / ACC_PRECISION;
            claimedAmount[tokenId][token] += amount;
            IERC20(token).safeTransfer(cardOwner, amount);
            total += amount;
            emit Claimed(cardOwner, tokenId, token, amount);
        }

        if (total == 0) revert NoRewards();
    }

    /// @notice 一次领走多张卡上的全部资产（前端「全部领取」只发一笔交易）
    function claimAllTokens(uint256[] calldata tokenIds) external nonReentrant returns (uint256 total) {
        for (uint256 t = 0; t < tokenIds.length; ++t) {
            uint256 tokenId = tokenIds[t];
            address cardOwner = ownerOf(tokenId);

            uint256 weight = _tiers[tierOf[tokenId]].weight;
            for (uint256 i = 0; i < _rewardTokens.length; ++i) {
                address token = _rewardTokens[i];
                uint256 amount = pendingOf(tokenId, token);
                if (amount == 0) continue;

                rewardDebt[tokenId][token] = (weight * accPerWeight[token]) / ACC_PRECISION;
                claimedAmount[tokenId][token] += amount;
                IERC20(token).safeTransfer(cardOwner, amount);
                total += amount;
                emit Claimed(cardOwner, tokenId, token, amount);
            }
        }

        if (total == 0) revert NoRewards();
    }

    /* ------------------------------- 视图 ------------------------------- */

    function pendingOf(uint256 tokenId, address token) public view returns (uint256) {
        ownerOf(tokenId); // 不存在则 revert
        if (!isRewardToken[token]) return 0;

        uint256 gross = (uint256(_tiers[tierOf[tokenId]].weight) * accPerWeight[token]) / ACC_PRECISION;
        uint256 debt = rewardDebt[tokenId][token];
        return gross > debt ? gross - debt : 0;
    }

    /// @notice 全线资产的待领分红，方便前端一次读完
    function pendingAll(uint256 tokenId) external view returns (address[] memory tokens, uint256[] memory amounts) {
        tokens = _rewardTokens;
        amounts = new uint256[](tokens.length);
        for (uint256 i = 0; i < tokens.length; ++i) {
            amounts[i] = pendingOf(tokenId, tokens[i]);
        }
    }

    function rewardTokensLength() external view returns (uint256) {
        return _rewardTokens.length;
    }

    function rewardTokens() external view returns (address[] memory) {
        return _rewardTokens;
    }

    function tiersLength() external view returns (uint256) {
        return _tiers.length;
    }

    function tierInfo(uint8 tierId) external view returns (Tier memory) {
        if (tierId >= _tiers.length) revert TierNotSet();
        return _tiers[tierId];
    }

    /// @notice 某一档的卡面（与 tokenURI 里的 image 完全一致），不需要先铸造
    /// @dev 前端选卡页直接拿它当预览，避免出现「没卡就没有图」的第二套卡面。
    function tierImage(uint8 tierId) external view returns (string memory) {
        if (tierId >= _tiers.length) revert TierNotSet();
        Tier storage tier = _tiers[tierId];
        return string.concat(
            "data:image/svg+xml;base64,", Base64.encode(bytes(_svg(uint256(tier.minted), tier.weight, tier.maxSupply)))
        );
    }

    /// @notice 链上生成 ERC-721 元数据：`data:application/json;base64,...`，image 内嵌 `data:image/svg+xml;base64,...`
    /// @dev 与 Uniswap V3 position NFT 同一套路，不依赖任何外部托管。
    function tokenURI(uint256 tokenId) public view override returns (string memory) {
        ownerOf(tokenId);
        Tier storage tier = _tiers[tierOf[tokenId]];

        string memory json = string.concat(
            '{"name":"',
            name(),
            " #",
            Strings.toString(tokenId),
            '","description":"AGIC yield router interest card. Weight ',
            Strings.toString(tier.weight),
            'x of 40 shares; earns a stream of vault performance fees.","attributes":[{"trait_type":"Weight","value":',
            Strings.toString(tier.weight),
            '},{"trait_type":"Tier","value":"',
            _tierLabel(tier.weight),
            '"}],"image":"data:image/svg+xml;base64,',
            Base64.encode(bytes(_svg(tokenId, tier.weight, tier.maxSupply))),
            '"}'
        );
        return string.concat("data:application/json;base64,", Base64.encode(bytes(json)));
    }

    function _tierLabel(uint8 weight) private pure returns (string memory) {
        if (weight <= 1) return "1x";
        if (weight <= 3) return "3x";
        return "5x";
    }

    /// @dev 颜色与占比都按档位固定：1x 青绿→蓝 / 3x 紫→玫红 / 5x 金→橙红
    function _palette(uint8 weight)
        private
        pure
        returns (string memory colorA, string memory colorB, string memory share)
    {
        if (weight <= 1) return ("#00f0a8", "#1f7bff", "2.5%");
        if (weight <= 3) return ("#b14bff", "#ff1f7a", "7.5%");
        return ("#ffd21f", "#ff4d1a", "12.5%");
    }

    function _svg(uint256 tokenId, uint8 weight, uint16 maxSupply) private pure returns (string memory) {
        string memory defs = _svgDefs(weight);
        string memory art = _svgArt(tokenId, weight, maxSupply);
        return string.concat(
            '<svg xmlns="http://www.w3.org/2000/svg" width="360" height="222" viewBox="0 0 360 222">',
            defs,
            art,
            "</svg>"
        );
    }

    function _svgDefs(uint8 weight) private pure returns (string memory) {
        (string memory colorA, string memory colorB,) = _palette(weight);
        string memory base = string.concat(
            '<defs><linearGradient id="bg" x1="0" y1="0" x2="0.4" y2="1">',
            '<stop offset="0" stop-color="#16203a"/>',
            '<stop offset="0.62" stop-color="#0b0f1c"/>',
            '<stop offset="1" stop-color="#070a12"/></linearGradient>',
            '<clipPath id="card"><rect width="360" height="222" rx="18"/></clipPath>'
        );
        string memory glow = string.concat(
            '<radialGradient id="ga" cx="0.06" cy="0" r="1">',
            '<stop offset="0" stop-color="',
            colorA,
            '" stop-opacity="0.42"/>',
            '<stop offset="0.58" stop-color="',
            colorA,
            '" stop-opacity="0"/></radialGradient>',
            '<radialGradient id="gb" cx="1" cy="1" r="1.1">',
            '<stop offset="0" stop-color="',
            colorB,
            '" stop-opacity="0.36"/>',
            '<stop offset="0.62" stop-color="',
            colorB,
            '" stop-opacity="0"/></radialGradient>'
        );
        string memory paint = string.concat(
            '<linearGradient id="num" x1="0" y1="0" x2="1" y2="0.4">',
            '<stop offset="0" stop-color="',
            colorA,
            '"/>',
            '<stop offset="1" stop-color="',
            colorB,
            '"/></linearGradient>',
            '<linearGradient id="sheen" x1="0" y1="0" x2="0" y2="1">',
            '<stop offset="0" stop-color="#ffffff" stop-opacity="0"/>',
            '<stop offset="0.3" stop-color="#ffffff" stop-opacity="0.13"/>',
            '<stop offset="0.56" stop-color="',
            colorA,
            '" stop-opacity="0.30"/>',
            '<stop offset="1" stop-color="#ffffff" stop-opacity="0"/></linearGradient></defs>'
        );
        return string.concat(base, glow, paint, _defsMark(colorA, colorB));
    }

    /// @dev A 标专用：userSpaceOnUse 跨整个 logo（0→240），颜色从左上的 A 走到右下的 B
    function _defsMark(string memory colorA, string memory colorB) private pure returns (string memory) {
        return string.concat(
            '<linearGradient id="mark" gradientUnits="userSpaceOnUse" x1="20" y1="20" x2="220" y2="220">',
            '<stop offset="0" stop-color="',
            colorA,
            '"/>',
            '<stop offset="1" stop-color="',
            colorB,
            '"/></linearGradient>'
        );
    }

    function _svgArt(uint256 tokenId, uint8 weight, uint16 maxSupply) private pure returns (string memory) {
        string memory canvas = string.concat(
            '<g clip-path="url(#card)">',
            '<rect width="360" height="222" fill="url(#bg)"/>',
            '<rect width="360" height="222" fill="url(#ga)"/>',
            '<rect width="360" height="222" fill="url(#gb)"/>',
            '<g transform="rotate(26 300 0)">',
            '<rect x="252" y="-130" width="104" height="400" fill="url(#sheen)" opacity="0.7"/>',
            "</g>"
        );
        string memory watermark = string.concat(
            '<text x="352" y="240" text-anchor="end" font-family="monospace" font-size="80"',
            ' font-weight="700" letter-spacing="-5" fill="#ffffff" fill-opacity="0.055">AIC</text></g>',
            '<rect x="0.5" y="0.5" width="359" height="221" rx="18" fill="none"',
            ' stroke="#ffffff" stroke-opacity="0.12"/>',
            '<rect width="360" height="1" fill="#ffffff" fill-opacity="0.14"/>',
            _svgTopMark()
        );
        string memory serial = string.concat(
            '<text x="340" y="31" text-anchor="end" font-family="monospace" font-size="11" fill="#ffffff"',
            ' fill-opacity="0.62">#',
            Strings.toString(tokenId),
            " / ",
            Strings.toString(maxSupply),
            "</text>"
        );
        string memory amount = string.concat(
            _svgWeightMark(weight),
            _svgCrossMark(weight),
            '<text x="36" y="150" font-family="monospace" font-size="9" letter-spacing="1.8" fill="#ffffff"',
            ' fill-opacity="0.5">WEIGHT</text>',
            '<text x="20" y="204" font-family="monospace" font-size="12" fill="#ffffff" fill-opacity="0.66">',
            Strings.toString(weight),
            "x CARD</text>"
        );
        string memory share = _svgShare(weight);
        return string.concat(canvas, watermark, serial, amount, share);
    }

    /// @dev 主视觉的数字。1、3、5 用手画的圆头笔画；其余数字仍用字体。
    function _svgWeightMark(uint8 weight) private pure returns (string memory) {
        if (weight == 1) {
            return string.concat(
                '<g fill="none" stroke="url(#num)" stroke-width="8" stroke-linecap="round"',
                ' stroke-linejoin="round"><path d="M38 99L50 91L50 137"/></g>'
            );
        }
        if (weight == 3) {
            // 上下两段弧独立控制：上小环、下大环
            return string.concat(
                '<g fill="none" stroke="url(#num)" stroke-width="7" stroke-linecap="round"',
                ' stroke-linejoin="round">',
                '<path d="M41 105A9 9 0 1 1 50 114"/>',
                '<path d="M50 114A11 11 0 1 1 39 125"/></g>'
            );
        }
        if (weight == 5) {
            // 上横 + 左侧小竖；腹部两段弧合为一组，绕小竖下端 (42,110) 顺时针旋转 15°
            return string.concat(
                '<g fill="none" stroke="url(#num)" stroke-width="7" stroke-linecap="round"',
                ' stroke-linejoin="round">',
                '<path d="M60 97L42 97L42 110"/>',
                '<g transform="rotate(15 42 110)">',
                '<path d="M42 110A15 15 0 0 1 66.2 120.2A13 13 0 0 1 45.9 132.3"/></g></g>'
            );
        }
        return string.concat(
            '<text x="32" y="132" font-family="monospace" font-size="54" font-weight="700"',
            ' fill="url(#num)">',
            Strings.toString(weight),
            "</text>"
        );
    }

    /// @dev 乘号：两根圆头线段交叉，位置随数字的字形宽度与底部走
    function _svgCrossMark(uint8 weight) private pure returns (string memory) {
        string memory x;
        string memory y;
        if (weight == 1) {
            x = "68";
            y = "120";
        } else if (weight == 3) {
            x = "76";
            y = "119";
        } else if (weight == 5) {
            x = "74";
            y = "119";
        } else {
            x = "69";
            y = "114";
        }
        return string.concat(
            '<g transform="translate(',
            x,
            " ",
            y,
            ')" fill="none" stroke="url(#num)" stroke-width="7" stroke-linecap="round">',
            '<path d="M0 0L15 15"/><path d="M15 0L0 15"/></g>'
        );
    }

    /// @dev 左上角品牌标记：网页 logo 的五段彩带，无描边。
    ///      横杠从 146 上移到 120，不然会和下方两条交叉带叠在一起、看着像没有横
    function _svgTopMark() private pure returns (string memory) {
        return string.concat(
            '<g transform="translate(18,9) scale(0.17)" fill="none" stroke="url(#mark)" stroke-width="16"',
            ' stroke-linecap="round" stroke-linejoin="round">',
            '<path d="M120 26 L38 214"/>',
            '<path d="M120 26 L202 214"/>',
            '<path d="M58 120 H182"/>',
            '<path d="M74 214 L170 150"/>',
            '<path d="M166 214 L70 150"/>',
            "</g>",
            '<text x="66" y="32" font-family="monospace" font-size="11" font-weight="700" letter-spacing="2.4"',
            ' fill="#ffffff">AIC</text>'
        );
    }

    function _svgShare(uint8 weight) private pure returns (string memory) {
        (,, string memory shareLabel) = _palette(weight);
        return string.concat(
            '<text x="340" y="196" text-anchor="end" font-family="monospace" font-size="15" font-weight="700"',
            ' fill="#ffffff">',
            shareLabel,
            "</text>",
            '<text x="340" y="210" text-anchor="end" font-family="monospace" font-size="9" letter-spacing="0.9"',
            ' fill="#ffffff" fill-opacity="0.45">OF DIVIDENDS</text>'
        );
    }

    /* ------------------------------ 覆盖 ------------------------------ */

    /// @dev Base 已启用 EIP-7702：EOA 可能带 23 字节委托代码（0xef0100 || address）。
    ///      这类地址仍是钱包，不能按合约要求实现 IERC721Receiver，否则安全转移会失败。
    function _safeMint(address to, uint256 tokenId, bytes memory data) internal override {
        _mint(to, tokenId);
        _checkReceiver(address(0), to, tokenId, data);
    }

    function safeTransferFrom(address from, address to, uint256 tokenId, bytes memory data)
        public
        override(ERC721, IERC721)
    {
        transferFrom(from, to, tokenId);
        _checkReceiver(from, to, tokenId, data);
    }

    function _checkReceiver(address from, address to, uint256 tokenId, bytes memory data) private {
        if (_isDelegatedEOA(to)) return;
        ERC721Utils.checkOnERC721Received(_msgSender(), from, to, tokenId, data);
    }

    function _isDelegatedEOA(address account) private view returns (bool) {
        if (account.code.length != 23) return false;
        bytes memory code = account.code;
        return code[0] == 0xef && code[1] == 0x01 && code[2] == 0x00;
    }

    function _update(address to, uint256 tokenId, address auth)
        internal
        override(ERC721, ERC721Enumerable)
        returns (address)
    {
        return super._update(to, tokenId, auth);
    }

    function _increaseBalance(address account, uint128 value) internal override(ERC721, ERC721Enumerable) {
        super._increaseBalance(account, value);
    }

    function supportsInterface(bytes4 interfaceId) public view override(ERC721, ERC721Enumerable) returns (bool) {
        return super.supportsInterface(interfaceId);
    }
}
