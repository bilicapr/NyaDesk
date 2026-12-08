# 验证记录

## M0 工具链与骨架（2026-12-06）

| 检查 | 命令 | 结果 |
|---|---|---|
| Rust | `cargo build --workspace` | 通过 |
| Go | `go build ./...`（net/） | 通过 |
| CMake 配置 | VS2022 生成器 + Qt 6.8.3 | 通过 |
| Qt + Rust FFI | `make && make deploy` → 启动 `nyadesk.exe` | 窗口正常显示（标题 NyaDesk，响应正常） |
| Rust core 自测 | `cargo run -p nyadesk-core --example selftest` | 2560×1600 捕获，99.99% 非黑；编码/解码回读通过 |

## M1 Cloudflare Worker 信令（2026-12-06）

信令服务已拆分为独立仓库 NyaDesk_SERVER（默认与本仓库同级）：

```bash
cd ../NyaDesk_SERVER
npm test                       # tsc --noEmit
npx wrangler dev --port 8787 --local --persist-to .wrangler/m1-verify --var PAIRING_TTL_MS:5000
npm run verify
```

`test/verify.mjs` 实测输出（全部 PASS）：

- health、Ed25519 注册（Base32 device_id、错误签名、挑战重放）
- 配对码查询（设备指纹、原子消费 200/404、过期 410/404）
- Bearer 鉴权（pairings/revoke/WS 升级）
- 双向信令（offer/answer/candidate/reject、heartbeat）
- 非法目标、缺少 hello、协议不匹配、非法 JSON、64 KiB 上限
- peer_online 在线/离线、DEVICE_OFFLINE
- token 撤销后关闭已有 WS、新连接 401
- 限流（设备 10/分钟、IP 30/分钟）

限制：未在真实 Cloudflare 线上环境验证 DO 休眠/唤醒与额度消耗；使用本地 SQLite-backed DO。

## M2 Go 网络栈（2026-12-06）

```bash
cd net
go build ./...
go test ./...
go vet ./...
go run ./cmd/net-cli selftest
go run ./cmd/net-cli stun
```

实测结果：

- `go test ./...`：device / ipc / punch / quicx / session / stun 全部 ok。
- `net-cli selftest`：**PASS（约 1.45s）**。两个隔离实例完成：IPC 启动 → mock 信令 →
  配对 → 交换 candidates → 双方 UDP 探针（收到 2 个候选）→ QUIC（IPv6 回环 `[::1]`）→
  auth → 控制流 ping/pong（RTT ≈ 0.5ms）→ 视频/输入转发 → 关闭后释放按键。
- `net-cli stun`：**PASS**，Cloudflare STUN 返回 IPv4 映射地址（约 300ms）。
- Linux amd64 交叉构建通过（仅编译验证）。

限制：中继与 NAT 类型诊断未实现；Linux IPC 未实机运行；未与真实 Worker / 公网对端联调。

## M3 Rust 核心 + 被控端（Windows，2026-12-06）

```bash
cargo test --workspace
cargo run -p nyadesk-core --example selftest
cargo run -p nyadesk-host -- --self-test
```

实测结果：

- `cargo test --workspace`：core + host 全部通过（host 13 passed, 1 ignored）。
- core selftest：DXGI 捕获 2560×1600，99.99% 非黑；openh264 编码/解码回读一致。
- host `--self-test`：连续编码帧、关键帧统计正常。
- DXGI 静止画面按需出帧（无变化时每 2 秒一个 IDR），会话建立后按 `--fps` 上限编码。

限制：Linux 采集（X11/Wayland）与输入注入尚未实机验证（本机无 Linux 环境）。

## M4 Qt 控制端（2026-12-06）

```bash
make ui CONFIG=Debug
make deploy      # windeployqt，首次运行 UI 前执行一次
```

