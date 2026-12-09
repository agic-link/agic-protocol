// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IYieldSource} from "./interfaces/IYieldSource.sol";
import {IApySource} from "./interfaces/IApySource.sol";
import {IPoolRegistry, PoolConfig} from "./interfaces/IPoolRegistry.sol";
import {IAllocationStrategy} from "./interfaces/IAllocationStrategy.sol";
import {Multicall} from "./base/Multicall.sol";

interface IWETHDeposit {
    function deposit() external payable;
}

/// @dev 收费路由只需要一个入口：把一笔费用当场拆成卡池与协议
interface IFeeRouter {
    function split(address asset, uint256 amount) external;
}

/// @title AgicVault
/// @notice 单资产收益聚合 vault（ERC-4626）。份额不 rebasing，收益体现在份额价格上。
/// @dev 资金流：**存款当场按策略给的目标占比铺进各池子**（不再留 idle 等 keeper），
///      只保留 allocBufferBps 的赎回缓冲；withdraw 先吃 idle，不足时按 source 顺序抽回。
///      策略本身是可替换的合约地址（`strategy`），换配比逻辑 = 换地址，资金与份额合约不动。
///      暂停只停存款与再平衡，赎回永远可用。
/// @dev 集成了 `Multicall`：ETH 金库可以直接给 ETH 存（`depositEth`），
///      多个动作也能合成一笔交易，不用再另发一个聚合合约。
contract AgicVault is ERC4626, AccessControl, ReentrancyGuard, Multicall {
    using SafeERC20 for IERC20;

    bytes32 public constant OPERATOR_ROLE = keccak256("AGIC_OPERATOR_ROLE");
    bytes32 public constant GUARDIAN_ROLE = keccak256("AGIC_GUARDIAN_ROLE");

    uint16 public constant MAX_PERFORMANCE_FEE_BPS = 2_000; // 20%
    uint16 public constant MAX_NAV_DROP_BPS = 500; // 5%
    uint16 public constant MAX_POKE_STEP_BPS = 2_500; // 单次 poke 最多搬 25% 总资产
    uint16 public constant MAX_SOURCE_SHARE_BPS = 5_000; // 单池最多占总资产 50%

    struct RebalanceCall {
        address source;
        int256 delta; // >0 存入，<0 取回
    }

    IPoolRegistry public immutable registry;

    /// @notice 分配策略台约。只算「每个池该占多少 bps」，不碰钱；admin 可随时换。
    ///         地址为 0 时回到旧行为（存款全留 idle，等 keeper 调仓）。
    IAllocationStrategy public strategy;
    /// @notice 存款后故意留作赎回缓冲的比例（bps，默认 50 = 0.5%）
    uint16 public allocBufferBps;

    address public treasury;
    uint16 public performanceFeeBps;
    uint16 public maxNavDropBps;
    uint96 public depositCap; // 0 = 不限
    bool public depositsPaused;
    /// @notice 交易总闸：true 时只允许赎回与紧急撤资，停掉调仓 / 免许可 poke / harvest
    bool public tradingHalted;

    /// @notice 上次记账的资产基数，用于计算已实现收益（不受存取款干扰）
    uint256 public accountedAssets;

    uint64 public minRebalanceInterval;
    uint64 public lastRebalanceAt;

    /// @notice 免许可自动调仓（poke）参数
    uint64 public minPokeInterval;
    uint64 public lastPokeAt;
    uint16 public maxPokeStepBps;
    uint16 public minApyGainBps;
    uint16 public maxSourceShareBps;

    address[] private _sources;
    mapping(address source => bool) public isSource;

    error ZeroAddress();
    error SourceAlreadyAdded(address source);
    error SourceNotAdded(address source);
    error SourceAssetMismatch(address source);
    error SourceNotListed(address source);
    error SourceExitOnly(address source);
    error UnknownSource(address source);
    error CapExceeded(address source, uint256 cap);
    error InsufficientLiquidity(uint256 missing);
    error NavDropTooLarge(uint256 navBefore, uint256 navAfter);
    error RebalanceCooldown();
    error SourceNotEmpty(address source);
    error SourceHasBalance(address source);
    error FeeTooHigh();
    error NavDropTooHigh();
    error NotAuthorized();
    error PokeDisabled();
    error PokeParamTooHigh();
    error LengthMismatch();
    error WeightsTooHigh();
    error TradingHalted();
    error ZeroAssets();
    error NotWethVault();

    event SourceAdded(address indexed source);
    event SourceRemoved(address indexed source);
    event Rebalanced(address indexed source, int256 delta);
    event Poked(address indexed from, address indexed to, uint256 amount);
    event PokeParamsSet(uint64 interval, uint16 stepBps, uint16 gainBps, uint16 shareBps);
    event Harvested(uint256 yield, uint256 feeAssets, uint256 feeShares);
    event Synced(uint256 grossAssets, uint256 feeAssets);
    event TreasurySet(address indexed treasury);
    event PerformanceFeeSet(uint16 bps);
    event MaxNavDropSet(uint16 bps);
    event DepositCapSet(uint256 cap);
    event MinRebalanceIntervalSet(uint64 seconds_);
    event DepositsPausedSet(bool paused);
    event TradingHaltedSet(bool halted);
    event EmergencyWithdrawn(address indexed source, uint256 received);
    event TokenRescued(address indexed token, address indexed to, uint256 amount);
    event StrategySet(address indexed strategy);
    event AllocBufferSet(uint16 bps);

    constructor(
        IERC20 asset_,
        string memory name_,
        string memory symbol_,
        IPoolRegistry registry_,
        address admin,
        address treasury_,
        uint16 performanceFeeBps_
    ) ERC4626(asset_) ERC20(name_, symbol_) {
        if (address(registry_) == address(0) || admin == address(0) || treasury_ == address(0)) {
            revert ZeroAddress();
        }
        if (performanceFeeBps_ > MAX_PERFORMANCE_FEE_BPS) revert FeeTooHigh();

        registry = registry_;
        treasury = treasury_;
        performanceFeeBps = performanceFeeBps_;
        maxNavDropBps = 100; // 默认 1%
        minRebalanceInterval = 0;
        minPokeInterval = 1 hours;
        maxPokeStepBps = 1_000; // 单次最多 10%
        minApyGainBps = 25; // 至少多 0.25% 才换仓
        maxSourceShareBps = 3_400; // 单池最多 34%
        allocBufferBps = 50; // 存款后留 0.5% 作赎回缓冲

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(OPERATOR_ROLE, admin);
        _grantRole(GUARDIAN_ROLE, admin);
    }

    /* ------------------------------------------------------------------ */
    /*                            ERC-4626 视图                            */
    /* ------------------------------------------------------------------ */

    /// @dev 份额精度比资产多 6 位，缓解首存通胀攻击（ERC-4626 推荐做法）
    function _decimalsOffset() internal pure override returns (uint8) {
        return 6;
    }

    function totalAssets() public view override returns (uint256 total) {
        total = IERC20(asset()).balanceOf(address(this));
        uint256 len = _sources.length;
        for (uint256 i; i < len; ++i) {
            total += IYieldSource(_sources[i]).totalAssets();
        }
    }

    function maxDeposit(address) public view override returns (uint256) {
        if (depositsPaused) return 0;
        uint256 cap = depositCap;
        if (cap == 0) return type(uint256).max;
        uint256 assets = totalAssets();
        return assets >= cap ? 0 : cap - assets;
    }

    function maxMint(address receiver) public view override returns (uint256) {
        uint256 maxAssets = maxDeposit(receiver);
        if (maxAssets == type(uint256).max) return type(uint256).max;
        return _convertToShares(maxAssets, Math.Rounding.Floor);
    }

    function maxWithdraw(address owner) public view override returns (uint256) {
        uint256 ownerAssets = previewRedeem(balanceOf(owner));
        uint256 available = IERC20(asset()).balanceOf(address(this));
        uint256 len = _sources.length;
        for (uint256 i; i < len; ++i) {
            available += IYieldSource(_sources[i]).maxWithdraw();
        }
        return ownerAssets < available ? ownerAssets : available;
    }

    /* ------------------------------------------------------------------ */
    /*                              存取款                                 */
    /* ------------------------------------------------------------------ */

    function _deposit(address caller, address receiver, uint256 assets, uint256 shares) internal override nonReentrant {
        _sync(0); // 用户操作时顺手把上一段收益结清（不依赖任何后台进程）
        super._deposit(caller, receiver, assets, shares);
        _afterDeposit(assets);
    }

    /// @dev 钱一进来就直接按策略铺进池子，不留闲置
    function _afterDeposit(uint256 assets) private {
        accountedAssets += assets;
        _allocate();
    }

    /// @notice 用 ETH 存入（仅 WETH 金库）。
    /// @dev ETH 与钱包里的 WETH 可以混用：msg.value 先 wrap，差额再从钱包 `transferFrom`。
    ///      这样「一笔交易完成存入」而不需要先 wrap + approve 两笔。
    ///      在 `multicall` 里调用时，msg.value 由 `budgeted` 统一记账分配。
    function depositEth(uint256 assets, address receiver)
        external
        payable
        nonReentrant
        budgeted
        returns (uint256 shares)
    {
        if (assets == 0) revert ZeroAssets();
        if (receiver == address(0)) revert ZeroAddress();

        _sync(0); // 同上：先把收益结清，再按当前净值算份额

        uint256 cap = maxDeposit(receiver);
        if (assets > cap) revert CapExceeded(address(this), cap);

        // 先算份额：此时资产还没进来，价格才是对的
        shares = previewDeposit(assets);

        uint256 fromEth = _takeEth(assets);
        if (fromEth > 0) {
            // asset 不是 WETH（如 USDC 金库）会在这里 revert
            try IWETHDeposit(asset()).deposit{value: fromEth}() {}
            catch {
                revert NotWethVault();
            }
        }

        // 内部已经拿到 fromEth 的 WETH，剩下的用钱包里的 WETH 补
        uint256 rest = assets - fromEth;
        if (rest > 0) IERC20(asset()).safeTransferFrom(msg.sender, address(this), rest);

        _mint(receiver, shares);
        emit Deposit(msg.sender, receiver, assets, shares);
        _afterDeposit(assets);
    }

    function _withdraw(address caller, address receiver, address owner, uint256 assets, uint256 shares)
        internal
        override
        nonReentrant
    {
        _sync(assets); // 赎回前先结清收益；给用户赎回留的现金不会被挪去付费
        _ensureLiquidity(assets);
        super._withdraw(caller, receiver, owner, assets, shares);

        accountedAssets = accountedAssets > assets ? accountedAssets - assets : 0;
        uint256 remaining = totalAssets();
        if (accountedAssets > remaining) accountedAssets = remaining;
    }

    /// @dev 保证 vault 手上有足够 idle 资产完成赎回
    function _ensureLiquidity(uint256 assets) internal {
        uint256 idle = IERC20(asset()).balanceOf(address(this));
        if (idle >= assets) return;

        uint256 needed = assets - idle;
        uint256 len = _sources.length;
        for (uint256 i; i < len && needed > 0; ++i) {
            address source = _sources[i];
            uint256 available = IYieldSource(source).maxWithdraw();
            if (available == 0) continue;
            uint256 amount = available < needed ? available : needed;
            uint256 received = IYieldSource(source).withdraw(amount, address(this));
            if (received >= needed) {
                needed = 0;
            } else {
                needed -= received;
            }
        }
        if (needed > 0) revert InsufficientLiquidity(needed);
    }

    /* ------------------------------------------------------------------ */
    /*                              再平衡                                 */
    /* ------------------------------------------------------------------ */

    /// @notice 按增量计划调仓（operator）。写入顺序无关：合约会先集中撤资，再集中存入。
    function rebalance(RebalanceCall[] calldata calls) external nonReentrant onlyRole(OPERATOR_ROLE) {
        if (tradingHalted) revert TradingHalted();
        if (depositsPaused) revert PokeDisabled();
        uint256 len = calls.length;
        if (len == 0) return;

        address[] memory srcs = new address[](len);
        int256[] memory deltas = new int256[](len);
        for (uint256 i; i < len; ++i) {
            srcs[i] = calls[i].source;
            deltas[i] = calls[i].delta;
        }
        _apply(srcs, deltas);
    }

    /// @notice 一次性把多个池子收敛到目标权重（bps，相对当前 NAV）
    /// @dev 一次交易完成「多池撤资 + 多池存入」，比逐池 poke 省掉 N-1 笔交易的固定开销。
    ///      权重按当前 NAV 现场换算，因此计划不会因为行情变化而失效；超出 cap 的部分自动截断。
    function rebalanceTo(address[] calldata srcs, uint16[] calldata targetBps)
        external
        nonReentrant
        onlyRole(OPERATOR_ROLE)
    {
        if (tradingHalted) revert TradingHalted();
        if (depositsPaused) revert PokeDisabled();
        uint256 len = srcs.length;
        if (len != targetBps.length) revert LengthMismatch();
        if (len == 0) return;

        uint256 nav = totalAssets();
        uint256 totalBps;
        for (uint256 i; i < len; ++i) {
            totalBps += targetBps[i];
        }
        if (totalBps > 10_000) revert WeightsTooHigh();

        int256[] memory deltas = new int256[](len);
        for (uint256 i; i < len; ++i) {
            address source = srcs[i];
            if (!isSource[source]) revert UnknownSource(source);
            PoolConfig memory cfg = registry.getPoolConfig(address(this), source);
            if (!cfg.listed) revert SourceNotListed(source);

            uint256 want = (nav * targetBps[i]) / 10_000;
            if (want > cfg.cap) want = cfg.cap; // 超上限就截断，避免整笔交易失败

            uint256 current = IYieldSource(source).totalAssets();
            deltas[i] = int256(want) - int256(current);
        }
        _apply(srcs, deltas);
    }

    /// @dev 两遍执行：先全部撤资（顺序无关），再全部存入；最后统一校验 NAV 跌幅
    function _apply(address[] memory srcs, int256[] memory deltas) internal {
        uint256 len = srcs.length;
        uint256 navBefore = totalAssets();
        bool hasDeposit;
        for (uint256 i; i < len; ++i) {
            if (deltas[i] > 0) {
                hasDeposit = true;
                break;
            }
        }
        if (hasDeposit && minRebalanceInterval != 0) {
            if (block.timestamp < uint256(lastRebalanceAt) + minRebalanceInterval) revert RebalanceCooldown();
        }

        // 第一遍：校验 + 撤资
        for (uint256 i; i < len; ++i) {
            address source = srcs[i];
            if (!isSource[source]) revert UnknownSource(source);

            PoolConfig memory cfg = registry.getPoolConfig(address(this), source);
            if (!cfg.listed) revert SourceNotListed(source);

            int256 delta = deltas[i];
            if (delta > 0) {
                if (cfg.exitOnly) revert SourceExitOnly(source);
                uint256 amount = uint256(delta);
                uint256 current = IYieldSource(source).totalAssets();
                if (current + amount > cfg.cap) revert CapExceeded(source, cfg.cap);
            } else if (delta < 0) {
                uint256 amount = uint256(-delta);
                uint256 available = IYieldSource(source).maxWithdraw();
                if (amount > available) revert InsufficientLiquidity(amount - available);

                uint256 received = IYieldSource(source).withdraw(amount, address(this));
                if (received == 0) revert InsufficientLiquidity(amount);
                emit Rebalanced(source, delta);
            }
        }

        // 第二遍：存入（此时资金已被集中到 idle）
        for (uint256 i; i < len; ++i) {
            int256 delta = deltas[i];
            if (delta <= 0) continue;

            address source = srcs[i];
            uint256 amount = uint256(delta);
            IERC20(asset()).forceApprove(source, amount);
            IYieldSource(source).deposit(amount);
            // 适配器若没把授权用完，残余额度留着等于长期无限授权，清零
            IERC20(asset()).forceApprove(source, 0);
            emit Rebalanced(source, delta);
        }

        if (hasDeposit) lastRebalanceAt = uint64(block.timestamp);

        uint256 navAfter = totalAssets();
        uint256 maxDrop = (navBefore * maxNavDropBps) / 10_000;
        if (navAfter + maxDrop < navBefore) revert NavDropTooLarge(navBefore, navAfter);
    }

    /* ------------------------------------------------------------------ */
    /*                        免许可自动调仓（poke）                        */
    /* ------------------------------------------------------------------ */

    /// @notice 任何人都可以在冷却结束后调用，把资金朝「年化最高且安全」的池子搬一步
    /// @dev 目标分配由链上规则唯一确定（不接收调用方传入的计划），因此没有自由度：
    ///      只能往「风险加权年化最高」的池子搬，且受 cap / 集中度 / 单步额度 / NAV 限制。
    /// @return from 被撤资的来源（用闲置资金搬时为 0 地址）
    /// @return to 被存入的目标
    /// @return amount 实际搬动的资产数量
    function poke() external nonReentrant returns (address from, address to, uint256 amount) {
        if (tradingHalted) revert TradingHalted();
        if (depositsPaused) revert PokeDisabled();
        if (block.timestamp < uint256(lastPokeAt) + minPokeInterval) revert RebalanceCooldown();
        lastPokeAt = uint64(block.timestamp);

        uint256 navBefore = totalAssets();
        if (navBefore == 0) return (address(0), address(0), 0);

        uint256 shareCap = (navBefore * maxSourceShareBps) / 10_000;
        uint256 stepCap = (navBefore * maxPokeStepBps) / 10_000;

        uint256 bestApy;
        uint256 bestRoom;
        bool unknownApy;
        (to, bestApy, bestRoom, unknownApy) = _bestTarget(shareCap);
        // 报不出年化的源在 _bestTarget 里已被跳过，不会因为「有未知源」就整个停摆
        if (to == address(0)) return (address(0), address(0), 0);

        uint256 idleBefore = IERC20(asset()).balanceOf(address(this));
        amount = idleBefore < bestRoom ? idleBefore : bestRoom;
        if (amount > stepCap) amount = stepCap;

        if (amount == 0) {
            address worst = _worstFunded(bestApy);
            if (worst == address(0)) return (address(0), address(0), 0);

            uint256 hold = IYieldSource(worst).totalAssets();
            uint256 available = IYieldSource(worst).maxWithdraw();
            amount = hold < available ? hold : available;
            if (amount > bestRoom) amount = bestRoom;
            if (amount > stepCap) amount = stepCap;
            if (amount == 0) return (address(0), address(0), 0);

            IYieldSource(worst).withdraw(amount, address(this));
            from = worst;
            // 用实际到手的数量，避免赎回损耗被重复计入
            amount = IERC20(asset()).balanceOf(address(this)) - idleBefore;
            if (amount > bestRoom) amount = bestRoom;
            if (amount == 0) {
                to = address(0);
                return (from, to, 0);
            }
        }

        IERC20(asset()).forceApprove(to, amount);
        IYieldSource(to).deposit(amount);
        lastRebalanceAt = uint64(block.timestamp);

        uint256 navAfter = totalAssets();
        uint256 maxDrop = (navBefore * maxNavDropBps) / 10_000;
        if (navAfter + maxDrop < navBefore) revert NavDropTooLarge(navBefore, navAfter);

        emit Poked(from, to, amount);
    }

    /// @dev 选出「风险加权年化最高、且还有额度」的目标池；报不出利率时置 unknownApy
    function _bestTarget(uint256 shareCap)
        internal
        view
        returns (address best, uint256 bestApy, uint256 bestRoom, bool unknownApy)
    {
        uint256 len = _sources.length;
        for (uint256 i; i < len; ++i) {
            address source = _sources[i];
            PoolConfig memory cfg = registry.getPoolConfig(address(this), source);
            if (!cfg.listed || cfg.exitOnly) continue;
            if (cfg.riskBps == 0) continue; // 风险权重 0 = 明确不投

            uint256 apy = _sourceApyBps(source);
            if (apy == 0) {
                unknownApy = true;
                continue;
            }

            uint256 effective = (apy * cfg.riskBps) / 10_000;
            if (effective <= bestApy) continue;

            uint256 current = IYieldSource(source).totalAssets();
            uint256 cap = cfg.cap < shareCap ? cfg.cap : shareCap;
            if (current >= cap) continue;

            best = source;
            bestApy = effective;
            bestRoom = cap - current;
        }
    }

    /// @dev 选出「风险加权年化比最优池低出 minApyGainBps 以上」且年化最低的资金来源
    function _worstFunded(uint256 bestEffectiveApy) internal view returns (address worst) {
        uint256 worstApy = type(uint256).max;
        uint256 len = _sources.length;
        for (uint256 i; i < len; ++i) {
            address source = _sources[i];
            if (IYieldSource(source).totalAssets() == 0) continue;

            uint256 apy = _sourceApyBps(source);
            uint256 riskBps = registry.riskBpsOf(address(this), source);
            uint256 effective = (apy * riskBps) / 10_000;
            if (effective + minApyGainBps > bestEffectiveApy) continue;
            if (effective >= worstApy) continue;

            worstApy = effective;
            worst = source;
        }
    }

    function _sourceApyBps(address source) internal view returns (uint256) {
        (bool ok, bytes memory data) = source.staticcall(abi.encodeWithSelector(IApySource.apyBps.selector));
        if (!ok || data.length < 32) return 0;
        return abi.decode(data, (uint256));
    }

    /* ------------------------------------------------------------------ */
    /*                               收益费                                */
    /* ------------------------------------------------------------------ */

    /// @notice 结算自上次结算以来的收益，并把绩效费铸成份额给 treasury
    /// @dev 任何人可调：结果只由链上状态决定，提前结算不会改变累计费用
    function harvest() external nonReentrant returns (uint256 feeShares) {
        if (tradingHalted) revert TradingHalted();
        uint256 gross = totalAssets();
        uint256 accounted = accountedAssets;
        if (gross <= accounted) return 0;

        uint256 yield = gross - accounted;
        uint256 feeAssets = (yield * performanceFeeBps) / 10_000;
        uint256 supply = totalSupply();

        if (feeAssets > 0 && supply > 0) {
            uint256 postFeeAssets = gross - feeAssets;
            feeShares = (feeAssets * supply) / postFeeAssets;
            if (feeShares > 0) _mint(treasury, feeShares);
        }

        accountedAssets = gross;
        emit Harvested(yield, feeAssets, feeShares);
    }

    /// @notice 同步结算（**唯一需要调用的结算入口**）
    ///
    /// 与 `harvest` 的区别：绩效费用**现金**付给收费路由，由它当场按比例分给
    /// 卡池和 treasury，所以调用完这一笔，「哪些是给卡的、哪些是给协议的」就已经
    /// 落账了，不需要再有人去赎回份额。
    ///
    /// 谁都能调；用户存取款时也会自动调用，所以**不需要任何后台进程**。
    /// 现金不够（钱都在收益源里）时本次跳过，不阻塞用户操作，下次再结。
    function sync() external nonReentrant returns (uint256 feeAssets) {
        return _sync(0);
    }

    /// @dev 内部版本，供用户操作复用；只结算、不 revert（结算失败不能拖垮存取款）
    /// @param reserve 本次操作还要留住的闲置现金（赎回额），结算不能占用它
    function _sync(uint256 reserve) internal returns (uint256 feeAssets) {
        if (tradingHalted) return 0;

        uint256 gross = totalAssets();
        uint256 accounted = accountedAssets;
        if (gross <= accounted) {
            // 记账基数不应高于实际资产（否则「负收益」会把以后的收益永久吞掉）。自愈一次。
            if (gross < accounted) accountedAssets = gross;
            return 0;
        }

        feeAssets = ((gross - accounted) * performanceFeeBps) / 10_000;
        if (feeAssets == 0) {
            accountedAssets = gross;
            return 0;
        }

        // 钱基本都在收益源里，需要多少现金就取多少回来；取不够（上游暂停等）就本次不结
        uint256 need = feeAssets + reserve;
        uint256 idle = IERC20(asset()).balanceOf(address(this));
        if (idle < need) {
            _pullUpTo(need - idle);
            idle = IERC20(asset()).balanceOf(address(this));
            if (idle < need) return 0;
            // 取回现金后资产可能有一点点变化，按最新值对齐记账基数
            gross = totalAssets();
        }

        // 费用是从金库里付出的，记账基数按扣费后的实际资产对齐
        accountedAssets = gross - feeAssets;
        IERC20(asset()).safeTransfer(treasury, feeAssets);
        // treasury 就是收费路由：让它当场把这一笔拆成「卡池 + 协议」
        if (treasury.code.length > 0) {
            try IFeeRouter(treasury).split(asset(), feeAssets) {} catch {}
        }
        emit Synced(gross, feeAssets);
    }

    /// @dev 尽力从收益源取回 `needed` 现金；取不满也不 revert（结算可以让步，用户操作不能让）
    function _pullUpTo(uint256 needed) private {
        uint256 len = _sources.length;
        for (uint256 i; i < len && needed > 0; ++i) {
            address source = _sources[i];
            uint256 available = IYieldSource(source).maxWithdraw();
            if (available == 0) continue;
            uint256 amount = available < needed ? available : needed;
            try IYieldSource(source).withdraw(amount, address(this)) returns (uint256 received) {
                needed = received >= needed ? 0 : needed - received;
            } catch {
                continue;
            }
        }
    }

    function addSource(address source) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (source == address(0)) revert ZeroAddress();
        if (isSource[source]) revert SourceAlreadyAdded(source);
        if (IYieldSource(source).asset() != asset()) revert SourceAssetMismatch(source);
        if (!registry.isListed(address(this), source)) revert SourceNotListed(source);

        isSource[source] = true;
        _sources.push(source);
        emit SourceAdded(source);
    }

    function removeSource(address source) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (!isSource[source]) revert SourceNotAdded(source);
        if (IYieldSource(source).totalAssets() != 0) revert SourceHasBalance(source);

        uint256 len = _sources.length;
        for (uint256 i; i < len; ++i) {
            if (_sources[i] == source) {
                _sources[i] = _sources[len - 1];
                _sources.pop();
                break;
            }
        }
        isSource[source] = false;
        IERC20(asset()).forceApprove(source, 0);
        emit SourceRemoved(source);
    }

    function sources() external view returns (address[] memory) {
        return _sources;
    }

    /* ------------------------------------------------------------------ */
    /*                         存款后自动分配                            */
    /* ------------------------------------------------------------------ */

    /// @notice 手动触发一次「按策略铺满」（写入路径不会自动跑，除非有人存钱或调这个）
    /// @dev 免许可：目标占比由策略合约唯一确定，调用者无法指定任何参数
    function allocate() external nonReentrant {
        if (tradingHalted) revert TradingHalted();
        _allocate();
    }

    /// @dev 按策略给的目标 bps 把 idle 资金铺进各池子。
    ///      单个池子失败（上游满仓 / 暂停 / 适配器异常）只跳过它，不会拖垮整笔存款。
    function _allocate() internal {
        IAllocationStrategy strat = strategy;
        if (address(strat) == address(0)) return;

        uint256 len = _sources.length;
        if (len == 0) return;

        address[] memory srcs = new address[](len);
        for (uint256 i; i < len; ++i) srcs[i] = _sources[i];

        uint16[] memory bps;
        try strat.targets(address(this), srcs) returns (uint16[] memory t) {
            bps = t;
        } catch {
            return; // 策略异常就保持原状，不让存款回滚
        }
        if (bps.length != len) return;

        uint256 nav = totalAssets();
        if (nav == 0) return;

        uint256 idle = IERC20(asset()).balanceOf(address(this));
        if (idle == 0) return;

        // 只把「超出缓冲」的部分投出去；缓冲留在 vault 里应对赎回
        uint256 buffer = (nav * allocBufferBps) / 10_000;
        uint256 budget = idle > buffer ? idle - buffer : 0;
        if (budget == 0) return;

        uint256 shareCap = (nav * maxSourceShareBps) / 10_000;
        uint256 spent;

        for (uint256 i; i < len && spent < budget; ++i) {
            spent += _tryAllocate(srcs[i], bps[i], nav, shareCap, budget - spent);
        }

        if (spent > 0) lastRebalanceAt = uint64(block.timestamp);

        // 仍然守一道 NAV 跌幅：适配器抽风导致资产变少就回滚存款
        uint256 navAfter = totalAssets();
        if (navAfter + (nav * maxNavDropBps) / 10_000 < nav) revert NavDropTooLarge(nav, navAfter);
    }

    /// @dev 把单个池子补到目标占比，返回实际投出去的数量。
    ///      任何一道限制（集中度 / 上游 cap / 预算 / exitOnly）只截断不报错。
    function _tryAllocate(address source, uint16 target, uint256 nav, uint256 shareCap, uint256 left)
        private
        returns (uint256 delta)
    {
        if (target == 0 || left == 0) return 0;

        PoolConfig memory cfg = registry.getPoolConfig(address(this), source);
        if (!cfg.listed || cfg.exitOnly || cfg.riskBps == 0) return 0;

        uint256 current = IYieldSource(source).totalAssets();
        uint256 want = (nav * target) / 10_000;
        if (want <= current) return 0;

        delta = want - current;
        if (current >= shareCap || current >= cfg.cap) return 0;

        uint256 shareRoom = shareCap - current;
        if (delta > shareRoom) delta = shareRoom;

        uint256 capRoom = uint256(cfg.cap) - current;
        if (delta > capRoom) delta = capRoom;

        if (delta > left) delta = left;
        if (delta == 0) return 0;

        IERC20 token = IERC20(asset());
        token.forceApprove(source, delta);
        try IYieldSource(source).deposit(delta) {
            emit Rebalanced(source, int256(delta));
        } catch {
            delta = 0; // 单个池子出事不影响其它池子，也不会让存款失败
        }
        token.forceApprove(source, 0);
    }

    /* ------------------------------------------------------------------ */
    /*                              参数管理                               */
    /* ------------------------------------------------------------------ */

    function setTreasury(address treasury_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (treasury_ == address(0)) revert ZeroAddress();
        treasury = treasury_;
        emit TreasurySet(treasury_);
    }

    /// @notice 换分配策略：只改地址，资金与份额完全不动
    function setStrategy(address strategy_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        strategy = IAllocationStrategy(strategy_);
        emit StrategySet(strategy_);
    }

    function setAllocBuffer(uint16 bps) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (bps > 1_000) revert FeeTooHigh(); // 缓冲最多 10%
        allocBufferBps = bps;
        emit AllocBufferSet(bps);
    }

    function setPerformanceFee(uint16 bps) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (bps > MAX_PERFORMANCE_FEE_BPS) revert FeeTooHigh();
        performanceFeeBps = bps;
        emit PerformanceFeeSet(bps);
    }

    function setMaxNavDrop(uint16 bps) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (bps > MAX_NAV_DROP_BPS) revert NavDropTooHigh();
        maxNavDropBps = bps;
        emit MaxNavDropSet(bps);
    }

    function setDepositCap(uint96 cap) external onlyRole(DEFAULT_ADMIN_ROLE) {
        depositCap = cap;
        emit DepositCapSet(cap);
    }

    function setMinRebalanceInterval(uint64 seconds_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        minRebalanceInterval = seconds_;
        emit MinRebalanceIntervalSet(seconds_);
    }

    /// @notice 调整免许可调仓（poke）的护栏
    function setPokeParams(uint64 interval, uint16 stepBps, uint16 gainBps, uint16 shareBps)
        external
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        if (stepBps > MAX_POKE_STEP_BPS || shareBps > MAX_SOURCE_SHARE_BPS) revert PokeParamTooHigh();
        minPokeInterval = interval;
        maxPokeStepBps = stepBps;
        minApyGainBps = gainBps;
        maxSourceShareBps = shareBps;
        emit PokeParamsSet(interval, stepBps, gainBps, shareBps);
    }

    /// @notice guardian 只能暂停；恢复需要 admin
    function setDepositsPaused(bool paused) external {
        if (paused) {
            if (!hasRole(GUARDIAN_ROLE, msg.sender) && !hasRole(DEFAULT_ADMIN_ROLE, msg.sender)) {
                revert NotAuthorized();
            }
        } else if (!hasRole(DEFAULT_ADMIN_ROLE, msg.sender)) {
            revert NotAuthorized();
        }
        depositsPaused = paused;
        emit DepositsPausedSet(paused);
    }

    /// @notice 交易总闸：打开后停止调仓 / poke / harvest，赎回不受影响
    /// @dev 与 setDepositsPaused 同权限模式：guardian 能拉闸，只有 admin 能合闸
    function setTradingHalted(bool halted) external {
        if (halted) {
            if (!hasRole(GUARDIAN_ROLE, msg.sender) && !hasRole(DEFAULT_ADMIN_ROLE, msg.sender)) {
                revert NotAuthorized();
            }
        } else if (!hasRole(DEFAULT_ADMIN_ROLE, msg.sender)) {
            revert NotAuthorized();
        }
        tradingHalted = halted;
        emit TradingHaltedSet(halted);
    }

    /* ------------------------------------------------------------------ */
    /*                              应急处置                                */
    /* ------------------------------------------------------------------ */

    /// @notice 紧急把某个收益源的资金全部抽回 idle，用于适配器故障 / 被攻破 / 报价异常
    /// @dev 只撤不投，无视 cap 与风险权重；金额上限取 maxWithdraw，读不到就直接试全量
    ///      guardian 也能调，因为这是纯粹的止血动作
    function emergencyWithdrawSource(address source) external nonReentrant returns (uint256 received) {
        if (!hasRole(GUARDIAN_ROLE, msg.sender) && !hasRole(DEFAULT_ADMIN_ROLE, msg.sender)) {
            revert NotAuthorized();
        }
        if (!isSource[source]) revert UnknownSource(source);

        uint256 amount = IYieldSource(source).totalAssets();
        if (amount == 0) return 0;

        try IYieldSource(source).maxWithdraw() returns (uint256 available) {
            if (available < amount) amount = available;
        } catch {
            // maxWithdraw 自己坏了就直接试全量，让 withdraw 去报真实错误
        }
        if (amount == 0) return 0;

        uint256 before = IERC20(asset()).balanceOf(address(this));
        IYieldSource(source).withdraw(amount, address(this));
        received = IERC20(asset()).balanceOf(address(this)) - before;
        emit EmergencyWithdrawn(source, received);
    }

    /// @notice 救出误转进来的其它代币；**底层资产永远不允许动**，那是用户的存款
    function rescueToken(address token, address to, uint256 amount) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (token == address(0) || to == address(0)) revert ZeroAddress();
        if (token == asset()) revert NotAuthorized();
        IERC20(token).safeTransfer(to, amount);
        emit TokenRescued(token, to, amount);
    }
}
