// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";

import {AgicVault} from "../src/AgicVault.sol";
import {PoolRegistry} from "../src/PoolRegistry.sol";
import {ERC4626Adapter} from "../src/adapters/ERC4626Adapter.sol";

/// @notice 给已部署的 USDC 金库补充 Morpho 系金库
/// 用法：
///   $env:PRIVATE_KEY=...
///   $env:VAULT_USDC=0x...
///   forge script script/AddUsdcSources.s.sol --rpc-url $env:BASE_RPC_URL --broadcast
contract AddUsdcSources is Script {
    /// Morpho · Gauntlet USDC Prime：TVL ~3.9 亿 USDC，原化 ~4.3%，Base 上最深的 USDC 金库
    address internal constant MORPHO_GAUNTLET_PRIME_USDC = 0xeE8F4eC5672F09119b96Ab6fB59C27E1b7e44b61;
    /// Morpho · Steakhouse Prime USDC：TVL ~768 万，年化 ~4.1%
    address internal constant MORPHO_STEAKHOUSE_PRIME_USDC = 0xBEEFE94c8aD530842bfE7d8B397938fFc1cb83b2;
    /// Morpho · Moonwell Flagship USDC：TVL ~225 万，年化 ~3.9%
    address internal constant MORPHO_MOONWELL_USDC = 0xc1256Ae5FF1cf2719D4937adb3bbCCab2E00A2Ca;

    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        AgicVault vault = AgicVault(vm.envAddress("VAULT_USDC"));
        PoolRegistry registry = PoolRegistry(address(vault.registry()));

        vm.startBroadcast(pk);

        {
            ERC4626Adapter prime = new ERC4626Adapter(address(vault), MORPHO_GAUNTLET_PRIME_USDC);
            registry.listPool(address(vault), address(prime), type(uint96).max);
            // 规模最大、抵押物分散，几乎不打折
            registry.setRiskBps(address(vault), address(prime), 9_500);
            vault.addSource(address(prime));
            prime.record();
            console2.log("USDC Gauntlet Prime adapter:", address(prime));
        }
        {
            ERC4626Adapter steakhouse = new ERC4626Adapter(address(vault), MORPHO_STEAKHOUSE_PRIME_USDC);
            registry.listPool(address(vault), address(steakhouse), type(uint96).max);
            registry.setRiskBps(address(vault), address(steakhouse), 9_000);
            vault.addSource(address(steakhouse));
            steakhouse.record();
            console2.log("USDC Steakhouse Prime adapter:", address(steakhouse));
        }
        {
            ERC4626Adapter moonwell = new ERC4626Adapter(address(vault), MORPHO_MOONWELL_USDC);
            registry.listPool(address(vault), address(moonwell), type(uint96).max);
            registry.setRiskBps(address(vault), address(moonwell), 8_500);
            vault.addSource(address(moonwell));
            moonwell.record();
            console2.log("USDC Moonwell Flagship adapter:", address(moonwell));
        }

        vm.stopBroadcast();
    }
}
