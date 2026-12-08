# 收益源清单（Base 主网，2026-12-08 实测）

数据来源：直接读链。APY 用「24 小时前的份额价 → 现在」年化，`打包 packages/keeper/scripts/probe-sources.mts` 可复跑。
所有接入项都在 Base fork 上跑过「存入 → 赎回」全流程（见 `test/fork/`）。

## 已接入

| 渠道 | 地址 | 类型 | TVL | APY(1d / 7d) | riskBps | 抵押物 |
| --- | --- | --- | --- | --- | --- | --- |
| Aave V3 WETH | aToken | aToken | 大 | 1.65% / 1.62% | 10000 | 全市场混合 |
| Aave V3 USDC | aToken | aToken | 32M | 3.23% / 3.17% | 10000 | 全市场混合 |
| Compound V3 Comet USDC | `0xb125E6…5Eb2F` | Comet | 2.7M | 2.46% | 10000 | 全市场混合 |
| Morpho Gauntlet USDC Prime | `0xeE8F4eC5…7e44b61` | ERC-4626 | 391M | 4.08% / 4.21% | **8000** | cbBTC 91.3% / WETH 7.3% / cbETH 1.3% |
| Morpho Steakhouse High Yield USDC v1.1 | `0xBEEFA7B8…df3878F` | ERC-4626 | 0.8M | 4.58% / 5.43% | **5000** | **cbXRP 70.7%**、cbLTC 11%、JitoSOL 5.2%、cbADA 4.1% |
| Yearn OG USDC | `0xef417a25…CdE5D03` | ERC-4626 | 2.0M | 4.24% / 4.79% | **5500** | **cbXRP 61.9%**、cbBTC 31.6%、cbDOGE 3.2% |

> ⚠️ 抵押物数据来自 `packages/keeper/scripts/risk-report.mts`（2026-12-08 实测）。
> 「白名单抵押」= USDC/USDT/DAI/WETH/wstETH/cbETH/weETH/cbBTC/WBTC。
>
> **重要修正**：Steakhouse High Yield 与 Yearn OG USDC 的 4.5%~5% 收益率，主要来自 cbXRP / cbLTC / cbADA / cbDOGE 这类
> Coinbase 封装的非主流资产抵押市场（白名单占比只有 3% 和 35%），不是之前假设的「蓝筹抵押」。
> 因此链上风险权重已从默认 10000 下调到 5000 / 5500——排序后它们会明显让位给 Aave 与 Morpho Prime。
> 结论：**在 Base 上「安全抵押物」的 USDC 真实天花板约 3.6%~4.0%，4.5% 以上基本都在长尾抵押里。**

## 评估后未接入

| 候选 | APY | 拒绝原因 |
| --- | --- | --- |
| yoUSD / yoUSDEdge / yoETH（yo.xyz） | 4.55% / 6.70% / 11.96%(1d，7d 仅 4.07%) | 存入正常，但赎回走异步 `requestRedeem`（自定义错误 `UseRequestRedeem`），会破坏 vault 的同步赎回承诺 |
| Morpho Gauntlet USDC Frontier | 4.60% | `deposit` 回滚 `AllCapsReached`，额度已满 |
| Morpho Yearn OG WETH | 3.15% | `maxDeposit` ≈ 0.001 WETH，没有容量 |
| Moonwell Flagship USDC / ETH | 3.62% / 1.68% | 低于现有仓位 |
| Safe x Steakhouse USDC / Grove x Steakhouse | 3.55% / 3.94% | 低于 Morpho Prime |
| Fluid USDC | 4.65%（DefiLlama） | 官方接口已下线，无法稳定解析 fToken 地址，暂缓 |
| Moonwell（Compound V2 系） | — | `getCash≈0`，取不出钱；适配器保留但默认不部署 |

## 结论

- 单资产借贷在 Base 的天花板约 **4.5%**，把资金从 Comet/Aave 挪到 Steakhouse HY + Morpho Prime + Yearn 之后，
  5,000 USDC 的组合年化从 **2.73% → 4.10%**。
- WETH 侧所有「同资产、可即时赎回」的池子都在 **1.6%~1.7%**。
  要再上一个台阶只能引入 `wstETH` 质押（约 2.6%~3%），但那需要 WETH↔wstETH 的兑换适配器与价格源，另行评估。
- 新池上线前用 `probe-sources.mts` 复核 APY，再跑 `forge test --match-contract *Fork*` 验证存取。
