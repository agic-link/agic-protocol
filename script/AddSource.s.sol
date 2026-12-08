// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";

interface IVaultAdmin {
    function registry() external view returns (address);

    function addSource(address source) external;

    function isSource(address source) external view returns (bool);
}

interface IRegistryAdmin {
    function listPool(address vault, address source, uint96 cap) external;

    function isListed(address vault, address source) external view returns (bool);
}

/// @notice 给已部署的 vault 增加一个收益源（先 listPool，再 addSource）
/// 用法：
///   PRIVATE_KEY=... VAULT=0x... SOURCE=0x... CAP=1000000000 \
///   forge script script/AddSource.s.sol --rpc-url base --broadcast
/// 注意：SOURCE 必须是已部署的适配器（asset() 与 vault 一致），CAP 单位为底层资产最小单位。
contract AddSource is Script {
    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address vault = vm.envAddress("VAULT");
        address source = vm.envAddress("SOURCE");
        uint96 cap = uint96(vm.envOr("CAP", uint256(type(uint96).max)));

        IVaultAdmin vaultAdmin = IVaultAdmin(vault);
        IRegistryAdmin registry = IRegistryAdmin(vaultAdmin.registry());

        vm.startBroadcast(pk);
        if (!registry.isListed(vault, source)) {
            registry.listPool(vault, source, cap);
        }
        if (!vaultAdmin.isSource(source)) {
            vaultAdmin.addSource(source);
        }
        vm.stopBroadcast();

        console2.log("vault:", vault);
        console2.log("source:", source);
        console2.log("cap:", uint256(cap));
        console2.log("registered");
    }
}
