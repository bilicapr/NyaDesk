# NyaDesk 架构

> 本文描述当前 Flutter + Rust + Go + Worker 架构，取代早先 Qt6 桌面端的描述。Qt 时代的模块路径（`ui/`、`net/`、`host/`、`CMakeLists.txt`）已不存在。

## 1. 组件

| 组件 | 语言 | 形态 | 职责 |
|---|---|---|---|
| `nyadesk`（桌面壳） | Rust（`apps/desktop/shell`）+ Flutter 引擎 | 原生窗口壳 + 内嵌 Flutter 界面 | 用 Flutter embedding C API 创建窗口，加载 `apps/nyadesk_ui` 编译的 AOT 资源；按 exe 同目录或 `NYADESK_BIN_DIR` 查找并启动辅助进程 |
| `nyadesk-net` | Go（`apps/network`） | 每图形会话一个守护进程 | 信令客户端、STUN/打洞、QUIC 会话、本地 IPC 服务、配对与中继 |
| `nyadesk-core` | Rust（`apps/core`） | `nyadesk_core.dll`（Windows）/ `libnyadesk_core.so`（Linux）/ cdylib + rlib | 屏幕捕获、H.264/HEVC 编解码、输入注入、C ABI |
| `nyadesk-host` | Rust（`apps/core/host`） | 被控端守护进程 | 经 IPC 接入 net；采集→编码→推帧；收输入→注入 |
| `nyadesk_ui` | Dart / Flutter（`apps/nyadesk_ui`） | 唯一的 UI 工程，桌面与移动共用 | `lib/` 共享页面（导航 `navigation.dart`、主题 `design.dart`、文案 `strings.dart`、设备 `devices.dart`、会话 `session.dart`、设置 `settings.dart`）；`lib/desktop/` 与 `lib/mobile/` 是平台适配层 |
| `nyadesk-signal` | TypeScript（`apps/server`） | Cloudflare Worker + Durable Objects | 设备注册、配对码、在线状态、信令转发、中继配额 |
| Android / iOS 宿主 | Kotlin + 嵌入式 Go 引擎（`apps/android`） | 移动端应用 | 会话、持久化、分享、输入与解码；JNI 入口由 Go 直接导出 |

## 2. 进程与连接

```
控制端                                         被控端
Flutter 界面 (nyadesk_ui)                      Flutter 界面（可选）
  │ IPC control+media（桌面经 nyadesk.exe 内嵌引擎）   │
nyadesk-net ◀──── QUIC/UDP（P2P，失败时中继）────▶ nyadesk-net
     │                                                   │ IPC
     └──────────── WS 信令 ── Worker ───────────────────┘     └─ nyadesk-host
```

