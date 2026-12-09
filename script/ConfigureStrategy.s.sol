// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";

import {AgicVault} from "../src/AgicVault.sol";
import {TargetWeightStrategy} from "../src/strategy/TargetWeightStrategy.sol";

/// @notice 给两个金库写死目标占比表（方案 3：固定配比，进来就铺满）。
/// @dev 权重按 vault.sources() 的顺序传，顺序错会让钱投到别的池子，
///      所以这里先读 sources() 打印出来，确认顺序再改 bps。
/// 用法：
///   $env:PRIVATE_KEY=...
///   $env:STRATEGY=0x...  $env:VAULT_WETH=0x...  $env:VAULT_USDC=0x...
///   forge script script/ConfigureStrategy.s.sol --rpc-url $env:BASE_RPC_URL --broadcast
contract ConfigureStrategy is Script {
    /// @dev 单池上限是 vault.maxSourceShareBps（34%），所以任何一项都不要超过 3400。
    ///      WETH 顺序：Aave, Compound V3, Morpho Moonwell, Morpho Gauntlet, Yearn OG
    uint16 internal constant WETH_AAVE = 600;
    uint16 internal constant WETH_COMET = 400;
    uint16 internal constant WETH_MOONWELL = 2_200;
    uint16 internal constant WETH_GAUNTLET = 3_400;
    uint16 internal constant WETH_YEARN = 3_400;

    /// @dev USDC 顺序：Aave, Compound V3, Morpho Prime, Steakhouse HY, Yearn OG
    uint16 internal constant USDC_AAVE = 1_500;
    uint16 internal constant USDC_COMET = 500;
    uint16 internal constant USDC_PRIME = 3_400;
    uint16 internal constant USDC_STEAKHOUSE = 2_200;
    uint16 internal constant USDC_YEARN = 2_400;

    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address strategyAddr = vm.envAddress("STRATEGY");
        address wethVault = vm.envAddress("VAULT_WETH");
        address usdcVault = vm.envAddress("VAULT_USDC");

        vm.startBroadcast(pk);

        // WETH：5 个源（Deploy + AddWethSources 之后）
        address[] memory wsrcs = AgicVault(wethVault).sources();
        console2.log("WETH sources:", wsrcs.length);
        if (wsrcs.length == 5) {
            uint16[] memory wbps = new uint16[](5);
            wbps[0] = WETH_AAVE;
            wbps[1] = WETH_COMET;
            wbps[2] = WETH_MOONWELL;
            wbps[3] = WETH_GAUNTLET;
            wbps[4] = WETH_YEARN;
            for (uint256 i; i < 5; ++i) console2.log("  ", wsrcs[i]);
            TargetWeightStrategy(strategyAddr).setTargets(wethVault, wsrcs, wbps);
        } else {
            console2.log("WETH sources != 5, skipped (run AddWethSources first)");
        }

        // USDC：5 个源（Deploy 里直接加好）
        address[] memory usrcs = AgicVault(usdcVault).sources();
        console2.log("USDC sources:", usrcs.length);
        if (usrcs.length == 5) {
            uint16[] memory ubps = new uint16[](5);
            ubps[0] = USDC_AAVE;
            ubps[1] = USDC_COMET;
            ubps[2] = USDC_PRIME;
            ubps[3] = USDC_STEAKHOUSE;
            ubps[4] = USDC_YEARN;
            for (uint256 i; i < 5; ++i) console2.log("  ", usrcs[i]);
            TargetWeightStrategy(strategyAddr).setTargets(usdcVault, usrcs, ubps);
        } else {
            console2.log("USDC sources != 5, skipped");
        }

        vm.stopBroadcast();
    }
}
