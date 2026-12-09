// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";

import {AgicVault} from "../src/AgicVault.sol";
import {IPoolRegistry} from "../src/interfaces/IPoolRegistry.sol";
import {RiskWeightedStrategy} from "../src/strategy/RiskWeightedStrategy.sol";

/// @notice 把线上 vault 的分配策略换成「风险权重归一化」，并立刻把现有仓位收敛到新比例。
/// @dev 不需要重新部署 vault / adapter —— 策略地址本来就是可换的。
/// 用法：
///   $env:PRIVATE_KEY="0x..."
///   $env:REGISTRY="0x..."; $env:VAULT_WETH="0x..."; $env:VAULT_USDC="0x..."
///   forge script script/SetRiskStrategy.s.sol --rpc-url tokyo --broadcast
/// 可选：AGIC_REUSE_STRATEGY=0x... 复用已部署的策略；AGIC_SKIP_REBALANCE=1 只换策略不调仓。
/// ⚠️ 环境变量名前缀不要省：`STRATEGY` 这种通用名字很容易被本机已有变量污染（踩过）。
contract SetRiskStrategy is Script {
    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address admin = vm.addr(pk);
        address registryAddr = vm.envAddress("REGISTRY");
        address wethVaultAddr = vm.envAddress("VAULT_WETH");
        address usdcVaultAddr = vm.envAddress("VAULT_USDC");
        address reuse = vm.envOr("AGIC_REUSE_STRATEGY", address(0));
        bool skipRebalance = vm.envOr("AGIC_SKIP_REBALANCE", uint256(0)) != 0;

        vm.startBroadcast(pk);

        RiskWeightedStrategy strategy = reuse == address(0)
            ? new RiskWeightedStrategy(IPoolRegistry(registryAddr), admin)
            : RiskWeightedStrategy(reuse);

        _wire(strategy, AgicVault(wethVaultAddr), admin, skipRebalance);
        _wire(strategy, AgicVault(usdcVaultAddr), admin, skipRebalance);

        vm.stopBroadcast();

        console2.log("RiskWeightedStrategy:", address(strategy));
    }

    function _wire(RiskWeightedStrategy strategy, AgicVault vault, address admin, bool skipRebalance) private {
        vault.setStrategy(address(strategy));

        if (!vault.hasRole(vault.OPERATOR_ROLE(), admin)) {
            vault.grantRole(vault.OPERATOR_ROLE(), admin);
        }

        address[] memory srcs = vault.sources();
        uint16[] memory targets = strategy.targets(address(vault), srcs);

        console2.log("vault:", address(vault));
        for (uint256 i; i < srcs.length; ++i) {
            console2.log("  ", srcs[i], targets[i]);
        }

        if (skipRebalance || vault.totalAssets() == 0) return;

        // 冷却期/暂停等护栏拦住时不阻塞换策略，仓位等下一次 allocate/poke 自然收敛
        try vault.rebalanceTo(srcs, targets) {}
        catch (bytes memory err) {
            console2.log("rebalance skipped:", string(err));
        }
    }
}
