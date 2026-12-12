# 服务端本地性能复测

使用 Node 24，在 apps/server 目录执行。依赖版本由 npm ci 锁定。只在本机使用临时设备和独立存储，端口可替换。不要对线上服务压测。

## 单路中继 30 Mbps 验收

需要 Node 24、Go 1.26 或以上，在 apps/server 执行 npm ci。用默认租约启动当前 Worker：

```powershell
npx wrangler dev --local --ip 127.0.0.1 --port 8789 --persist-to .wrangler/relay30-local
```

在另一终端的 apps/server 运行：

```powershell
$env:SIGNAL_URL='http://127.0.0.1:8789'
node test/relay_throughput.mjs
```

脚本注册两个临时设备并调用 Go 中继 PacketConn。每种模式先预热一轮，再单向测六轮。每轮 8,192 个 1,200 字节随机数据报，每批 128 个；接收端逐包检查序号、长度、重复及内容，按收齐时间计速，不计帧头。仅新版互连的六轮中位数须 ≥30 Mbps。混连测试在 Go 测试传输层去掉一侧的子协议声明，模拟旧版逐包路径，未使用历史安装包。下方 npm run benchmark 仍使用 Node 逐包协议，不用于批量模式验收。

| 发送 → 接收 | 第 1 轮 | 第 2 轮 | 第 3 轮 | 第 4 轮 | 第 5 轮 | 第 6 轮 | 中位数 (Mbps) |
|---|---:|---:|---:|---:|---:|---:|---:|
| 新 → 新 | 65.166 | 69.748 | 71.725 | 67.511 | 66.678 | 71.652 | 68.630 |
| 新 → 旧协议 | 50.982 | 58.316 | 51.325 | 53.296 | 52.335 | 47.325 | 51.830 |
| 旧协议 → 新 | 16.721 | 15.629 | 16.052 | 13.159 | 13.481 | 14.312 | 14.970 |

以上为本机 Wrangler 4.171.0、Go 1.27.4 的一次实测，不含真实公网延迟、视频编解码或 QUIC 拥塞控制。服务端按连接协商 nyadesk.relay.batch.v1；新版发送端最多聚合 16 个数据报，首包启动 1 ms 定时器，每个数据报前加 2 字节大端长度。未协商时继续逐包传输。要双向受益，请先更新服务端，再更新两端客户端。

## 操作计数和回归

```powershell
npm ci
npm test
npm run operations
npx wrangler dev --local --ip 127.0.0.1 --port 8787 --persist-to .wrangler/verify-local --var PAIRING_TTL_MS:5000 --var RELAY_LEASE_MS:4000 --var RELAY_TOKEN_CHECK_MS:1000
```

在另一终端执行，结束后停止测试 Worker：

```powershell
$env:SIGNAL_URL='http://127.0.0.1:8787'
$env:RELAY_LEASE_MS='4000'
$env:RELAY_TOKEN_CHECK_MS='1000'
npm run verify
```

operations 将实际处理器打包到 Node，模拟 WebSocket、存储、跨对象调用和时间。1,024 条候选信令间隔 1 ms，计入末次延迟写入；8,192 个中继包在一次令牌检查窗口内处理。计数不含注册和建连，也不代表计费行数、CPU、驻留时间或线上费用。首次订阅、长间隔刷新立即写入；密集刷新先在内存更新五分钟有效期，再合并落盘。若对象在定时写入前异常退出，最近一批刷新可能丢失。

## 本机 WebSocket

另开终端使用默认租约，原版与改后版本分开启动。基线取自 6c667e4；可从仓库根目录导出到全新的临时目录（不要覆盖已有文件）：

```powershell
git archive --format=zip --output=apps/server/baseline.zip 6c667e4:apps/server src wrangler.jsonc
Expand-Archive apps/server/baseline.zip apps/server/.wrangler/baseline
```

回到 apps/server，以下两个服务各用一个终端：

```powershell
npx wrangler dev --local --ip 127.0.0.1 --port 8788 --config .wrangler/baseline/wrangler.jsonc --persist-to .wrangler/before-local
npx wrangler dev --local --ip 127.0.0.1 --port 8789 --persist-to .wrangler/after-local
```

在第三个全新终端分别运行完整基准，再交替测试中继；原版计数可从 .wrangler/baseline 目录运行 node ../../test/operations.mjs。

```powershell
$env:SIGNAL_URL='http://127.0.0.1:8788'
npm run benchmark
$env:SIGNAL_URL='http://127.0.0.1:8789'
npm run benchmark
$env:RELAY_BASELINE_URL='http://127.0.0.1:8788'
npm run benchmark
```

完整基准使用同一对设备，预热一轮后取五轮中位数。每轮串行 100 次 offer 到自动 answer（不含人工确认、注册、建连和 QUIC 握手），再发送 1,024 条候选信令（每批 32 条），以及 8,192 个 1,200 字节的中继包（每批 128 个）。按接收端序号校验，Mbps 为有效载荷十进制速率。交替模式仅测中继，两版本各预热一轮，再交换先后顺序测六轮。Wrangler、本地代理和测试客户端均计入网络路径，不等同于生产容量或 P2P 帧率。
