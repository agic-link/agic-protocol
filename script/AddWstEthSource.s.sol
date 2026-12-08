// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";

import {AgicVault} from "../src/AgicVault.sol";
import {PoolRegistry} from "../src/PoolRegistry.sol";
import {WstEthAdapter} from "../src/adapters/WstEthAdapter.sol";

/// @notice 给 WETH 金库接一个 wstETH 策略源：WETH 换成 wstETH 持有，吃 Lido 质押升值
/// 用法：
///   $env:PRIVATE_KEY=...
///   $env:VAULT_WETH=0x...
///   forge script script/AddWstEthSource.s.sol --rpc-url $env:BASE_RPC_URL --broadcast
contract AddWstEthSource is Script {
    address internal constant WETH = 0x4200000000000000000000000000000000000006;
    address internal constant WSTETH = 0xc1CBa3fCea344f92D9239c08C0568f6F2F0ee452;
    /// Uniswap V3 WETH/wstETH 0.01%：Base 上深度最好的 wstETH 交易对
    address internal constant POOL = 0x20E068D76f9E90b90604500B84c7e19dCB923e7e;
    /// Uniswap SwapRouter02（Base）
    address internal constant ROUTER = 0x2626664c2603336E57B271c5C0b26F421741e481;

    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        AgicVault vault = AgicVault(vm.envAddress("VAULT_WETH"));
        PoolRegistry registry = PoolRegistry(address(vault.registry()));
        // 池子 WETH 侧深度有限，先给一个保守上限，后续按需调整
        uint96 cap = uint96(vm.envOr("WSTETH_CAP", uint256(3 ether)));

        vm.startBroadcast(pk);

        WstEthAdapter adapter = new WstEthAdapter(address(vault), WETH, WSTETH, POOL, ROUTER);
        registry.listPool(address(vault), address(adapter), cap);
        // 多一层 DEX 兑换与滑点风险，略作折价
        registry.setRiskBps(address(vault), address(adapter), 9_000);
        vault.addSource(address(adapter));
        adapter.record();

        vm.stopBroadcast();

        console2.log("wstETH adapter:", address(adapter));
        console2.log("cap:", uint256(cap));
    }
}
