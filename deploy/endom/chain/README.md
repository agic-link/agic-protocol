# AGIC 演示链（Base fork）— docker 部署

从东京那台 2C/2G 迁到 endom（192.168.50.59 / `wzm-ubuntu`），用容器上限兜底。

## 为什么迁移

2026-12-10 的事故：`anvil --state state.json --state-interval 60` 会把**整个 fork 账户/存储缓存**
每分钟全量序列化重写，文件涨到 **3.0 GB**；2C/2G 的机器根本扛不住（load 22~80，blocked 进程 30~53）。
写盘途中进程被杀，state.json 被截断，于是 anvil 启动即 `exit 2`；再叠加
`Restart=always` + 健康探测的 `systemctl restart`，形成**重启风暴**（那个 boot 里 anvil 被启动了 145 次）。

## 现在的做法（针对每个放大器）

| 放大器 | 对策 |
|---|---|
| `--state` 全量落盘 | **不加 `--state`**：状态只在进程内，容器重启重新 fork（演示环境可接受） |
| 无限内存/CPU | `mem_limit: 3g` + `cpus: 2.0`：超限只 OOM 掉容器，不拖垮宿主 |
| 健康探测自己重启 | healthcheck 只标记 `unhealthy`；`restart: unless-stopped` 只在进程退出时拉起 |
| 每请求写日志 | `-q`（静默 RPC 日志）+ json-file `max-size=20m,max-file=3` |
| 每 60s 挖块 + sync 给 fork 缓存加条目 | 结算已收进合约（`AgicVault.sync()` 在任何存取款时自动跑），keeper 不再是必需品 |

## 启动

```bash
cd /opt/agic-chain
docker compose up -d
```

容器内 8545，宿主映射到 **8555**（避开 njordfi 占用的 8545/8546）。

```bash
# 验证
docker run --rm --network host --entrypoint cast ghcr.io/foundry-rs/foundry:latest \
  block-number --rpc-url=http://127.0.0.1:8555
```

## 注意

- **不带 `--state`**：`docker restart` / 重新 `up` 之后链会回到 fork 点，所有部署的合约都会消失，
  需要重跑 `agic-protocol/script/Deploy.s.sol` 并重新注入余额。要持久化请显式加回
  `--state=/data/state.json`（并挂卷），但那会把上面的事故风险带回来。
- 这台机器的 CPU 散热有故障（约 5W 就 85~97°C），`cpus: 2.0` 也是给散热的保护。
