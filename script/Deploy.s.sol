// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {AgicVault} from "../src/AgicVault.sol";
import {PoolRegistry} from "../src/PoolRegistry.sol";
import {AgicDividendCard} from "../src/AgicDividendCard.sol";
import {AgicFeeRouter} from "../src/AgicFeeRouter.sol";
import {AgicZap, IWETHLike} from "../src/AgicZap.sol";
import {AaveV3Adapter} from "../src/adapters/AaveV3Adapter.sol";
import {CompoundV3Adapter} from "../src/adapters/CompoundV3Adapter.sol";
import {CompoundV2Adapter} from "../src/adapters/CompoundV2Adapter.sol";
import {ERC4626Adapter} from "../src/adapters/ERC4626Adapter.sol";
import {RiskWeightedStrategy} from "../src/strategy/RiskWeightedStrategy.sol";

/// @notice Base 部署脚本（fork 本地演练 / 未来测试网）
/// 用法：
///   $env:BASE_RPC_URL="https://..."
///   forge script script/Deploy.s.sol --rpc-url base --broadcast
/// 角色地址通过环境变量覆盖，缺省用部署者：
///   AGIC_ADMIN / AGIC_TREASURY / AGIC_PERF_FEE_BPS / AGIC_SALT_NS
/// 注：AIC 卡的分红权重默认 1x/3x/5x，上限 14/7/3，价格 1/3/5 WETH。
///
/// @dev 全部用 CREATE2 固定 salt 部署：同一 AGIC_SALT_NS + 同一部署私钥 ⇒ 任何全新 fork 上
///      得到的地址完全一致，`.env` 写一次就不用再改。合约改了想换地址就 bump namespace（v1 → v2），
///      不要改 key，否则地址会莫名其妙地变。部署完会把地址写进 deployments/<chainId>.json。
contract Deploy is Script {
    address internal constant WETH = 0x4200000000000000000000000000000000000006;
    address internal constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;

    address internal constant AAVE_POOL = 0xA238Dd80C259a72e81d7e4664a9801593F98d1c5;
    address internal constant A_BAS_WETH = 0xD4a0e0b9149BCee3C920d2E00b5dE09138fd8bb7;
    address internal constant A_BAS_USDC = 0x4e65fE4DbA92790696d040ac24Aa414708F5c0AB;
    address internal constant COMET_USDC = 0xb125E6687d4313864e53df431d5425969c15Eb2F;

    // Morpho (MetaMorpho) Gauntlet USDC Prime，Base 上 TVL 最大的 USDC 金库之一
    address internal constant MORPHO_GAUNTLET_USDC = 0xeE8F4eC5672F09119b96Ab6fB59C27E1b7e44b61;
    // Morpho Steakhouse High Yield USDC v1.1：约 4.6%~5.4%，TVL 约 81 万
    address internal constant MORPHO_STEAKHOUSE_HY_USDC = 0xBEEFA7B88064FeEF0cEe02AAeBBd95D30df3878F;
    // Yearn OG USDC：约 4.2%~4.8%，TVL 约 200 万
    address internal constant YEARN_OG_USDC = 0xef417a2512C5a41f69AE4e021648b69a7CdE5D03;

    /// @dev salt = keccak256(namespace ‖ 角色名)，见合约头注释
    function _salt(bytes32 namespace_, string memory key) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(namespace_, key));
    }

    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(pk);
        address admin = vm.envOr("AGIC_ADMIN", deployer);
        address treasury = vm.envOr("AGIC_TREASURY", deployer);
        uint16 perfFeeBps = uint16(vm.envOr("AGIC_PERF_FEE_BPS", uint256(1_000)));
        string memory saltNs = vm.envOr("AGIC_SALT_NS", string("agic-base-v1"));
        bytes32 ns = keccak256(bytes(saltNs));

        vm.startBroadcast(pk);

        PoolRegistry registry = new PoolRegistry{salt: _salt(ns, "pool-registry")}(admin);

        AgicVault wethVault = new AgicVault{salt: _salt(ns, "weth-vault")}(
            IERC20(WETH), "AGIC WETH", "agWETH", registry, admin, treasury, perfFeeBps
        );
        AgicVault usdcVault = new AgicVault{salt: _salt(ns, "usdc-vault")}(
            IERC20(USDC), "AGIC USDC", "agUSDC", registry, admin, treasury, perfFeeBps
        );

        AaveV3Adapter wethAave =
            new AaveV3Adapter{salt: _salt(ns, "weth-aave")}(address(wethVault), AAVE_POOL, WETH, A_BAS_WETH);
        registry.listPool(address(wethVault), address(wethAave), type(uint96).max);
        wethVault.addSource(address(wethAave));
        vm.serializeAddress("agic", "wethAaveAdapter", address(wethAave));

        {
            AaveV3Adapter usdcAave =
                new AaveV3Adapter{salt: _salt(ns, "usdc-aave")}(address(usdcVault), AAVE_POOL, USDC, A_BAS_USDC);
            registry.listPool(address(usdcVault), address(usdcAave), type(uint96).max);
            usdcVault.addSource(address(usdcAave));
            vm.serializeAddress("agic", "usdcAaveAdapter", address(usdcAave));
            console2.log("USDC Aave adapter:", address(usdcAave));
        }
        {
            CompoundV3Adapter usdcComet =
                new CompoundV3Adapter{salt: _salt(ns, "usdc-comet")}(address(usdcVault), COMET_USDC, USDC);
            registry.listPool(address(usdcVault), address(usdcComet), type(uint96).max);
            usdcVault.addSource(address(usdcComet));
            vm.serializeAddress("agic", "usdcCometAdapter", address(usdcComet));
            console2.log("USDC Comet adapter:", address(usdcComet));
        }
        {
            ERC4626Adapter usdcMorpho =
                new ERC4626Adapter{salt: _salt(ns, "usdc-morpho-gauntlet")}(address(usdcVault), MORPHO_GAUNTLET_USDC);
            registry.listPool(address(usdcVault), address(usdcMorpho), type(uint96).max);
            usdcVault.addSource(address(usdcMorpho));
            // 抵押物 cbBTC 91% / WETH 7%，单一市场集中度高，略微折价
            registry.setRiskBps(address(usdcVault), address(usdcMorpho), 8_000);
            usdcMorpho.record(); // 打一个份额价基准，12 小时后第二次采样才有年化
            vm.serializeAddress("agic", "usdcMorphoAdapter", address(usdcMorpho));
            console2.log("USDC Morpho adapter:", address(usdcMorpho));
        }
        {
            ERC4626Adapter usdcSteakhouse = new ERC4626Adapter{salt: _salt(ns, "usdc-morpho-steakhouse")}(
                address(usdcVault), MORPHO_STEAKHOUSE_HY_USDC
            );
            registry.listPool(address(usdcVault), address(usdcSteakhouse), type(uint96).max);
            usdcVault.addSource(address(usdcSteakhouse));
            // 抵押物以 cbXRP/cbLTC/cbADA 为主（白名单占比 ~3%），风险权重压到一半
            registry.setRiskBps(address(usdcVault), address(usdcSteakhouse), 5_000);
            usdcSteakhouse.record();
            vm.serializeAddress("agic", "usdcSteakhouseAdapter", address(usdcSteakhouse));
            console2.log("USDC Steakhouse adapter:", address(usdcSteakhouse));
        }
        {
            ERC4626Adapter usdcYearn =
                new ERC4626Adapter{salt: _salt(ns, "usdc-yearn-og")}(address(usdcVault), YEARN_OG_USDC);
            registry.listPool(address(usdcVault), address(usdcYearn), type(uint96).max);
            usdcVault.addSource(address(usdcYearn));
            // cbXRP 占 62%，cbBTC 占 32%
            registry.setRiskBps(address(usdcVault), address(usdcYearn), 5_500);
            usdcYearn.record();
            vm.serializeAddress("agic", "usdcYearnAdapter", address(usdcYearn));
            console2.log("USDC Yearn adapter:", address(usdcYearn));
        }

        // 可选：Compound V2 系（Moonwell 等）。需显式提供 cToken 地址，且先确认 getCash 足够
        address moonwellWeth = vm.envOr("MOONWELL_WETH_CTOKEN", address(0));
        if (moonwellWeth != address(0)) {
            CompoundV2Adapter wethMoonwell =
                new CompoundV2Adapter{salt: _salt(ns, "weth-moonwell")}(address(wethVault), moonwellWeth, WETH);
            registry.listPool(address(wethVault), address(wethMoonwell), type(uint96).max);
            wethVault.addSource(address(wethMoonwell));
            vm.serializeAddress("agic", "wethMoonwellAdapter", address(wethMoonwell));
            console2.log("WETH Moonwell adapter:", address(wethMoonwell));
        }

        // AIC 分红卡：双池 —— WETH vault 的绩效费发 WETH，USDC vault 的发 USDC
        // 三档：12 / 6 / 2 张，共 40 份（单卡 2.5% / 7.5% / 12.5%）
        // 图片由合约链上生成（data:application/json;base64，image 内嵌 SVG）
        AgicDividendCard card =
            new AgicDividendCard{salt: _salt(ns, "dividend-card")}(WETH, treasury, admin, "Agic Interest Card", "AIC");
        card.addTier(1 ether, 1, 12);
        card.addTier(3 ether, 3, 6);
        card.addTier(5 ether, 5, 2);
        card.addRewardToken(WETH);
        card.addRewardToken(USDC);

        // 绩效费拆账：默认卡池 60%、协议 40%（毛收益口径 6% / 4%）
        AgicFeeRouter router = new AgicFeeRouter{salt: _salt(ns, "fee-router")}(address(card), treasury, admin);
        router.addVenue(address(wethVault), uint16(vm.envOr("CARD_SHARE_WETH_BPS", uint256(6_000))));
        router.addVenue(address(usdcVault), uint16(vm.envOr("CARD_SHARE_USDC_BPS", uint256(6_000))));
        wethVault.setTreasury(address(router));
        usdcVault.setTreasury(address(router));

        // 分配策略：vault 里只存它的地址，换配比逻辑 = 换这个地址
        // 默认用 RiskWeightedStrategy —— 配比 = 各池 riskBps 归一化（风险权重就是配比）
        // 想改成手工权重表就换 TargetWeightStrategy（见 ConfigureStrategy.s.sol）
        // ⚠️ 必须在 broadcast 内创建/调用，否则 msg.sender 是脚本合约，admin 权限不过
        {
            RiskWeightedStrategy strategy =
                new RiskWeightedStrategy{salt: _salt(ns, "risk-strategy")}(registry, admin);
            wethVault.setStrategy(address(strategy));
            usdcVault.setStrategy(address(strategy));
            vm.serializeAddress("agic", "strategy", address(strategy));
            console2.log("Allocation strategy:", address(strategy));
        }

        // 代付入口：把「ETH→WETH + 授权 + 存入/买卡」压成一笔交易（钱包只弹一次）
        {
            AgicZap zap = new AgicZap{salt: _salt(ns, "zap")}(IWETHLike(WETH));
            vm.serializeAddress("agic", "zap", address(zap));
            console2.log("AgicZap:", address(zap));
        }

        // 生产环境应把 admin 转给 timelock，这里只做演示，保持部署者
        vm.stopBroadcast();

        console2.log("PoolRegistry:", address(registry));
        console2.log("WETH vault:", address(wethVault));
        console2.log("USDC vault:", address(usdcVault));
        console2.log("WETH Aave adapter:", address(wethAave));
        console2.log("Dividend card:", address(card));
        console2.log("Fee router:", address(router));

        // 地址落盘：前端 `npm run deploy:sync`、demo 引导脚本都直接读这个文件，不再手抄 .env
        vm.serializeUint("agic", "chainId", block.chainid);
        vm.serializeUint("agic", "blockNumber", block.number);
        vm.serializeString("agic", "saltNamespace", saltNs);
        vm.serializeAddress("agic", "deployer", deployer);
        vm.serializeAddress("agic", "poolRegistry", address(registry));
        vm.serializeAddress("agic", "wethVault", address(wethVault));
        vm.serializeAddress("agic", "usdcVault", address(usdcVault));
        vm.serializeAddress("agic", "dividendCard", address(card));
        string memory json = vm.serializeAddress("agic", "feeRouter", address(router));

        vm.createDir("./deployments", true);
        vm.writeJson(json, string.concat("./deployments/", vm.toString(block.chainid), ".json"));
    }
}
