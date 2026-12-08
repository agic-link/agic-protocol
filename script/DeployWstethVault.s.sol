// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {AgicVault} from "../src/AgicVault.sol";
import {IPoolRegistry} from "../src/interfaces/IPoolRegistry.sol";

/// @notice 部署 AGIC wstETH 金库：仅持有 wstETH，收益来自 wstETH 自身的质押升值
/// @dev 不接上游池，所以没有调仓与绩效费；APY 由前端按 Lido 主网质押率展示。
/// 用法：
///   $env:PRIVATE_KEY=...
///   $env:REGISTRY=0x...
///   forge script script/DeployWstethVault.s.sol --rpc-url $env:BASE_RPC_URL --broadcast
contract DeployWstethVault is Script {
    /// Lido wstETH（Base 桥接版，无 stEthPerToken，汇率需离线获取）
    address internal constant WSTETH = 0xc1CBa3fCea344f92D9239c08C0568f6F2F0ee452;

    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address admin = vm.envOr("AGIC_ADMIN", vm.addr(pk));
        address treasury = vm.envOr("AGIC_TREASURY", admin);
        uint16 perfFeeBps = uint16(vm.envOr("AGIC_PERF_FEE_BPS", uint256(1_000)));
        IPoolRegistry registry = IPoolRegistry(vm.envAddress("REGISTRY"));

        vm.startBroadcast(pk);

        AgicVault vault = new AgicVault(IERC20(WSTETH), "AGIC wstETH", "agwstETH", registry, admin, treasury, perfFeeBps);

        vm.stopBroadcast();

        console2.log("wstETH vault:", address(vault));
    }
}
