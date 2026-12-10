# NyaDesk 架构

## 1. 组件

| 组件 | 语言 | 形态 | 职责 |
|---|---|---|---|
| `nyadesk-net` | Go | 每图形会话一个守护进程 | 信令客户端、STUN/打洞、QUIC 会话、本地 IPC 服务 |
| `nyadesk-core` | Rust | cdylib + rlib | 屏幕捕获、H.264 编解码、输入注入、C ABI |
| `nyadesk-host` | Rust | 被控端守护进程 | 经 IPC 接入 net；采集→编码→推帧；收输入→注入 |
| `nyadesk-ui` | C++/Qt6 | 控制端 GUI | 设备/配对码、远程画面、键鼠转发、设置 |
| `nyadesk-signal` | TypeScript | Cloudflare Worker + DO（monorepo 内 `apps/server/`） | 设备注册、配对码、在线状态、信令转发 |

## 2. 进程与连接

```
控制端                                  被控端
nyadesk-ui ── IPC(control+media) ── nyadesk-net ◀──QUIC/UDP(P2P)──▶ nyadesk-net ── IPC ── nyadesk-host
                                        │                                  │
                                        └──────── WS 信令 ── Worker ────────┘
```

- IPC 端点按 profile 隔离：Windows 命名管道；Linux/macOS 使用带用户隔离的 Unix Socket，路径规则见 [`proto/protocol.md`](../proto/protocol.md#2-本地-ipc)。
- 控制连接承载 JSON-RPC 与输入事件；媒体连接承载视频帧（type 2）。
- 一个 net 同时服务 `ui` 与 `host` 两个本地角色，可同时作为控制端与被控端。

## 3. 会话建立时序

1. 设备启动：生成/加载 Ed25519 身份与 device_id → `POST /v1/devices/begin|complete` →
   `GET /v1/ws` 保持在线。
2. 被控端创建一次性会合码（`pairing.create` → `POST /v1/pairings`）。
3. 控制端输入会合码：`pairing.join` → Worker `lookup` 返回 `device_id + fingerprint`。
4. 控制端 `session.connect` → net 生成 `session_id`，经 WS 发 `offer`（candidates + 指纹）。
5. 被控端 net 收到 `offer` → IPC `session.incoming` → host `session.accept`（授权观看/控制）
   → net 回 `answer` 与自身 candidates。
6. 双方从同一 UDP socket 发探针（IPv6 优先、IPv4 并行）；控制端 `Dial`、被控端 `Listen`。
7. QUIC 握手校验 SPKI 指纹；控制流首条 `auth` → `auth_ok{permission}`。
8. 被控端开始推视频（stream 4）；控制端按 permission 发输入（stream 8）。

## 4. 媒体与输入

- 捕获：当前为 Windows DXGI；后续评估 Linux X11 XShm、Wayland ScreenCast + PipeWire、macOS ScreenCaptureKit。
- 编码：Windows 优先 NVENC（D3D11 设备、host 内存 NV12），失败回退 openh264。
  编解码支持 H.264 与 H.265（HEVC，UI 可选）。
  目标链路 NVENC → oneVPL(QSV) / AMF → openh264；Linux：NVENC / VA-API；macOS：VideoToolbox。
- 解码：Windows FFmpeg D3D11VA，失败回退 CPU；Unix 开发构建先使用 OpenH264 软解。VA-API / CUDA 和 VideoToolbox 均为后续选项。Annex-B access unit。
- 视频帧头 30 字节：session_id(u64) / seq(u64) / flags(u8) / screen(u8) / w(u16) / h(u16) / pts(u64)。
- 输入：HID Usage Code；被控端目前只实现 Windows SendInput，X11 XTest、Wayland EIS/portal、macOS 系统事件仍待实现。
- 断线或权限撤销时释放按下的键，停止注入。

## 5. 打洞与传输

- 每地址族一个 UDP socket，交给 `quic.Transport` 独占；`ReadNonQUICPacket` 分流 STUN 与探针。
- 探针：`0E 59 00 00` + session_id u64 LE。
- 候选：公网 IPv4/IPv6 映射 + 内网地址；IPv6 排除 ULA/链路本地。
- 失败分级：候选为空 / 探针超时 / QUIC 握手失败 / 身份不匹配 / 中继不可用。
- 中继凭据：信令设备令牌只在中继与信令同源（scheme+host+port）时使用。`relay_url`
  指向另一来源时必须另外配置 `relay_token`，否则回退被拒绝（`RELAY_CREDENTIAL_REQUIRED`），
  不会把信令令牌发给第三方站点。

## 6. 配置与状态

- 网络配置：Windows `%APPDATA%\NyaDesk\`；Linux `${XDG_CONFIG_HOME:-$HOME/.config}/nyadesk/`；macOS `~/Library/Application Support/nyadesk/`。
- `device.json`：device_id、Ed25519 私钥、device_token、显示名、服务器配置。
- 日志：`logs/`，敏感字段脱敏。

## 7. 平台支持矩阵

| 能力 | Windows | Linux | macOS |
|---|---|---|---|
| 屏幕捕获 | DXGI | 待实现（[Wayland 设计](wayland.md) / X11） | 待实现 |
| 输入注入 | SendInput | 待实现 | 待实现 |
| 控制端 Qt | 正式发布 | 开发构建，需桌面实机验证 | 开发构建，需桌面实机验证 |
| 桌面被控端与分发 | 正式发布 | 未发布 | 未发布 |

锁屏、UAC 安全桌面、Session 0 不保证可控；Windows 按图形会话运行，不注册为系统服务。跨平台验证边界和后续计划见[跨平台开发与验证](desktop-portability.md)。

## 8. 客户端分层与模块边界

NyaDesk 桌面 UI、网络守护进程和被控端是三个独立进程。Qt 不直接访问公网信令或操作被控端资源；Go 不依赖 Qt 或 Rust 的类型；Rust 被控端通过 IPC 上报采集数据并接收经过会话和权限校验的指令。跨进程结构与帧类型统一定义在 [`proto/protocol.md`](../proto/protocol.md)。

| 层 | 位置 | 负责 |
|---|---|---|
| 桌面表现 | `ui/src` | 窗口、设置、远程画面和输入。`assistpage`、`favoritespage` 和 `settings_*` 独立；`devicestore` 管理收藏持久化。`remoteview_*` 分离解码、渲染和输入；`framelessdialog` 统一应用弹窗窗口边框。 |
| 本地客户端 | `ui/src/netclient.cpp`、`mediareader.cpp` | 分离控制与媒体。控制连接收到匹配的 `hello` 成功回包后才通知 UI；媒体线程按会话号分发帧，不经过 GUI 消息队列。 |
| IPC 路由 | `net/internal/ipc` | `codec` 读写帧，`router` 校验握手、帧类型、请求和响应，`peer`/`broadcast` 管理有界队列和回压。 |
| 守护进程业务 | `net/cmd/nyadesk-net` | 本地 RPC、配置、配对和信令生命周期；会话协商由 `net/internal/session` 的控制端／被控端模块分别处理。 |
| 被控端 | `host/src/daemon` | 事件循环编排会话；生命周期、屏幕采集协调、剪贴板和远端控制各自维护。 |

### 路由约束

- 控制端和媒体端分别握手。录入错误参数不会调用实际业务；可识别请求 ID 的错误关联到该请求回复。
- 服务停止会关闭监听及连接，并取消正在使用上下文的 RPC。等待中的读连接不占用业务线程；半截帧有独立超时。
- 视频包和控制事件包含会话 ID。新连接、关闭某个窗口或窗口外观变化不会复用其他会话的视频接收器。
- IPC 角色用于固定角色与会话路由，不是替代本地 OS 访问控制的安全边界；网络对端仍需原有 QUIC 和设备／配对验证。

### 回归检查

- `cd net && go test ./...`；路由附加检查：`go test -race ./internal/ipc ./cmd/nyadesk-net ./internal/session`。
- `cargo test -p nyadesk-host`；如本机有 FFmpeg 依赖，设置 `FFMPEG_DIR` 并将其 `bin` 加入 `PATH`。
- 以浅色、深色分别打开新增收藏、自定义验证码、安全密码、邀请确认、选择目录、调试日志和导出日志；确认无 Windows 标题栏、可拖动、Esc／关闭按钮均不提交。UAC、资源管理器和安装器是独立应用，不受客户端自绘窗口影响。
