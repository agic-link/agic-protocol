// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";

import {AgicVault} from "../src/AgicVault.sol";
import {AgicDividendCard} from "../src/AgicDividendCard.sol";
import {AgicFeeRouter} from "../src/AgicFeeRouter.sol";

/// @notice 只替换「分红卡 + 分账路由」，vault 与适配器里的资金全部保留。
/// 用法：
///   $env:PRIVATE_KEY=...
///   $env:VAULT_WETH=0x...  $env:VAULT_USDC=0x...
///   forge script script/RedeployCard.s.sol --rpc-url $env:BASE_RPC_URL --broadcast
contract RedeployCard is Script {
    address internal constant WETH = 0x4200000000000000000000000000000000000006;
    address internal constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;

    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address treasury = vm.envOr("AGIC_TREASURY", vm.addr(pk));
        address wethVault = vm.envAddress("VAULT_WETH");
        address usdcVault = vm.envAddress("VAULT_USDC");

        vm.startBroadcast(pk);

        // metadata 全部链上生成，不再依赖外部 json
        AgicDividendCard card = new AgicDividendCard(WETH, treasury, "Agic Interest Card", "AIC");
        card.addTier(1 ether, 1, 12);
        card.addTier(3 ether, 3, 6);
        card.addTier(5 ether, 5, 2);
        card.addRewardToken(WETH);
        card.addRewardToken(USDC);

        AgicFeeRouter router = new AgicFeeRouter(address(card), treasury);
        router.addVenue(wethVault, uint16(vm.envOr("CARD_SHARE_WETH_BPS", uint256(6_000))));
        router.addVenue(usdcVault, uint16(vm.envOr("CARD_SHARE_USDC_BPS", uint256(6_000))));

        AgicVault(wethVault).setTreasury(address(router));
        AgicVault(usdcVault).setTreasury(address(router));

        vm.stopBroadcast();

        console2.log("Dividend card:", address(card));
        console2.log("Fee router:", address(router));
    }
}
