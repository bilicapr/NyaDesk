# NyaDesk 架构

## 1. 组件

| 组件 | 语言 | 形态 | 职责 |
|---|---|---|---|
| `nyadesk-net` | Go | 每图形会话一个守护进程 | 信令客户端、STUN/打洞、QUIC 会话、本地 IPC 服务 |
| `nyadesk-core` | Rust | cdylib + rlib | 屏幕捕获、H.264 编解码、输入注入、C ABI |
| `nyadesk-host` | Rust | 被控端守护进程 | 经 IPC 接入 net；采集→编码→推帧；收输入→注入 |
| `nyadesk-ui` | C++/Qt6 | 控制端 GUI | 设备/配对码、远程画面、键鼠转发、设置 |
| `nyadesk-signal` | TypeScript | Cloudflare Worker + DO（独立仓库 NyaDesk_SERVER） | 设备注册、配对码、在线状态、信令转发 |

## 2. 进程与连接

```
控制端                                  被控端
nyadesk-ui ── IPC(control+media) ── nyadesk-net ◀──QUIC/UDP(P2P)──▶ nyadesk-net ── IPC ── nyadesk-host
                                        │                                  │
                                        └──────── WS 信令 ── Worker ────────┘
```

- IPC 端点按 profile 隔离：Windows 命名管道、Linux `$XDG_RUNTIME_DIR/nyadesk/<profile>/`。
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

- 捕获：Windows DXGI；Linux X11 XShm；Wayland portal ScreenCast + PipeWire。
- 编码：Windows 优先 NVENC（D3D11 设备、host 内存 NV12），失败回退 openh264。
  编解码支持 H.264 与 H.265（HEVC，UI 可选）。
  目标链路 NVENC → oneVPL(QSV) / AMF → openh264；Linux：NVENC / VA-API；macOS：VideoToolbox。
- 解码：Windows FFmpeg D3D11VA（N/I/A 通吃），失败回退 FFmpeg CPU 软解；
  Linux：VA-API / CUDA；macOS：VideoToolbox。Annex-B access unit。
- 视频帧头 30 字节：session_id(u64) / seq(u64) / flags(u8) / screen(u8) / w(u16) / h(u16) / pts(u64)。
- 输入：HID Usage Code；Windows SendInput、X11 XTest、Wayland EIS/portal。
- 断线或权限撤销时释放按下的键，停止注入。

## 5. 打洞与传输

- 每地址族一个 UDP socket，交给 `quic.Transport` 独占；`ReadNonQUICPacket` 分流 STUN 与探针。
- 探针：`0E 59 00 00` + session_id u64 LE。
- 候选：公网 IPv4/IPv6 映射 + 内网地址；IPv6 排除 ULA/链路本地。
- 失败分级：候选为空 / 探针超时 / QUIC 握手失败 / 身份不匹配 / 中继不可用。

## 6. 配置与状态

- Windows `%APPDATA%\NyaDesk\`；Linux `~/.config/nyadesk/`。
- `device.json`：device_id、Ed25519 私钥、device_token、显示名、服务器配置。
- 日志：`logs/`，敏感字段脱敏。

## 7. 平台支持矩阵

| 能力 | Windows | Linux X11 | Linux Wayland |
|---|---|---|---|
| 屏幕捕获 | ✓ DXGI | 待实现（XShm） | 待实现（portal ScreenCast + PipeWire） |
| 输入注入 | ✓ SendInput | 待实现（XTest） | 待实现（RemoteDesktop/EIS，权限不足时仅观看） |
| 控制端 Qt | ✓ 已实测 | 代码可移植，未实测 | 代码可移植，未实测 |
| 被控端 | ✓ 已实测 | 待实现 | 待实现 |

锁屏、UAC 安全桌面、Session 0 不保证可控；首版不做 Windows 服务，按图形会话运行。
Linux 侧仅有编译与设计文档（`docs/wayland.md`），尚未实机验证。