- UI 通过 QLocalSocket 连接控制/媒体 IPC，JSON-RPC + 二进制帧。
- `NYADESK_AUTOCONNECT=<device_id>` 可在启动后自动发起 `session.connect`（测试/命令行入口）。
- `NYADESK_SCREENSHOT=<win path>` 在远程窗口打开 6 秒后保存该窗口截图（仅含 NyaDesk 自身，不抓桌面）。
- 修复：`NetClient::sendFrame` 之前把帧缓冲区多分配 1 字节，导致后续帧长度错位、守护进程读超时。

## M5 本机端到端（Windows 双实例，2026-12-06）

```bash
make e2e       # Worker + net A + host + net B + net-cli connect
make e2e-ui    # 同上，改为启动 Qt UI 并自动连接
```

`make e2e` 实测输出（多次）：

```
session <id> connected
PASS e2e session=<id> frames=24..36 bytes=1.2..1.9MB first=2560x1600 (~31s)
```

- Worker（wrangler dev）→ 设备注册/信令 → IPv6 UDP 打洞 → QUIC → auth → 视频帧：全链路通过。
- 30 秒会话收到 24–36 帧，与"静止画面按需发帧"一致；首帧尺寸 2560×1600。
- `make e2e-ui`：Qt UI 自动连接，host 启动编码器，远程窗口打开（`NyaDesk — 远程设备 <id>`）。
- `make e2e-ui` 截图核验（`NYADESK_SCREENSHOT` 只抓远程窗口）：画面为完整桌面（浏览器、任务栏、
  桌面图标均清晰），窗口工具栏显示"全屏 / 断开"，状态栏"已连接 · 可控制"，画面按比例填充无黑边。
- host IPC 重连：杀掉并重启 `nyadesk-net` 后，host 自动 `reconnecting` → `reconnected`。

已知问题：

- host 启动瞬间偶发（约 1/10）命名管道立即 EOF；已由 IPC 自动重连兜底，根因待查
  （go-winio 服务端与 tokio 异步客户端的边界时序）。
- 端到端脚本会清理 8787 端口上的自身进程，运行前会先检查端口空闲。

限制：Linux 与公网 P2P 未验证；UI 目前只覆盖 Windows。

## 新 UI 与打包复验（2026-12-06）

- **新界面**：左导航（本机 / 开始协助 / 设置）+ 卡片式远程协助页；全局 QSS、自绘开关。
  `make e2e-ui` 主窗口截图核验通过（`logs/e2e/ui-main.png`），远程窗口截图
  （`logs/e2e/ui.png`）显示完整远端桌面。
- **被控策略贯通**：UI 开关 → `settings.update`（`auto_accept` / `allow_control`）→
  `session.incoming` 事件携带策略 → host 在未用 CLI 显式指定时采用。
  `cargo test` / `go test` 全绿。
- **修复：首帧黑屏**。DXGI 启动时会先给出全黑纹理，host 之前把它当参考帧编码，
  导致远端首个 IDR 全黑（UI 解码灰度 0）。现与 core selftest 规则一致：跳过全黑初始帧，
  用第一张可见帧作为编码参考。复验后首帧即为真实桌面。
- **输入链路**：`make e2e-input` PASS（host `--dry-run-input` 收到 net-cli 的关键键探针）。
- **单文件安装包**：`make dist` 产出 `dist/NyaDesk-Setup-0.1.0.exe`（约 40MB）。
  已验证 `--silent --dir <临时目录>` 完整解压 30 个文件（含 Qt 插件子目录）；
  双击安装流程（快捷方式/卸载注册表项）未在本机实测。

## Windows 无边框窗口回归

1. 正常大小打开主窗口，再切换到另一个应用并切回，重复数次。检查窗口四边没有出现灰色凸边，圆角仍然可见。用桌面截图核对，不要只用 Qt 的 `QWidget::grab()`，它不包含系统绘制的边框。
2. 从窗口边缘拖动缩放，再拖动标题栏移动窗口。最大化应正好填满当前显示器工作区；还原、最小化后再打开，灰边都不应回来。
