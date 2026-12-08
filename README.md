# agic-protocol

AGIC 在 Base 上的 ERC-4626 收益聚合协议 —— 合约部分。

资金进入单资产金库后，由 keeper 在多个借贷市场（Aave V3、Compound V3、Morpho/MetaMorpho 等）之间自动调仓；
金库产生的绩效费按比例拆给「利息卡」（ERC-721，AIC）持有者与协议金库。

## 目录

```
.
├── src
│   ├── AgicVault.sol            # ERC-4626 金库，多收益源调仓 + 绩效费
│   ├── PoolRegistry.sol         # 池子白名单、cap、风险权重、仅退出标记
│   ├── AgicFeeRouter.sol        # 绩效费拆账（卡池 / 协议）
│   ├── AgicDividendCard.sol     # 利息卡 ERC-721，链上 SVG 元数据
│   ├── adapters/                # 各协议的适配器
│   │   ├── AaveV3Adapter.sol
│   │   ├── CompoundV3Adapter.sol
│   │   ├── CompoundV2Adapter.sol
│   │   └── ERC4626Adapter.sol   # 通用：MetaMorpho / Yearn 等
│   └── interfaces/
├── script
│   ├── Deploy.s.sol             # 全量部署
│   ├── RedeployCard.s.sol       # 只替换卡 + 分账路由
│   └── AddWethSources.s.sol     # 给已部署的 WETH 金库补充上游池
└── test                         # 单元测试 + fork 测试
```

## 环境

- Foundry（`forge` / `cast` / `anvil`）
- Solidity 0.8.28，EVM `cancun`
- 依赖以 submodule 固定：`lib/forge-std`、`lib/openzeppelin-contracts`（v5.4）

```shell
git submodule update --init --recursive
forge build
forge test --no-match-contract Fork
```

## 部署

```shell
$env:PRIVATE_KEY = "0x..."
$env:BASE_RPC_URL = "https://mainnet.base.org"
forge script script/Deploy.s.sol --rpc-url $env:BASE_RPC_URL --broadcast
```

只替换卡与分账路由（金库和资金保留）：

```shell
$env:VAULT_WETH = "0x..."
$env:VAULT_USDC = "0x..."
forge script script/RedeployCard.s.sol --rpc-url $env:BASE_RPC_URL --broadcast
```

给已有的 WETH 金库补充上游池：

```shell
$env:VAULT_WETH = "0x..."
forge script script/AddWethSources.s.sol --rpc-url $env:BASE_RPC_URL --broadcast
```

## 关键设计

- **没有分红周期**：绩效费一进卡池就按卡权重记入待领，随时可领。
- **链上元数据**：`tokenURI` 返回 `data:application/json;base64,...`，内嵌 `data:image/svg+xml;base64,...`；
  `tierImage(tierId)` 让前端在未铸造时也能拿到同一张卡面。
- **领取免许可**：`claim` / `claimAll` / `claimAllTokens` 任何人都能调，奖励永远付给 `ownerOf`。
- **上游容量**：进池前先探测上游自身的存款上限（`supplyCap - totalSupply` / `maxDeposit`），而不是协议侧乱设 cap。
