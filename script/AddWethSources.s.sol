// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";

import {AgicVault} from "../src/AgicVault.sol";
import {PoolRegistry} from "../src/PoolRegistry.sol";
import {CompoundV3Adapter} from "../src/adapters/CompoundV3Adapter.sol";
import {ERC4626Adapter} from "../src/adapters/ERC4626Adapter.sol";

/// @notice 给已部署的 WETH 金库补充上游池子（金库本身与份额都不动）
/// 用法：
///   $env:PRIVATE_KEY=...
///   $env:VAULT_WETH=0x...
///   forge script script/AddWethSources.s.sol --rpc-url $env:BASE_RPC_URL --broadcast
contract AddWethSources is Script {
    address internal constant WETH = 0x4200000000000000000000000000000000000006;

    /// Compound V3（Comet）WETH：Base 上最深的单资产 WETH 借贷市场，利用率 ~83%
    address internal constant COMET_WETH = 0x46e6b214b524310239732D51387075E0e70970bf;
    /// Morpho · Moonwell Flagship ETH：TVL ~1.5k WETH，年化 ~1.7%
    address internal constant MORPHO_MOONWELL_ETH = 0xa0E430870c4604CcfC7B38Ca7845B1FF653D0ff1;
    /// Morpho · Gauntlet WETH Core：TVL ~270 WETH，年化 ~1.7%
    address internal constant MORPHO_GAUNTLET_WETH = 0x6b13c060F13Af1fdB319F52315BbbF3fb1D88844;
    /// Yearn OG WETH（Morpho 底层）：TVL ~57 WETH，含激励年化 ~7.6%，规模小给低权重
    address internal constant YEARN_OG_WETH = 0x1D795E29044A62Da42D927c4b179269139A28A6B;

    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        AgicVault vault = AgicVault(vm.envAddress("VAULT_WETH"));
        PoolRegistry registry = PoolRegistry(address(vault.registry()));

        vm.startBroadcast(pk);

        {
            CompoundV3Adapter comet = new CompoundV3Adapter(address(vault), COMET_WETH, WETH);
            registry.listPool(address(vault), address(comet), type(uint96).max);
            vault.addSource(address(comet));
            console2.log("WETH Compound V3 adapter:", address(comet));
        }
        {
            ERC4626Adapter moonwell = new ERC4626Adapter(address(vault), MORPHO_MOONWELL_ETH);
            registry.listPool(address(vault), address(moonwell), type(uint96).max);
            // 纯 WETH 单资产、抵押物同质，只做轻微折价
            registry.setRiskBps(address(vault), address(moonwell), 9_500);
            vault.addSource(address(moonwell));
            moonwell.record(); // 打一个份额价基准，12 小时后的第二次采样才有年化
            console2.log("WETH Morpho Moonwell adapter:", address(moonwell));
        }
        {
            ERC4626Adapter gauntlet = new ERC4626Adapter(address(vault), MORPHO_GAUNTLET_WETH);
            registry.listPool(address(vault), address(gauntlet), type(uint96).max);
            registry.setRiskBps(address(vault), address(gauntlet), 9_500);
            vault.addSource(address(gauntlet));
            gauntlet.record();
            console2.log("WETH Morpho Gauntlet adapter:", address(gauntlet));
        }
        {
            ERC4626Adapter yearn = new ERC4626Adapter(address(vault), YEARN_OG_WETH);
            registry.listPool(address(vault), address(yearn), type(uint96).max);
            // 高年化来自激励，TVL 仅 ~57 WETH，风险权重压到 70%
            registry.setRiskBps(address(vault), address(yearn), 7_000);
            vault.addSource(address(yearn));
            yearn.record();
            console2.log("WETH Yearn OG adapter:", address(yearn));
        }

        vm.stopBroadcast();
    }
}
