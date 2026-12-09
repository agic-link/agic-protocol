// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";

import {AgicZap, IWETHLike} from "../src/AgicZap.sol";

/// @notice 只补部署 AgicZap（不重部署 vault / 卡），用于已有线上环境接入「一笔成交」入口。
/// 用法：
///   $env:PRIVATE_KEY="0x..."
///   forge script script/DeployZap.s.sol --rpc-url https://agic.link/rpc --broadcast
/// 可选：WETH=0x...、AGIC_SALT_NS=agic-base-v3（默认就是 v3 命名空间，地址与全量部署一致）
contract DeployZap is Script {
    address internal constant WETH = 0x4200000000000000000000000000000000000006;

    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address weth = vm.envOr("WETH", WETH);
        string memory saltNs = vm.envOr("AGIC_SALT_NS", string("agic-base-v3"));
        bytes32 ns = keccak256(bytes(saltNs));

        vm.startBroadcast(pk);
        AgicZap zap = new AgicZap{salt: keccak256(abi.encodePacked(ns, "zap"))}(IWETHLike(weth));
        vm.stopBroadcast();

        console2.log("AgicZap:", address(zap));
        console2.log("saltNamespace:", saltNs);
    }
}
