// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";

import {AgicVault} from "../src/AgicVault.sol";
import {AgicFeeRouter} from "../src/AgicFeeRouter.sol";

/// @notice 只替换绩效费拆账路由，并把两个金库的 treasury 指向新路由。
/// @dev 金库本身不动；调用前请先对旧路由调用 distribute() 清空未分发份额。
/// 用法：
///   $env:PRIVATE_KEY=...
///   $env:CARD=0x...  $env:VAULT_WETH=0x...  $env:VAULT_USDC=0x...
///   forge script script/UpgradeRouter.s.sol --rpc-url $env:BASE_RPC_URL --broadcast
contract UpgradeRouter is Script {
    /// @dev 同 Deploy.s.sol 的 CREATE2 命名空间；重复跑会因地址已存在而 revert，提示你 bump ns。
    function _salt(bytes32 namespace_, string memory key) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(namespace_, key));
    }

    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address treasury = vm.envOr("AGIC_TREASURY", vm.addr(pk));
        address card = vm.envAddress("CARD");
        address wethVault = vm.envAddress("VAULT_WETH");
        address usdcVault = vm.envAddress("VAULT_USDC");
        uint16 wethShareBps = uint16(vm.envOr("CARD_SHARE_WETH_BPS", uint256(6_000)));
        uint16 usdcShareBps = uint16(vm.envOr("CARD_SHARE_USDC_BPS", uint256(6_000)));
        bytes32 ns = keccak256(bytes(vm.envOr("AGIC_SALT_NS", string("agic-base-v1"))));

        vm.startBroadcast(pk);

        AgicFeeRouter router =
            new AgicFeeRouter{salt: _salt(ns, "fee-router")}(card, treasury, vm.envOr("AGIC_ADMIN", vm.addr(pk)));
        router.addVenue(wethVault, wethShareBps);
        router.addVenue(usdcVault, usdcShareBps);

        AgicVault(wethVault).setTreasury(address(router));
        AgicVault(usdcVault).setTreasury(address(router));

        vm.stopBroadcast();

        console2.log("AgicFeeRouter:", address(router));
    }
}