- 桌面壳 `nyadesk.exe` 是 Rust 程序，不包含 Flutter 的 C++ runner；`apps/nyadesk_ui/windows` 只有 `CMakeLists.txt` 与 `flutter/`，Flutter 构建负责把 `apps/desktop/shell/target/release/nyadesk.exe` 安装到 runner 输出目录。
- IPC 端点按 profile 隔离：Windows 命名管道；Linux/macOS 使用带用户隔离的 Unix Socket，路径规则见 [`proto/protocol.md`](../proto/protocol.md#2-本地-ipc)。
- 控制连接承载 JSON-RPC 与输入事件；媒体连接承载视频帧（type 2）。
- 一个 net 同时服务 `ui` 与 `host` 两个本地角色，可同时作为控制端与被控端。

## 3. 会话建立时序

1. 设备启动：生成/加载 Ed25519 身份与 device_id → `POST /v1/devices/begin|complete` → `GET /v1/ws` 保持在线。
2. 被控端创建一次性会合码（`pairing.create` → `POST /v1/pairings`）。
3. 控制端输入会合码：`pairing.join` → Worker `lookup` 返回 `device_id + fingerprint`。
4. 控制端 `session.connect` → net 生成 `session_id`，经 WS 发 `offer`（candidates + 指纹）。
5. 被控端 net 收到 `offer` → IPC `session.incoming` → host `session.accept`（授权观看/控制）→ net 回 `answer` 与自身 candidates。
6. 双方从同一 UDP socket 发探针（IPv6 优先、IPv4 并行）；控制端 `Dial`、被控端 `Listen`。
7. QUIC 握手校验 SPKI 指纹；控制流首条 `auth` → `auth_ok{permission}`。
8. 被控端开始推视频（stream 4）；控制端按 permission 发输入（stream 8）。

## 4. 媒体与输入

- 捕获：Windows DXGI；Linux X11 与 Wayland（xdg-desktop-portal ScreenCast + PipeWire）；macOS ScreenCaptureKit。细节与限制见 [`apps/core`](../../core/) 与[跨平台开发与验证](desktop-portability.md)。
- 编码：Windows 优先 NVENC（D3D11 设备、host 内存 NV12），失败回退 openh264；支持 H.264 与 H.265（HEVC，界面可选）。Linux/macOS 的开发构建使用 OpenH264 软编解码。
- 解码：Windows FFmpeg D3D11VA 硬解，失败回退 CPU；Flutter 壳通过 `nyadesk_core.dll` / `libnyadesk_core.so` 解码。Annex-B access unit。
- 视频帧头 30 字节：session_id(u64) / seq(u64) / flags(u8) / screen(u8) / w(u16) / h(u16) / pts(u64)。
- 输入：HID Usage Code；Windows SendInput，Linux X11 XTEST / Wayland RemoteDesktop，macOS 系统事件；需相应系统授权。
- 断线或权限撤销时释放按下的键，停止注入。

## 5. 打洞与传输

- 每地址族一个 UDP socket，交给 `quic.Transport` 独占；`ReadNonQUICPacket` 分流 STUN 与探针。
- 探针：`0E 59 00 00` + session_id u64 LE。
- 候选：公网 IPv4/IPv6 映射 + 内网地址；IPv6 排除 ULA/链路本地。
- 失败分级：候选为空 / 探针超时 / QUIC 握手失败 / 身份不匹配 / 中继不可用。
- 中继凭据：信令设备令牌只在中继与信令同源（scheme+host+port）时使用。`relay_url` 指向另一来源时必须另外配置 `relay_token`，否则回退被拒绝（`RELAY_CREDENTIAL_REQUIRED`），不会把信令令牌发给第三方站点。
- 中继配额（Worker 侧）：每设备最多 16 个并发中继房间、每分钟 30 次加入、每房间 2 个端点；设备租约到期即回收，详见 `apps/server/src/relay/quota.ts`。

## 6. 配置与状态

- 网络配置：Windows `%APPDATA%\NyaDesk\`；Linux `${XDG_CONFIG_HOME:-$HOME/.config}/nyadesk/`；macOS `~/Library/Application Support/nyadesk/`。
- `device.json`：device_id、Ed25519 私钥、device_token、显示名、服务器配置。
- 日志：`logs/`，敏感字段脱敏。

## 7. 平台支持矩阵

| 能力 | Windows | Linux | macOS | Android |
|---|---|---|---|---|
| 屏幕捕获/输入（被控） | DXGI + SendInput，正式发布 | X11 / Wayland 开发预览，需桌面实机验证 | ScreenCaptureKit 开发预览，需授予系统权限 | 移动端为控制端，本机共享开发中 |
| 控制端 | Flutter 桌面壳，正式发布 | Flutter 开发构建，需桌面实机验证 | Flutter 开发构建，需桌面实机验证 | Flutter + Kotlin/Go，控制端 |
| 桌面分发 | 安装器 + 便携 ZIP | `.deb`（Ubuntu 24.04 x64） | `.dmg` / `.zip`（脚本构建） | APK（调试打包脚本） |

锁屏、UAC 安全桌面、Session 0 不保证可控；Windows 按图形会话运行，不注册为系统服务。跨平台验证边界和后续计划见[跨平台开发与验证](desktop-portability.md)。

## 8. 客户端分层与模块边界

NyaDesk 桌面 UI（Flutter 引擎，运行在 Rust 壳进程中）与网络守护进程、被控端是独立进程。UI 不直接访问公网信令或操作被控端资源；Go 不依赖 Flutter 或 Rust 的类型；Rust 被控端通过 IPC 上报采集数据并接收经过会话和权限校验的指令。跨进程结构与帧类型统一定义在 [`proto/protocol.md`](../proto/protocol.md)。

| 层 | 位置 | 负责 |
|---|---|---|
| 桌面表现 | `apps/nyadesk_ui/lib/`（`desktop/` 适配层） | 页面一次编写；`navigation.dart` 外壳与注册表，`design.dart` 主题与组件，`strings.dart` 四语文案，`devices.dart` 设备与协助，`session.dart` 会话，`settings.dart` 设置。 |
| 移动表现 | `apps/nyadesk_ui/lib/mobile/` | 底部四页签、移动端适配；共享页面来自 `lib/`。 |
| 本地客户端 | `apps/nyadesk_ui/lib/desktop/`（`net_client.dart`、`pipe_*.dart`、`daemon_launcher.dart` 等） | 分离控制与媒体连接；Windows 命名管道 / Unix Socket；启动并复用本机 `nyadesk-net` / `nyadesk-host`。 |
| IPC 路由 | `apps/network/internal/ipc` | `codec` 读写帧，`router` 校验握手、帧类型、请求和响应，`peer`/`broadcast` 管理有界队列和回压。 |
| 守护进程业务 | `apps/network/cmd/nyadesk-net`、`apps/network/internal/session` | 本地 RPC、配置、配对和信令生命周期；控制端／被控端会话协商。 |
| 被控端 | `apps/core/host/src` | 事件循环编排会话；生命周期、屏幕采集协调、剪贴板和远端控制各自维护；Unix 权限查询 `--check-permissions`。 |
| 原生壳 | `apps/desktop/shell` | 创建窗口、嵌入 Flutter 引擎、启动/复用辅助进程；不承载业务页面。 |

### 路由约束

- 控制端和媒体端分别握手。录入错误参数不会调用实际业务；可识别请求 ID 的错误关联到该请求回复。
- 服务停止会关闭监听及连接，并取消正在使用上下文的 RPC。等待中的读连接不占用业务线程；半截帧有独立超时。
- 视频包和控制事件包含会话 ID。新连接、关闭某个窗口或窗口外观变化不会复用其他会话的视频接收器。
- IPC 角色用于固定角色与会话路由，不是替代本地 OS 访问控制的安全边界；网络对端仍需原有 QUIC 和设备／配对验证。

### 回归检查

- `cd apps/network && go test ./...`；路由附加检查：`go test -race ./internal/ipc ./cmd/nyadesk-net ./internal/session`。
- `cd apps/core && cargo test --workspace`；如本机有 FFmpeg 依赖，设置 `FFMPEG_DIR` 并将其 `bin` 加入 `PATH`。
- `cd apps/nyadesk_ui && flutter test`（桌面/移动共享页面、管道与会话测试）。
- `cd apps/server && npm test`（TypeScript 类型检查）；本地 wrangler 集成验证见 [testing.md](testing.md)。
- 界面手工回归：以浅色、深色分别检查设备/配对码、收藏、设置、会话页与弹窗；Flutter 界面的对话框为应用内自绘，不再依赖 Qt 对话框资源。UAC、资源管理器和安装器是独立应用。
