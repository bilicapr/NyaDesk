# NyaDesk 架构与代码审查报告

> **历史快照（0.2.62，Qt6 时代）**：审查对象里的 `ui/`、`net/`、`host/`、`CMakeLists.txt` 等路径已随 Qt 客户端和旧布局移除，文中行号与结论只对应当时工作区。现行架构见 [architecture.md](architecture.md)，现行构建与测试见 [testing.md](testing.md) 与 [packaging.md](packaging.md)。

版本基线：`0.2.62`（`CMakeLists.txt:3`、`Cargo.toml:6-8`、`net/cmd/nyadesk-net/main.go:21`、`net/mobile/engine.go:36`、`ui/app.rc`）
审查对象：`core/`、`host/`、`net/`、`ui/`、`proto/`、`scripts/`、`.github/`

**审查基线是当前工作区，不是 `HEAD`。** 本轮开始时工作区已存在 11 个未提交的 `net/` 侧改动（`git diff --stat`：+523/−22），其中包括 control payload 防 panic（`quicx/session.go` 的 `ParseControlObject`）、relay 凭据来源限定（`relay/packetconn.go` 的 `ErrCredentialScope`）、信令侧 `SetRelayToken`、`config.go` 的配对刷新校验，以及 4 个新增测试文件。本报告的所有行号与结论都对应**含这些改动的工作区**。这些改动已经修掉的项（例如"远端发 `null` control 导致 nil map panic"、"跨源中继收到信令 token"）本报告不再列为风险；它们与 `HEAD` 的差异不在本报告评审范围内。

## 0. 方法与证据口径

结论分三档：**已验证**（亲自打开代码核对了行号）、**推断**（代码结构支持但未运行验证）、**未验证**（需要本仓库之外的信息）。证据格式 `文件:行号`；给不出行号的判断不写。

流程：四个独立上下文的只读代理分别梳理 Go 网络层、Rust core/host、Qt UI、横切安全与耦合专项；初稿完成后，两个独立上下文的审核代理在**不采信本报告任何表述**的前提下逐条回代码复核。复核推翻了初稿中的 **11 条定论**（含 3 条核心正确性结论）**与 1 类数字口径**，全部已按下述方式修正，修正记录见第 13 节。

规模实测（`find`/`wc -l` 直接计数）：

| 区域 | 语言 | 生产行数 | 文件数 |
|---|---|---|---|
| `core/src` | Rust | 8,547 | 15 |
| `host/src` | Rust | 6,943（含约 2.3k 测试） | 20 |
| `net/internal` + `net/cmd` + `net/mobile` | Go | 11,118 | 71（含 29 个 `_test.go`） |
| `ui/src` | C++/Qt6 | 13,598 | 54 |
| 合计 | 4 种语言 | **约 40,200** | 约 160 |

测试：Go 29 个测试文件，Rust 56 个 `#[test]`/`#[tokio::test]`，Qt 2 个测试目标。

## 1. 系统全景

NyaDesk 是远程桌面/远程协助产品，形态是**同机四组件 + 外部信令服务**：

```
控制端机器                                     被控端机器
┌──────────────────────────────┐              ┌──────────────────────────────┐
│ nyadesk.exe   (C++/Qt6)      │              │ nyadesk.exe   (C++/Qt6)      │
│       │ IPC 控制 + 媒体        │              │       │ IPC                  │
│ nyadesk-net.exe (Go)         │              │ nyadesk-net.exe (Go)         │
│       │                      │◀─── QUIC ───▶│       │                      │
│ nyadesk-host.exe (Rust)      │   UDP P2P    │ nyadesk-host.exe (Rust)      │
│       │                      │   或 WS 中继  │       │                      │
│ nyadesk_core.dll (Rust)      │              │ nyadesk_core.dll (Rust)      │
└──────────────────────────────┘              └──────────────────────────────┘
             │                                            │
             └───────── WSS 信令 ──── Cloudflare Worker ───┘
                                      （独立仓库 NyaDesk_SERVER）
```

1. **本仓库没有服务端**。`net/` 全部是客户端网络栈。可称"服务端"的只有两处：`net/internal/signal/client.go`（信令**客户端**）与 `net/internal/ipc/server.go`（**本地** IPC 服务端）。真服务端在独立仓库，本报告只能标注为未验证。
2. **三进程职责不重叠**：Qt 只画界面；Go 只碰网络与身份；Rust host 只碰屏幕与键鼠；`nyadesk_core.dll` 只提供采集/编解码/注入原语。
3. **app 端只有内核**：`net/mobile/` 仅 `engine.go`（1,158 行）与 `capi/cgo_exports.go`（254 行），全仓唯一 `import "C"` 的文件就是后者。没有 Android/iOS 工程文件（无 gradle/xcodeproj/swift/kotlin）。移动端暴露的是 7 个 C ABI 函数 + `map[int64]*Engine` handle 表（`cgo_exports.go:47-52,100-260`）。
4. **core 的两种消费方式不同**：`host` 通过 `nyadesk-core = { path = "../core" }` 以 **rlib 静态链接**使用；`nyadesk_core.dll`（`core/Cargo.toml:8` 的 `cdylib`）只服务 Qt。即"C ABI 是给 C++ 的 adapter，不是三个消费者共用的枢纽"。

## 2. 四端组成与模块内逻辑

### 2.1 `core/`（Rust）

媒体原语的唯一实现。

| 模块 | 职责 | 入口 |
|---|---|---|
| `capture/windows.rs`（1,615） | DXGI Desktop Duplication + GDI BitBlt 回退 + D3D11 VideoProcessor 色彩转换 | `DesktopCapture::next_nv12_frame`（`274-374`） |
| `convert.rs`（948） | BGRA→I420/NV12（含缩放）、NV12→I420，持久线程池分带并行 | `bgra_to_nv12_scaled`（`379`） |
| `encode/h264.rs`（737） | **门面 + OpenH264 软编**；后端选择只在此文件 | `H264Encoder::new_with_size`（`86-173`） |
| `encode/nvenc.rs`（827） | nvEncodeAPI 直绑（`libloading`） | `NvencEncoder::encode`（`474`） |
| `encode/ffmpeg_hw.rs`（1,037） | FFmpeg 硬编（QSV/AMF/MF）+ 可选 D3D11 零拷贝输入 | `FfmpegHwEncoder::encode`（`242`） |
| `decode/ffmpeg.rs`（1,832） | D3D11VA/D3D12VA/DXVA2/CUDA/SW + WGL interop blitter | `decode_yuv_ex`（`795`） |
| `decode/h264.rs`（323） | **共享解码类型** + OpenH264 软解 + 帧缓冲池 | `acquire_frame_buffer`（`17`） |
| `input/windows.rs`（235） | HID usage → Set-1 scan code → `SendInput` | `key`（`70`） |
| `ffi.rs`（749） | 15 个 `extern "C"` 符号 + `DecoderImpl` 硬/软切换 | `nyadesk_decoder_create`（`310`） |

**三条编码后端并行，运行时按序探测**：`NYADESK_ENCODER` 覆盖优先，否则 NVENC → FFmpeg 硬编 → OpenH264（`encode/h264.rs:100-163`）。硬件编码运行期报错会整体降级软编并把 codec 强制回落 H.264，即 **HEVC 会话可能静默变 H.264**，只靠帧头 `CODEC_ID` 位告知对端。

**C ABI 契约**：`ui/include/nyadesk_core.h:12-117` 的 15 个声明与 Rust 侧同名同签名，`#[repr(C)]` 结构字段顺序宽度一致。所有权是隐式契约：`nyadesk_free_rgba` 必须用与分配相同的 `len` 调用（`ffi.rs:596-600`）；`nyadesk_decoded_frame_free` 自己用 `stride*height` 重建长度（`ffi.rs:586-590`）。GPU 帧用 `Arc::into_raw` 泄漏强引用交给 C（`decode/ffmpeg.rs:331`），必须由 `nyadesk_gpu_frame_release` 回收（`ffi.rs:384-388`），UI 在析构里做（`ui/src/remoteview_decode.cpp:28-33`）。**没有任何断言保护这些约定。**

**色彩元数据只在软编路径不一致**：`VuiConfig::bt601()` 只在 `open_software()` 里设置（`encode/h264.rs:221-238`），而像素在 ≥1280×720 时按 BT.709 转换（`convert.rs:379-381` + `frame.rs:19-21`）。FFmpeg 硬编反而按真实色彩空间设置 `colorspace`（`encode/ffmpeg_hw.rs:849-852`），NVENC 路径不写 VUI 色彩信息。所以只有 **OpenH264 软编会话**的 SPS 与实际像素矩阵不一致，靠帧头 `FLAG_COLOR_BT709` 覆盖才正确。

`unsafe` 分布（grep 计数）：`decode/ffmpeg.rs` 68、`ffi.rs` 50、`capture/windows.rs` 44、`encode/ffmpeg_hw.rs` 39、`encode/nvenc.rs` 33、`convert.rs` 14、`frame.rs` 9、`input/windows.rs` 4，合计 293。非测试 `unwrap()/expect()` 222 处。`TODO/FIXME` 仅 2 条，都是"Linux 后端待做"（`capture/mod.rs:8`、`input/mod.rs:8`）。

**生产代码死 API**：`nyadesk_decoder_decode` + `nyadesk_decoded_frame_free` 在 `ui/` 零调用（仅头文件声明）；UI 只用 `nyadesk_decoder_decode_yuv_ex`（`ui/src/remoteview_decode.cpp:163`）。Rust 自己的单测仍在用，属"生产死代码、测试活代码"。

### 2.2 `host/`（Rust，被控端守护）

把 core 的原语接上 IPC 与会话状态机，是唯一真正碰本机屏幕与键鼠的进程。

启动：`main.rs`（`#[tokio::main]`）→ `daemon::run`。CLI 面 `--profile/--auto-accept/--mode/--fps/--bitrate-kbps/--self-test/--dry-run-input/--check-permissions/--log-level`（`main.rs:14-47`）。`--mode` 缺省 `None` 表示跟随 net 下发的策略；`--auto-accept` 与 `mode != View` 组合会打警告。注意 `--fps` 的 doc 注释写"1–60"而 parser 上限是 240（`main.rs` 同组两行自相矛盾）。

**并发模型混合了五套原语**：

| 原语 | 位置 | 用途 |
|---|---|---|
| tokio `mpsc(256)` | `daemon.rs:129` | control 帧 reader → Host |
| tokio `mpsc(16)` | `daemon.rs:130` | 采集统计回写 |
| tokio `watch(None)` | `daemon.rs:131` | 活动视频队列（writer 订阅） |
| tokio `watch(live_options)` / `watch(NetFeedback)` | `lifecycle.rs:278-280` | 会话画质 / ABR 输入 |
| `std::sync::Mutex + Condvar` | `media.rs:125-133`、`capture.rs:264-274` | 帧队列（**非 tokio 原语**，在 async 上下文里用阻塞锁） |
| `std::sync::mpsc::sync_channel(1)` | `unix_desktop/macos.rs:127`、`wayland.rs:362` | 原生采集回调 → 采集线程 |

采集→编码→推帧（Windows）：`lifecycle.rs:407 apply_permission` → `CaptureWorker::start`（`capture_worker.rs:58`）→ `spawn_blocking(capture::stream)`（`capture_worker.rs:79`）→ 自建 std 采集线程（`capture.rs:583`）→ 单槽 `FrameMailbox`（`capture.rs:302`）→ 同 blocking 线程 `run_encode_loop`（`capture.rs:623`）→ `Packet::new`（`media.rs:47`）→ `Queue::publish`（`media.rs:225`）→ writer（`media.rs` `write_stream`）。

丢帧三层：`MAX_QUEUED=3` 满则清空并要求 IDR（`media.rs:213-228`）、发布时满则清空（`media.rs:234-252`）、`MAX_AGE=200ms` 老化丢弃（`media.rs:296-309`）。三层都会置 `needs_idr`，而 `needs_idr` 为真时只放行 recovery frame——**拥塞时形成"丢帧→请求 IDR→IDR 是最大帧→更易再满"的正反馈**。这三层的交互比它们各自的设计更值得关注。

**ABR 只存在于 Windows**：唯一消费 `session.net_feedback` 的入口 `capture_worker.rs:166-191` 与 `daemon.rs:353-354` 都在 `#[cfg(windows)]` 下，决策在 `AbrController::evaluate`（`capture.rs:101-197`），下探需连续 2 个拥塞样本 +3s 冷却，上探需 3/6s 干净 +10s 停放，地板 400 kbps。Linux/macOS 只用静态码率，且 fps 被硬压到 1..=30（`unix_desktop.rs:290`），X11 固定 33 ms 抓帧（`x11.rs:133`）。

会话状态机（`session.rs`）：`ready() = accepted && connected`（`105-107`）；`effective()`（`109-122`）算权限交集，且**平台不对称**——Windows 的 `view` 用 `permission.is_none_or(...)`（缺权限信息时放行），Unix 用 `permission.is_some_and(...)` 且 `update_permission` 只许降不许升（`87-94`）。

输入收口在 `remote_control.rs`：入口校验 `effective().control`（`57-63`），循环内每帧只比对 `session_id`（`84-85`），遇到 CONTROL 帧立刻中断本批（`103-106`，测试 `approval_tests.rs:215-270`），批量上限 Windows 64 / Unix 8，Unix 另有 8 ms 批截止。

退出与重连：`serve()` 返回错误即视为会话结束，500 ms 后**无限重连**（`daemon.rs:45-68`）。host 无单实例保护。UI 侧 `ProcessManager` 只启动一次、`finished` 只记日志不重启（`processmanager.cpp:124-130,152-158`），所以不会进程风暴，但 host panic 后也不会自愈。

### 2.3 `net/`（Go）

**包依赖无环**，但有两处逻辑反向：`punch`（传输层）为拿 `signal.Candidate` 依赖信令层（`punch/punch.go:18,679`）；`device`（身份层）为原子写 JSON 依赖 `config`（`device/device.go:192`）。`config` 被底层广泛依赖，改动面大。

IPC 层分离干净：

- `codec.go`：5 字节帧头，`Control=1/Video=2/Input=3`、`MaxFrame=16MiB`、`VideoHeader=30`；读头先验长度不分配；Control/Input 限 64 KiB；≤4 KiB 帧栈上合并单次写。
- `router.go`：帧准入（`acceptsFrame`：media 连接只收 Host 的 Video；control 连接只收 Control 或 UI 的 Input）→ 握手（首帧必须 Control、id 非空、方法名严格、role ∈ {ui,host}、proto、profile）→ 派发 → 响应。越权但结构完整的帧被 `io.CopyN(io.Discard)` 吃掉并计数，8 次后断链。
- `peer.go`：每连接有界队列（control 256 / media 8），`send` 非阻塞丢弃，`takeMouse` 实现 mouse_move latest-wins，写侧合并最多 16 帧再 Flush。
- `broadcast.go`：满即丢并计数，视频每 10 次、控制每 20 次告警。

会话层文件职责清晰（`state.go` 状态表 + `manager.go` 注册表 + `signaling.go` 信令入口 + `controller.go` 主动方 + `host.go` 被动方 + `candidates.go`/`dial.go` 打洞拨号 + `forward.go` 帧转发）。状态唯一写点是 `manager.go` 的 `e.state = to`，转移白名单在 `state.go:19-33`。权限三层取交集：net 审批（`manager.go:342-361`）、线路授权（`quicx/session.go:196-210`）、host 终审（`session.rs:109-122`）。

但 `forward.go`（651 行）把 5 类职责混在一处：TLS 版本名（`forward.go:21`）、输入解析与校验、视频/输入/统计写入循环、`net_feedback` 与拥塞、会话拆除与按键释放、控制透传。

**`SendControl` 没有权限门**（`forward.go:545-556`）：只校验 `e.role == role && e.state == Connected`，**不看 `link.Permission.Control`**。这是 R7 的根因——net 把任何 `session.control` 都转给 host，host 是唯一防线。

打洞：探针 32 字节定长 `0E 59 00 00` + LE session id（`punch/punch.go:34-46`），候选最多 24 个，STUN 缓存 TTL 60s + epoch 防旧结果回写，超时分级 STUN 250/500/1000ms、探测 4s + 100ms 轮 + IPv6 60ms grace。socket 分流靠 `quic.Transport.ReadNonQUICPacket`（`punch.go:139-147`），探针/STUN 由 `Socket.read` 复用同一 reader。

`quicx/session.go` 流映射：stream 0 = auth/控制，4 = 视频，8 = 输入。控制通道支持 deflate+base64（阈值 512 B，解压上限 1 MiB），输入支持二进制压缩码。

### 2.4 `ui/`（C++/Qt6）

只做三件事：进程编排、IPC 客户端、画帧与送输入。

启动：`main.cpp` → `MainWindow` → `QTimer::singleShot(0, startDaemonConnection)`。`ProcessManager` 用两个 `QProcess` 拉起 net 与 host，参数纯 `QStringList`（无 shell），均带 `--profile <p> --log-level debug`，host 不传 `--auto-accept/--mode`。可执行文件查找顺序 `NYADESK_BIN_DIR` → `<app>/bin` → `<app>/` → `../../../target/{release,debug}`。

**Windows 用 Job Object `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`**（`processmanager.cpp:24-43`）：语义是"**UI 崩溃时子进程被内核一起杀**"，不是"子进程存活"。Unix 无等价机制（只有正常退出路径），UI 被 SIGKILL 时 net/host 会变孤儿。

两条 IPC 连接，理由写在 `netclient.h:19-23`——原文讲的是**独立后台 IO 线程**（避免 GUI 阻塞与额外拷贝），不是"两条连接才不阻塞"。控制连接跑 GUI 线程，媒体连接跑 `QThread::HighPriority`。帧进 GUI 的路径：媒体线程把 payload **拷贝一次**成 `QByteArray`（`mediareader.cpp:52-63`，注释写明 "One allocation"）→ `VideoPacket` 移动 → `VideoSink` 回调 → 解码线程 → `shared_ptr<YuvFrameData>` → `QMetaObject::invokeMethod(..., Qt::QueuedConnection)` 触发 `paintGL`。收包不阻塞 GUI，每帧**一次**额外拷贝。

**控制通道没有重连**：`onControlDisconnected` 只发信号，全仓 `connectToDaemonAsync` 只有两次调用（`mainwindow_ipc.cpp:93,110`）。媒体通道有 200ms→2000ms 退避重连。业务 RPC **没有超时**，`m_pending` 只在断线时清空——断线后所有 in-flight 请求的响应永远不到也不会超时，"配对码生成中""连接中"这类按钮会永久卡在忙碌态直到重启 UI。

远程窗口是一个类摊在 5 个文件、2,140 行 + 290 行头。零拷贝（WGL_NV_DX_interop2）**默认关闭**，必须显式 `NYADESK_D3D11_INTEROP=1`，理由是 NVIDIA UMD 在共享 `ID3D11DeviceContext` 并发时崩溃（`remoteview_render.cpp:158-171`）。硬解失败立刻把 `m_d3d11InteropSupported` 置 false 让下帧回 CPU 路径。帧队列按时间预算限流（100ms 延迟或 32 帧上限即整队丢弃并请求 IDR），IDR 请求 400ms 冷却。键盘用 `WH_KEYBOARD_LL` 全局钩子，回调只判定并 `invokeMethod` 异步转发。

**UI 从不展示对端指纹**：`grep -i fingerprint ui/` 零命中，而 net 明明把它塞进了 `session.incoming`（`signaling.go:228,246`）。

## 3. 信任边界

| 边界 | 机制 | 结论 |
|---|---|---|
| 远端 ↔ 本机 | QUIC/TLS1.3 + 自签证书 SPKI 指纹钉定；0-RTT 与 SessionTicket 均关（`quicx/transport.go:147,152-157,200-307`） | 成立，但见 R2/R3 |
| 本机进程 ↔ net | Windows 命名管道 DACL `D:P(A;;GA;;;SY)(A;;GA;;;<uid>)`（`ipc/endpoint_windows.go:26`）；Unix 私有 socket 目录（`0700` + 属主校验，`endpoint_unix.go:42-63`） | Windows 成立；**Unix 缺对端 UID 校验**（全仓 `SO_PEERCRED` 零命中） |
| **host ↔ net** | host 连接时校验**服务端进程**：`GetNamedPipeServerProcessId` + `OpenProcessToken` + `EqualSid`（`host/src/ipc.rs:50,108-173`） | **已实现**，且实现的是最敏感的那个客户端 |
| **ui ↔ net** | `LocalIpc::hasPrivateDirectory` 在 Windows 上 **`return true`**（`localipc.cpp:36-42`），无任何对端校验 | **缺失**（R12） |
| 本机文件 ↔ 私钥 | `MkdirAll(0700)` + `CreateTemp(0600)` + `Link/Rename` 原子发布（`device/device.go:93,126`、`config/config.go:268-273`） | Unix 成立；Windows 权限位无效且无 ACL（R13） |
| 中继凭据 ↔ 目标 origin | 工作区新增 `ErrCredentialScope`：跨源 dial 在任何 I/O 之前拒绝，信令 token 不会到达异源中继（`relay/packetconn.go`） | 成立（本轮新修） |
| 信令服务 | 只被当作可信中继 | 已声明为信任假设，但 payload 无设备签名（R3） |

## 4. 业务流水线

### 4.1 启动

UI 探测 3s（75×40ms）看 net 是否在跑，失败才拉起（`m_initialProbe` 保证只拉一次）→ net 读 `settings.json` + `device.json`，开 UDP socket、WarmSTUN、起 signaling goroutine、起 IPC server → host 连两条 IPC 并 `hello` → UI 连两条 IPC。net 还会在 UI 全断后延迟 2s 复查 `HasRole(UI)` 再自行退出（`daemon.go:122-141`）。

### 4.2 连接建立（8 步）

1. 设备注册：`/v1/devices/begin` 取 challenge → Ed25519 签 `NyaDesk-register:<id>:<challenge>` → `complete` 换 token 落盘，响应必须回显本机 id（`signal/client.go:326-359`）。
2. 被控端 `pairing.create` → `POST /v1/pairings`。
3. 控制端 `pairing.join` → Worker lookup 返回 `device_id + fingerprint`。
4. `session.connect` → net 生成 session_id，经 WS 发 offer（candidates + cert_fingerprint）。
5. 被控端收 offer → `session.incoming` → host `session.accept` → 回 answer。
6. 双方同一 UDP socket 发探针（IPv6 优先、IPv4 并行），控制端 Dial、被控端 Listen。
7. QUIC 握手校验 SPKI；控制流首条 `auth` → `auth_ok{permission}`。
8. 被控端推视频（stream 4）；控制端按 permission 发输入（stream 8）。

失败分级齐全；被控端审批 45s 超时自动 Reject。

### 4.3 推流

core 采集 → 编码 → `Packet` → host 队列 → IPC type 2 → net 转发 → QUIC stream 4 → 对端 net → IPC type 2 → UI 解码 → `paintGL`。反馈反向走 `session.net_feedback` → host `AbrController` → `reconfigure`。

### 4.4 输入

UI 钩子/鼠标 → 归一化坐标 → type 3 JSON → net `deliverInput` → QUIC stream 8 → 对端 net → host IPC → `remote_control.rs` 校验 → `input::inject` → `SendInput`。断线/撤销时清空按下的键。

### 4.5 剪贴板

上行：350ms 轮询序列号，仅 Windows、仅 `control && clipboard_sync.enabled()`，单飞 + 哈希去重，上限 64 KiB。下行：`"clipboard"` action（`remote_control.rs:283-292`），需有效控制权 + 同步开启，**无频次限制**，每条消息起一个 `spawn_blocking` 打开系统剪贴板。`ClipboardSync` 默认 `enabled: true`（`clipboard.rs:23-30`，单测 `clipboard_sync_defaults_enabled_and_invalidates_pending_reads` 断言）。

### 4.6 退出

UI：托盘 → 存网设置 → 关窗口 → `qApp->quit()`，同时起一个 **12s 后 `std::_Exit(0)` 的 detach 线程作为卡死兜底**（`mainwindow_ipc.cpp:330-337`）。它是解药不是病因：退出慢的原因是别的对象没退，这个线程负责最坏情况下强杀。`aboutToQuit` 里 `stopDaemonProcesses`：Windows `kill()`+`waitForFinished(1000)`，Unix 先 `terminate()`。

net：`<-ctx.Done()` 后 defer 逆序关 Manager、IPC、signaling。host：信号 → `serve` 的 biased 首分支 → `close_session` 后返回。

## 5. 耦合度

### 5.1 契约没有单一真源（核心架构问题）

`proto/` 只有 `protocol.md` 一篇散文，全仓无 `.proto/.capnp/.fbs`，无代码生成。三端手写字符串与字节偏移。同一 envelope 被**四处独立定义**：

| 端 | 定义 | 已知缺陷 |
|---|---|---|
| Go | `ipc/contracts.go:28-39`（`Response{id, ok, result, error}`） | — |
| Rust | `host/src/ipc.rs:259-263`（`Response{id, ok, error}`） | **没有 `result` 字段**，serde 静默丢弃。将来 host 若需要读任何 RPC 的 result，不会编译报错、只会拿到空值 |
| Go 移动端 | `mobile/engine.go:485-505`（手拼 JSON 字符串） | 绕过了 `decodeRPCObject` 的严格解码 |
| C++ | `ui/src/netclient.cpp:277-300`（`QJsonDocument`） | — |

5 字节帧头、30 字节视频头、flag 位定义各被抄 3-4 份（`ipc/codec.go:12-27`、`host/src/media.rs:32-90`、`ui/src/ipcwire.h:11-40`、`ui/include/nyadesk_core.h:42-49`）。

### 5.2 已发生的漂移（5 条实证，均回代码确认）

1. `device.info` 返回 5 个 `protocol.md:73` 未列字段：`relay_token_configured`、`relay_cross_origin`、`pairing_refresh`、`pairing_mode`、`pairing_custom_code`（`rpc.go:189-195`）。
2. `session.incoming` 多出 `video_codecs`（`signaling.go:236`），`protocol.md:93` 未列；host 真的在读它（`lifecycle.rs:56`）。
3. `fps` 的真实不一致是「契约与 host parser 都是 1..240，但 `host/src/main.rs` 同组两行的 doc 注释写 1–60，而 Unix 采集再 clamp 到 30」。三处口径不同，但不是我初稿写的"1..240 / 1..240 / 1..30 三个不同上限"。
4. 移动端 `session.accept` 一律走 `sm.Accept`（`engine.go:649-659`），桌面 UI 角色走 `sm.Approve`（`rpc_session.go:89-93`）——**同一方法名两种语义**。
5. 移动端 `session.stop_sharing` **没有分支**（`rpc.go:46` 有，移动端 switch 里没有），桌面有。
6. **本轮工作区已开始补齐移动端**：`net/mobile/engine.go` 新增 `relay_token_configured`/`relay_cross_origin`、`session.connect` 的 `video_codecs`（含 `normalizeDecoderCodecs` 校验）、`settings.update` 的 `relay_token` 与 live client 热应用。本节其余条目（`RequestID`、`stop_sharing`、`prefer_physical_udp`、`Validate()`）在写作时仍缺，以工作区为准会随时间变化——引用前先 grep 确认。

> 初稿中"'`enable_relay` vs `relay_enabled`' 同义字段两种命名"与"'`resolution: native` 落到 1920×1200'"两条被复核推翻：`relay_enabled` 只出现在**结构化日志键**里（`controller.go:19`、`host.go:17,191`、`signaling.go:201,287`），不在任何 wire payload；`native` 在 `lifecycle.rs:233-236` 与 `remote_control.rs:160-163` 都有独立分支映射到 3840×2160，`_ => (1920,1200)` 只接 `auto`/未知值。两条均已删除。

### 5.3 "一处改动要改多处"

| 维度 | 处数 | 位置 |
|---|---|---|
| 版本号 | 6 个文件（8 处字符串 + app.rc 的四元组） | `CMakeLists.txt:3`、`Cargo.toml:6`、`Cargo.lock`（2）、`net/cmd/nyadesk-net/main.go:21`、`net/mobile/engine.go:36`、`ui/app.rc`（4 处数字/字符串） |
| 默认 fps/bitrate | 4 | `config.go:166`(60/8000)、`main.rs`(60/8000)、`controlcenter.h:25-26`、`scripts/e2e-local.sh:87-88` |
| resolution 枚举 | 5 | `config.go:224-226`、`lifecycle.rs:233-239`、`remote_control.rs:160-166`、`controlcenter.cpp:223-226`、`settingspage.cpp:150-153` |
| profile 路径规则 | 3 份实现 | `endpoint_unix.go:21-22`、`endpoint_windows.go:11-13`、`host/src/ipc.rs:27-28,57-58`、`ui/src/localipc.cpp:13-35`（注释自认 "Mirror net/... and host/..."） |
| profile 校验 | 1 实现 / 4 使用，**UI 无校验** | `config.go:28-30`；UI 直接拼串（`localipc.cpp:13-15`） |
| HID 码表 | 5 张独立表 | `remoteview_input.cpp:19,71-119`、`core/src/input/windows.rs:9`、`unix_desktop/{x11.rs:194,wayland.rs:287,macos.rs:225}` |

### 5.4 反向依赖与状态共享

- 传输层依赖信令 DTO：`punch→signal`。
- `impl Host` 散在 5 个文件（`daemon.rs`、`lifecycle.rs`、`remote_control.rs`、`capture_worker.rs`、`unix_access.rs`），`impl ActiveSession` 写在 `capture_worker.rs:138`，而结构体声明在 `daemon.rs:186`。`self.session`、`self.live_options`、`self.net_feedback` 各被 2-3 个文件读写。
- UI 页面直接互连，绕过 `MainWindow`（`mainwindow.cpp:252-254` 三条双向边）。
- UI 状态多副本，不止一处：`AssistPage` 与 `SettingsPage` 各存 `m_refresh/m_mode/m_customCodeValue`（`pages.h:87-89`、`179-181`，由 `mainwindow_ipc.cpp:42,225` 手工同步）；**`ControlCenter` 的画质状态 `resolution/fps/bitrateKbps/videoCodec`（`controlcenter.h:24-27`）与 `SettingsPage` 的 `m_resolution/m_codec/m_fps/m_bitrate`（`pages.h:190-193`）是同一份业务状态的第二组副本**，靠 `qualitySaveRequested` → `settings.update` → 事件回灌同步。

## 6. 架构必要性审查

判断标准：这个边界是否挡住了真实的风险或成本，删掉会不会变差。

### 6.1 站得住的边界（按真实收益排序）

| 边界 | 真实收益 | 证据 |
|---|---|---|
| 凭据隔离：私钥/token 只在 net | host 与 UI 从不接触 Ed25519 seed 与 device_token，被控端即使被利用也拿不到身份 | `device/device.go` 只被 net 引用；host/ui 全仓无 `device.json` 读取 |
| 权限分层：网络无需系统授权，桌面授权在 host | Linux/macOS 上 portal/EIS 授权发生在 host（`unix_access.rs:26-64`），net 进程始终不碰桌面 | `unix_access.rs`、`wayland.rs` |
| 角色槽位是机器级单例 | `ipc/server.go:149-163` 按 role 计数（`hostControls`/`uiControls`），这是"多桌面会话 / 每会话一个 host"唯一可扩展的位置；进程合并会把这条路封死 | `server.go:149-184` |
| 调试与自测能力 | `--self-test`、`--dry-run-input`、`--check-permissions` 只在独立 host 进程上安全 | `main.rs:36-47` |
| host 与 net 的进程隔离 | host 崩了 net 还活着（可重连、可重建会话记录），net 崩了 host 继续重连等待。这层隔离**双向存在**，与 UI↔子进程的关系不同 | `daemon.rs:45-68`、`ipc/server.go` 角色计数 |
| core 用 C ABI 暴露 | Qt 不必理解 FFmpeg/D3D11，也不必链接 Rust 运行时 | `ui/include/nyadesk_core.h` |

### 6.2 被我初稿高估或论证错误的边界

- **"UI 与 net 分进程换来崩溃隔离"不成立**。Job Object 的语义是 `KILL_ON_JOB_CLOSE`（UI 死则子进程一起死），net 还有 `exitWhenUIAbsent` 2s 自杀（`daemon.go:122-141`）。**UI 崩溃 = 全线断**，这是有意的取舍（不留孤儿），不是隔离。分进程真正的收益是 6.1 里的凭据隔离、权限分层、角色槽位与调试能力。
- **"cdylib 是三个消费者共用的共享库"不成立**。host 用 rlib 静态链接；`nyadesk_core.dll` 只给 Qt。若不出 cdylib，Qt 仍可用静态库 + C ABI，所以这是打包选择，不是架构必要性。真正必要的是"C ABI 这一层"，不是 dll 这种打包形态。
- **"两条连接才不阻塞 GUI"论证错误**。开发者注释讲的是独立后台 IO 线程。单管道 + 后台读线程同样不阻塞 GUI。两条连接的真实收益是**帧上限 16 MiB 不污染控制面延迟**，以及媒体连接可以独立重连（媒体有退避重连、控制没有——这个不对称才是现状的真实形态）。

### 6.3 必要但实现方式有问题的边界

`net/mobile/engine.go`（1,158 行）是第二套编排。移动端没有 IPC，所以另建编排是必要的；但业务模型抄一遍而不是抽共享层，后果已经出现：

| 职责 | 桌面 | 移动 | 同构度（实测） |
|---|---|---|---|
| RPC 分发 | `rpc.go:35-48` 方法表 | `engine.go:523-713` 巨型 switch | 结构同构 |
| 网卡变化监听 | `cmd/nyadesk-net/daemon.go:158-196` | `engine.go:875-906` | **逐字复制**（连 `strings.HasPrefix(s,"127.")`、`slices.Sort`、5s ticker 都一样） |
| settings 补丁 | `settings.go` | `engine.go:1038-1135` | **仅 pairing/relay_token 半段逐字重复**；移动端仍缺 `prefer_physical_udp` 字段、缺 `Validate()`、缺 `routeChanged` 时重开 UDP/`ReplaceNetwork`、缺 `RefreshSTUN`（`relay_token` 已在工作区补上） |
| 配对维护接线 | `pairing.go` | `engine.go:828-873` | 库共用，接线重复 |
| 信令循环 | `signaling.go:20-131` | `engine.go:910-1015` | 同构 |

其他已发生的差异：移动端 `role==""` 时 `session.close`/`session.control` 会依次以 ui、host 身份重试（`engine.go:669-676,695-703`）；移动端用裸 `json.Unmarshal`（`engine.go:643,691`），允许大小写折叠与重复键，桌面用 `decodeRPCObject` 严格解码；移动端 `settings.update` 直接把 `next.Save` 的原始错误返回（`engine.go:1107-1111`），桌面特意把校验错误改写成固定字符串以避免回显用户输入（`settings.go:110-112` 的注释写着这一理由）。

### 6.4 收益可疑或应清理

| 项 | 判定 | 证据 |
|---|---|---|
| `net/cmd/net-cli/`（**1,055 行**，5 个文件） | 保留但应隔离：自测/mock 工具，不在产品路径；建议移出 `cmd/` 或加 build tag | `main.go`109 + `mock.go`339 + `ipc.go`178 + `connect.go`124 + `selftest.go`305 |
| `nyadesk_decoder_decode` + `nyadesk_decoded_frame_free` | 生产代码死 API | `ui/` 零调用 |
| 4 个 `core/src/*/mod.rs`（6-9 行） | **不是空壳**：四者都是"平台条件声明"，`capture`/`input` 另做 `pub use` 收敛公开面，`encode`/`decode` 用 `#[cfg(windows)] pub mod`。移除只能把 6-8 行搬进 `lib.rs`，**收益为零**（初稿判其为"纯 re-export 空壳、应删"是错的） | 逐文件读取 |
| `ui/src/remoteview_p.h`（27 行） | 可删：只有 `steadyNowUs`（与 `ipcwire.h:38-42` 重复）与 `codecLabel` | 同上 |
| `net/internal/config/pairing.go`（21 行） | 可并入 `config.go`：只做一次字符串→Duration 映射 | 同上 |

## 7. 安全审查

### 7.1 文档声称 vs 代码实际

| 声称（`docs/security.md`） | 代码证据 | 结论 | 差距 |
|---|---|---|---|
| 私钥只在 net 持有，文件受限 | `device.go:93,126`；`0700`/`0600` | **部分** | Unix 成立；**Windows 权限位无效且全仓无 ACL/DPAPI 调用**（`SetNamedSecurityInfo\|CryptProtectData` 零命中）（R13） |
| QUIC 指纹钉定、0-RTT 关闭 | `transport.go:147,157,161-190,200-307` | **成立** | 无 pin 时跳过设备指纹校验（`181-183`）；无 SNI 回退分支只要求"匹配任一 pending peer"，会话绑定依赖后续 `routeAuth`（R2/R3） |
| 明文 WS 仅 loopback 或显式开关 | `config.go:189-208` | **校验成立** | UI 可一键打开，无确认，且同时放开 `relay_url`（R9） |
| 中继端到端加密、单包 ≤4 KiB | `relay/packetconn.go:1-7,25,155-161` | **成立** | `WriteTo` 不校验上限，超限依赖服务端拒绝 |
| 本地 IPC 信任同用户，Linux 校验 UID | `endpoint_unix.go:42-63` | **不成立** | `SO_PEERCRED` 零命中；只有目录私有 + 属主，无对端校验（R1） |
| control=false 时不建输入流；撤销即停注入 | `forward.go:476`、`remote_control.rs:57-63` | **部分** | net 对撤销不回收权限（`control_revoked` 在 net 零命中），仍持续转发；host 是唯一防线（R11） |
| 不记录私钥/token/配对码/密码/候选列表 | 见 R8 | **部分不成立** | token 前 4 字符、HTTP 响应体 200 字节、完整候选 `IP:port`、`password_len`（Info 级）全进日志 |

### 7.2 风险清单

严重性按"当前默认配置下能否被实际利用"判定。

| 编号 | 严重性 | 类型 | 位置 | 问题 | 影响 | 修复 |
|---|---|---|---|---|---|---|
| **R1** | 中 | 鉴权绕过 | `ipc/router.go:120,162`、`endpoint_unix.go:42-63`、`broadcast.go:11,16`、`server.go:202-208` | IPC **角色由客户端自述**，Unix 无对端 UID 校验。媒体连接 `media.hello{role:"ui"}` 也走同一 handshake | 同用户任意进程可：`device.info` 一次拿走**当前有效配对码**（`rpc.go:196`），`settings.update` 改策略，批准/发起会话；挂一条 `media.hello{role:"ui"}` 即在 legit UI 已连接时收到**全部编码前视频帧**；经 `forward.go:104-118` 向远端注入输入 | ①Unix 补 `SO_PEERCRED`；Windows 用 `GetNamedPipeClientProcessId` + 镜像路径校验（host 侧已有可参照实现 `host/src/ipc.rs:108-173`）；②`hello` 加每安装随机 secret 的 HMAC 并绑定 role；③媒体连接要求与已认证控制连接同进程 |
| **R2** | 中 | 中间人 | `quicx/transport.go:181-183`、`signaling.go:228,246`、`pairing.go` | pin 只在 `pairing.join` 写入；无 pin 时跳过设备指纹；指纹送到了 UI 但 **UI 从不展示**（`grep -i fingerprint ui/` 零命中） | 首次接触只能依赖未认证的 `from_name`/`from_public_ip` 判断对方；已有 pin 变更时是硬失败且无"重新配对"入口 | ①审批弹窗展示指纹/短校验码并要求确认；②提供重置对端身份入口；③pin 变更改为告警 |
| **R3** | 中 | 中间人 / DoS | `signal/client.go:38-55`、`session/signaling.go:143-260` | offer/answer 的 `candidates`/`cert_fingerprint`/`from_name` **无设备签名**（全仓唯一 Ed25519 签名是注册 challenge） | 失陷 Worker 可替换未 pin 对端的指纹（MITM）、伪造展示名、灌 candidate、强制走中继。不能冒充指定 `device_id`（需约 2^45 的 SHA-256 原像） | ①offer/answer 加发送方签名并端到端校验；②candidate 数量/TTL 限流；③文档写明"可替换元数据与指纹，不能冒用 ID" |
| **R4** | 中 | DoS / 隐私 | `remote_control.rs:283-292`、`clipboard.rs:192-206,23-30` | 下行剪贴板**无频次限制、无去重**，每条起一个 `spawn_blocking` 打开剪贴板；`ClipboardSync` 默认开启 | 有控制权的对端可高频覆盖本机剪贴板（劫持粘贴流/密码管理器）并压阻塞池 | 令牌桶（≤2 次/秒）+ 队列满丢弃 + 默认关闭 |
| **R5** | 中 | DoS | `forward.go:104-118,614-625`、`remote_control.rs` | 只有 `mouse_move` 做 latest-wins，`key`/`mouse_button`/`wheel`/`key_text` 无限速（仅 256 键 pressed 上限） | 授权后高速灌事件 → 目标 CPU/注入后端饱和 | net 侧每会话速率上限 + host 侧令牌桶 + `key_text` 长度/频次限制 |
| **R6** | 低 | 供应链 | `scripts/dist.sh:74-81`、`ffmpeg-deps.sh:3,10-30`、`setup-toolchain.ps1:56-59,82,103` | 发行包 FFmpeg DLL 取自本机 kit 目录、无哈希校验；Python/get-pip 只校验大小 | 构建机被污染即进入官方包 | 固定版本 + SHA256 清单，CI 拉取并校验 |
| **R7** | **中高** | 越权 | 根因 `forward.go:545-556`；现象 `remote_control.rs:148-246` | `SendControl` 不看 `link.Permission.Control`；host 侧 **4 个 action 不校验控制权**：`quality`(148)、`screen`(184)、`list_monitors`(205)、`force_idr`(240)。同文件 `lock_on_disconnect`/`clipboard_sync`/`lock_screen`/`monitor_power`/`clipboard` 都校验。三个画面相关 arm 的实现体在 `#[cfg(windows)]` 内，非 Windows 为空操作。附带：`quality` 的 `bitrate_kbps` 被 `clamp(200,500_000)`（即最高 500 Mbps）、`codec` 可被对端强制切 HEVC，完全绕开会话策略上限 | **仅有 view 权限**的会话可以：切换被共享显示器（`next.screen=(idx as u8)%count`，`remote_control.rs:194-197`，非法索引静默取模不报错）把未打算共享的屏幕推给远端；把码率顶到 500 Mbps；持续强制 IDR（`force_idr` 无冷却，本地请求有 400ms 冷却而对端请求没有） | ①net 在 `SendControl` 前校验 `link.Permission.Control`（根因）；②host 给 4 个 action 补 `has_effective_control`；③`quality` 夹在策略上限内；④`force_idr` 加冷却与次数上限 |
| **R8** | 中 | 信息泄露 | `candidates.go:77-96`、`signal/client.go:140-152,243,293,517,559`、`relay/packetconn.go:113-120,166`、`quicx/session.go:144,226` | 日志含**完整候选 `IP:port`**（最多 8 条，4 处调用点）、`token` 前 4 字符、HTTP 错误响应前 200 字节、`password_len`（Info 级）；net 默认 `--log-level debug`（`main.go:36`），UI 又硬塞 debug 并**每行 flush 落盘**到 `%APPDATA%\NyaDesk\logs`（`debuglog.cpp:85-92,157-161,297-320`） | 违反 `docs/security.md` 的脱敏承诺；用户按 README 指引上传日志即外泄网络拓扑与凭据前缀 | 候选只记 `family/type` 计数；删 `token_prefix`/`password_len`；`body_prefix` 改记状态码；默认 info |
| **R9** | 低 | 降级 | `ui/src/settings_security.cpp:246-252`、`config.go:189-208` | `allow_insecure_http` 一个开关无确认、无"仅本次"、无 dev 门槛，且同时放开信令与中继明文 | 误开后 `device_token` 与跨源 `relay_token` 走明文 | 加输入确认 + 仅本次启动生效；或只在 dev 构建暴露 |
| **R10** | 中 | 爆破 | `session/signaling.go:102-108,166-168`、`config.go:166`、`lifecycle.rs:111,143-148` | 配对码常数时间比较，但**无失败计数/退避**，reject 带明确原因可作 oracle。必须与 `auto_accept` 组合才致命：无码的 offer 恒 `requiresApproval=true` | `auto_accept=true` 且码泄露时，6 位码 1e6 空间可在线爆破，命中即**无点击获得键鼠**（`AllowControl` 默认 true） | net 侧加失败计数与指数退避；失败原因合并；`auto_accept` 开启时强制密码 |
| **R11** | 低 | 纵深缺失 | `forward.go:545-556`、`ui/src/remoteviewwindow.cpp:632` | `control_revoked` 在 net 全仓零命中；host 在 `unix_access.rs:146` 发出，net 不回收 `Permission.Control` | 撤销后仍持续编码发送输入帧（浪费带宽/CPU），安全性全落 host 单点 | net 收到降级后清 `Permission.Control` 并停 `writeInputLoop`，同时广播给 UI |
| **R12** | 低 | 本地伪造（**仅 Qt 侧**） | `ui/src/localipc.cpp:36-42`、`processmanager.cpp:24-43` | **host 侧已实现**对端校验（`host/src/ipc.rs:50,108-173`）。缺的是 Qt 侧：无 `GetNamedPipeServerProcessId` 校验，且 `hasPrivateDirectory` 在 Windows 恒 `return true` | 同用户进程可先建同名管道冒充 net，接收 UI 的 `pairing.create`（拿到配对码）与 `session.connect` | Qt 侧照抄 host 的 `check_pipe_peer` |
| **R13** | 低 | 凭据存储 | `config.go:58-64,268-273`、`device.go:93`、`settings_security.cpp:32-35` | Windows 无显式 DACL；`device_token` 与跨源 `relay_token` 明文存 `settings.json`；UI 安全密码是**无盐单轮 SHA-256**（无 salt/迭代/KDF） | 目录 ACL 宽松时可读走 seed → 完全冒充设备；锁屏密码可被彩虹表反查 | Windows 显式 `SetNamedSecurityInfo`；token 入 DPAPI/Keychain；密码改 Argon2id/scrypt |
| **R14** | 低 | 依赖 | `net/go.mod:6-11`、`host/Cargo.toml`、`.github/workflows/`（仅 1 个 read-only 工作流） | 无依赖审计任务；`windows` crate 精确钉 `=0.101.0` 会锁死补丁 | 安全补丁无法自动进入 | 加 `govulncheck` + `cargo-audit`；放宽到 `0.101` |
| **R15** | 低 | 帧完整性 | `daemon.rs:149-169`、`media.rs:338` | `select!` 的取消安全性：任一分支先完成或 `timeout(IO_TIMEOUT)` 到期，`write_all(&packet.framed)` 可能停在 5B 头 + 30B 视频头 + Annex-B 的任意字节处 | net 侧按长度读帧会拿到"声明长度 ≠ 实际字节"的媒体帧；当前靠"之后立刻断连"掩盖 | 写帧改成不可取消的独立任务或先组完整缓冲再单次写；至少在超时路径显式 Close 而非重试 |

### 7.3 一个真会咬人的组合

`auto_accept=true` + 配对码被转发 + 剪贴板同步默认开启 + 无输入限速：拿到码的人在 TTL 内**无需被控端点任何按钮**即获得键鼠控制（`AllowControl: true` 默认），随后可持续覆盖剪贴板并灌事件。这条链不依赖 0day，只依赖默认配置与用户操作顺序。产品层没有防呆（例如 `auto_accept` 开启时强制要求密码），防呆全靠 README 里"不要把验证码发到公开聊天"这句话。

## 8. 代码工作预期性审查

检查"代码是否真的做了它看起来要做的事"。

| 检查项 | 结论 | 证据 |
|---|---|---|
| 版本号 6 处一致 | 一致（0.2.62） | 见 5.3 |
| 移动端与桌面端 RPC 语义一致 | **不一致** | 无 `stop_sharing`；`accept` 不走 `Approve`；不传 `RequestID`（`video_codecs` 已在工作区补上） |
| `resolution: "native"` | **已接上**（3840×2160） | `lifecycle.rs:233-236`、`remote_control.rs:160-163`（初稿判"未接上"是错的） |
| `net_feedback` → ABR 在 Linux/macOS | **未接上** | `daemon.rs:353-354`、`capture_worker.rs:166` 都在 `#[cfg(windows)]`；net 无条件发送 |
| `session.control` 的 `quality/screen/list_monitors/force_idr` 权限 | **缺失** | `remote_control.rs:148,184,205,240`（R7） |
| `SendControl` 的权限门 | **缺失** | `forward.go:545-556`（R7 根因） |
| UI 展示对端指纹 | **未实现** | `grep -i fingerprint ui/` 零命中 |
| 控制通道断线自愈 | **未实现**，且导致按钮永久忙碌 | `netclient.cpp:347-361`；`m_pending` 只在 `mainwindow_ipc.cpp:158` 清空，无 RPC 超时 |
| host panic 后自愈 | **未实现** | `processmanager.cpp:124-130,152-158` 只记日志 |
| Unix 上 UI 崩溃后子进程 | **无回收，且 host 无限重连 + 继续采集** | 无 Job Object；`daemon.rs:45-68` 500ms 无限重连；net 2s 后自杀（`daemon.go:122-141`） |
| `failures` 通道 | **无缺陷**（初稿判"可能永久挂起"是错的） | 容量 3 = 最大发送方数 3，每个 sender 只发一次即返回，三次发送都能进缓冲；接收方只收一次不影响已入缓冲的发送 |
| `e.transport`/`e.addr` 读写 | **不是现存竞态**（初稿判 data race 是错的） | 三处写全部在 `m.connected()` 之前、由同一 goroutine 完成；读方是它随后 `go` 出来的 worker，happens-before 成立。仅在"将来于建连后写这两个字段"时才成竞态 |
| `mouse_move` latest-wins 端到端 | 成立 | net `peer.go:70-92` + host `remote_control.rs:87-100` |
| 断线释放按键 | 成立 | net `forward.go:636-655`、host `lifecycle.rs:438-441` |
| 剪贴板回声抑制 | 成立 | `clipboard.rs:151-153` 乐观写 hash |
| DXGI 空唤醒过滤 | 成立（但**无光标处理**，光标变更帧被主动丢弃） | `capture/windows.rs:1124-1128`；全文件无 cursor shape/position 读取 |

## 9. 效率性审查

每帧路径成本：

| 环节 | 成本 | 判定 |
|---|---|---|
| DXGI 采集 | 零拷贝 GPU 纹理（3 槽 ring）；**全忙时强制复用当前槽**（`pick_free_slot` 在 `capture/windows.rs:812-823`），覆盖在途纹理 | 可接受，应有告警 |
| 色彩转换 | GPU VideoProcessor 优先，CPU 分带线程池回退 | 合理 |
| 编码输出 → IPC 帧 | **整帧再复制一次**：`media.rs:90` `framed.extend_from_slice(&unit.annex_b)` | 可用 vectored write 消掉 |
| IPC 写 | `write_all` 一次整帧 | 合理，但见 R15（半帧风险） |
| net 转发 | 视频帧按引用投递，队列满即丢 | 合理 |
| WS 中继 | 单包 ≤4 KiB，队列 256 满即丢 | 合理 |
| UI 收包 | **一次** `QByteArray` 分配（`mediareader.cpp:52-63`，注释 "One allocation"），随后移动 | 合理（初稿写"两次"是错的） |
| UI 渲染 | CPU 双 PBO ping-pong + orphan；GPU WGL interop 默认关闭 | 合理，默认关有明确崩溃理由 |

结构性问题：

1. **`signal/client.go` 为日志字节数把整条消息再序列化一次**（`json.Marshal` 在 417、738 两处），其中 738 在**每个入站消息**上执行。信令洪峰时是双倍 CPU。
2. **候选地址全量格式化进日志**：`candidates.go:77-96` 每次候选交换都拼最多 8 条完整 `type/family=IP:port`，4 处调用点，info 级别也产出。
3. **`ProcessManager::start` 在 GUI 线程 `waitForStarted(1500)`**（`processmanager.cpp:167,174`，唯一调用点是 `onDaemonConnectFailed`，槽为直连），最坏约 3s 界面冻结。
4. **`media.rs:125-133` 在 async 上下文用 `std::sync::Mutex + Condvar`**，`capture.rs:665-673` 的 50ms 等待占住 blocking 线程；锁粒度覆盖整条队列。
5. **丢帧三层的正反馈**（见 2.2）：这比任何"少一次拷贝"更能解释"拥塞下码率越调越低、画面反而更卡"。
6. **Unix 采集无 ABR、fps 硬压 30、X11 固定 33ms**：功能缺口而非效率问题。
7. **UI 的 12s 兜底线程**（`mainwindow_ipc.cpp:330-337`）是卡死解药，不是延迟来源；`qApp->quit()` 在其后立即发起。

内存：`Queue` 每帧新分配 `Vec`（上限 3，不致命）；core 侧池化到位（`acquire/release_frame_buffer`、`ScratchPool`、GPU ring 3 槽 + staging 2 槽）；UI 侧 `shared_ptr` 交接、无池化，32 帧上限时最多 32 帧在途。

## 10. 反耦合审查

**结论：跨进程耦合良好，跨语言契约耦合差，同进程内状态耦合差。**

做得好的：无循环依赖（Go 包、Rust 模块、Qt 头文件三层都查过）；Qt 完全不碰 TLS/QUIC/证书（`ui/` 下无 SSL 相关引用）；Go 不依赖 Qt 类型；`ipc/codec.go` 是唯一 5 字节帧头实现；core 是唯一编解码实现。

做得差的（按危害排序）：

1. **契约无真源**：散文文档 + 4 份手写 envelope + 已发生 5 处漂移。这是唯一会持续产生新 bug 的架构债。修法不是"更认真同步文档"，而是从 `protocol.md` 派生机器可读 schema，生成三端 envelope + 方法名常量 + 帧头偏移。**最具体的代价**：host 的 `Response` 缺 `result` 字段，serde 静默丢弃，将来需要 result 时不会编译报错。
2. **权限逻辑在两处独立实现**（net `manager.go:342-361`、host `session.rs:109-122`），平台行为还不同（Windows fail-open、Unix fail-closed）。应指定 host 为唯一权威。
3. **版本号/默认值/枚举多点同步**（5.3）。
4. **`impl Host` 散在 5 文件、`impl ActiveSession` 在 `capture_worker.rs`**。
5. **UI 状态三组副本**：`AssistPage`↔`SettingsPage`（认证策略）、`ControlCenter`↔`SettingsPage`（画质），靠手工信号同步。

## 11. 反过度拆分审查

判据：拆分是否降低单文件认知负荷，还是只把同一个类摊到多文件。

| 组 | 类总量 | 拆分性质 | 判定 |
|---|---|---|---|
| `mainwindow.cpp`(690)+`_ipc`(342)+`_session`(297)+`mainwindow.h`(147) | `MainWindow` 1,476 行 / **48 个数据成员** / 约 40 私有方法 | 按流程切，不是按职责 | **过度拆分**。`mainwindow.cpp` 同时含侧栏装配、托盘、客户端锁、审批弹窗、日志；`m_net`/`m_assist`/`m_quitting`/`m_pending` 四个成员各被 3-4 个 TU 读写。应拆成 `ProcessController`/`SessionCoordinator`/`TrayController`/`ClientLockView` 四个类。 |
| `remoteview.cpp`(300)+`_decode`(254)+`_render`(655)+`_input`(614)+`_p.h`(27)+`.h`(290) | `RemoteView` 2,140 行 / **≥89 成员** | decode/render/input 是真边界；但生产者（decode 队列）与消费者（`paintGL`）共享 `m_pendingFrame`/`m_activeFrame` | **基本合理**。`_render` 里混入截图文件 IO（`631-655`）与 HUD 文案；`_p.h` 应删。 |
| `settingspage.cpp`(227)+`_general`(273)+`_network`(209)+`_security`(451) | `SettingsPage` 1,160 行 | 按 Tab 切，成员几乎单归属 | **比 `mainwindow_*` 好，但不算"合理"**：跨页状态仍双份（`m_lockPwdBtn` 跨 2 文件；画质状态与 `ControlCenter` 重复）。 |
| `host/src/daemon/`（9 文件，非测试 6） | `Host` 2,302 行 | 按消息种类切，全部改同一批字段 | **过度拆分**。`lifecycle.rs` 599 行仍同时承载建立/审批/关闭 + 测试；`ActiveSession` 的 impl 漂到 `capture_worker.rs:138`。 |
| `net/internal/session/`（8 文件 2,247 行，非测试） | `Manager` 单类型（`manager.go` 447 行） | signaling/host/controller/candidates/dial/state 边界清晰 | **基本合理，但不是"最好"**：`forward.go` 651 行混了 5 类职责（TLS 版本名、输入解析、三类写入循环、net_feedback、拆除与按键释放、控制透传）。`dial.go`(176)/`candidates.go`(132)/`state.go`(48) 偏薄。 |
| `core` 的 4 个 `mod.rs` | 6-9 行 | 四者同构，都是平台条件声明 | **保留**。移除收益为零（初稿判 encode/decode 为空壳是错的）。 |
| <80 行独立文件 | `config/pairing.go` 21、`screenshot_path.h` 16、`switchbutton.h` 16、`localipc.h` 11、`icons.h` 12、`remoteview_p.h` 27、`state.go` 48、`contracts.go` 46 | 混合 | 值得保留：`ipcwire.h`（帧协议唯一落点）、`localipc.*`（路径规则 UI 落点，有测试）、`contracts.go`。值得合并：`pairing.go`、`remoteview_p.h`、`switchbutton.*`。 |

**大盘判断**：`ui/` 与 `host/` 是"文件数增长快于抽象增长"——两个 1,500-2,300 行的类被切成 3-9 个文件，读者仍需跨文件拼装状态机。`net/` 拆分质量最好（文件边界≈职责边界），但 `forward.go` 是例外。`core/` 边界最清晰，问题在单文件过大（`capture/windows.rs` 1,615 行含 9 类职责、`decode/ffmpeg.rs` 1,832 行含 5 类职责）。

## 12. 整改优先级

**P0（默认配置下可造成实际越权/泄露/帧损坏）**

1. R7：net `SendControl` 加权限门（根因）+ host 4 个 action 补 `has_effective_control` + `quality` 夹在策略上限 + `force_idr` 加冷却。
2. R1：Unix 补 `SO_PEERCRED`；`hello` 加安装级 secret 的 HMAC；`device.info` 停止明文回传当前配对码。
3. R8：日志去 `token_prefix`/`password_len`/完整候选/响应体，默认 info。
4. R4/R5：下行剪贴板与输入事件令牌桶。
5. R10：配对码失败计数与退避；`auto_accept` 开启时强制密码。
6. R15：半帧风险——写帧改为不可取消或超时显式 Close。

**P1（结构债，决定后续迭代速度）**

7. 从 `protocol.md` 生成三端 envelope + 方法名常量 + 帧头偏移（消除 5.1/5.2）。
8. 抽出 `net/internal/rpc` 共享层，消掉 `mobile/engine.go` 的第二套编排。
9. 指定 host 为权限唯一权威，net 只做策略下发。
10. 版本号与默认值单一源化。
11. Qt 侧补 `check_pipe_peer`（参照 `host/src/ipc.rs:108-173`）。

**P2（可读性与资源）**

12. 拆 `MainWindow` 为 4 个类；删 `remoteview_p.h`；合并 `config/pairing.go`。
13. 消掉 `media.rs:90` 的整帧拷贝；消掉 `signal/client.go` 的两处重复序列化。
14. Windows 补显式 DACL；`device_token` 入 DPAPI；密码改 KDF。
15. 补 `govulncheck` + `cargo-audit`；FFmpeg 固定版本与哈希。

## 13. 独立复核记录（本报告的真实产物）

初稿写完后，两个独立上下文的只读审核代理在**不采信本报告任何表述**的前提下逐条回代码核对。它们的产出是**推翻清单**，不是确认。以下是原始推翻项、我的复核动作与最终处置。

### 13.1 被推翻且我确认必须删除的定论

| 初稿结论 | 推翻依据 | 我的复核 | 处置 |
|---|---|---|---|
| "`failures` 通道容量 3 与接收次数不匹配 → 关闭路径可能永久挂起" | 容量 3 = 最大发送方 3（`446` + `470/481` + 条件 `477/505`），每个 goroutine 只发一次即返回，三次发送全部能进缓冲；接收方只收一次不影响已入缓冲的发送 | 亲自读完 `forward.go:275-312` 与 `318-507`：确认。我初稿同时写了"最多 3 个 sender"与"另两个永久阻塞"，算术自相矛盾 | **整条删除**，P0 第 6 项同步删除，改记为"无缺陷" |
| "`e.transport`/`e.addr` 无锁读构成 Go data race，`-race` 可复现" | 三处写全部在 `m.connected()` 之前由同一 goroutine 完成；读方是它随后 `go` 出来的 worker，goroutine 创建建立 happens-before | 亲自核对写点 `manager.go:437`、`host.go:155-157`、`controller.go:223-225` 与读点时序：确认不是现存竞态 | **降级**为"设计脆弱点"：仅当将来在建连后写这两个字段才成竞态 |
| "`resolution: native` 在 host 落到默认 1920×1200，语义未接上" | `lifecycle.rs:233-236` 与 `remote_control.rs:160-163` 都有独立 `native` 分支映射到 3840×2160；`_ => (1920,1200)` 只接 `auto`/未知 | 亲自 `sed` 两段代码：确认。我初稿引用的行号区间正好是 `1080p/720p/540p` 三个分支，不含 `native` | **整条删除**，8 节对应行改为"已接上" |
| "`enable_relay` vs `relay_enabled` 同义字段两种命名" | `relay_enabled` 只出现在 `m.log.Info(...)` 的 kv 列表，不在任何 wire payload | 亲自 grep：确认只在日志键出现 | **删除**该条漂移 |
| "UI 收包 2 次额外拷贝" | `mediareader.cpp:52-63` 只有一次 `QByteArray(payload, size)`，注释明写 "One allocation"，随后是 move | 亲自读该函数：确认一次 | **改为一次**；我初稿 §2.4 写"一次"、§9.1 写"两次"，自相矛盾 |
| "4 个 `mod.rs` 中 encode/decode 是纯 re-export 空壳、应删" | 四者同构，都含 `#[cfg(windows)]` 平台条件声明；`capture`/`input` 另做 `pub use`，`encode`/`decode` 用 `pub mod` | 亲自 `cat` 四个文件：确认 | **改为"保留，移除收益为零"** |
| "R12 客户端连管道时不校验服务端进程（待修）" | `host/src/ipc.rs:50` 调 `check_pipe_peer`，`108-173` 是 `GetNamedPipeServerProcessId`+`EqualSid` 完整实现 | 亲自 grep 并读实现：确认。我初稿把"已实现的功能"列进了待修项 | **改为"host 已实现，仅 Qt 侧缺失"** |
| "UI 与 net 分进程换来崩溃隔离（UI 崩溃不断线）" | Job Object 是 `KILL_ON_JOB_CLOSE`（UI 死则子进程一起死）；net 还有 `exitWhenUIAbsent` 2s 自杀 | 亲自读 `processmanager.cpp:24-43` 与 `daemon.go:122-141`：确认 | **重写 6.1**：真实收益改为凭据隔离/权限分层/角色槽位/调试能力 |
| "cdylib 是三个消费者共用的共享库" | host 用 rlib 静态链接；dll 只给 Qt | 亲自读 `host/Cargo.toml` 与 `core/Cargo.toml:8`：确认 | **修正为**"必要的是 C ABI 这层，不是 dll 形态" |
| "两条连接才不阻塞 GUI（开发者注释为证）" | 注释原文讲的是独立后台 IO 线程，不是连接数 | 亲自读 `netclient.h:19-23`：确认 | **修正为**"真实收益是 16 MiB 帧不污染控制面 + 媒体可独立重连" |
| "编码器 VUI 硬编码 BT.601（三条后端）" | `VuiConfig::bt601()` 只在 `open_software()`；FFmpeg 硬编按真实色彩空间设置（`ffmpeg_hw.rs:849-852`），NVENC 不写 | 亲自核对三处：确认 | **限定为"仅 OpenH264 软编路径"** |
| "`12s` 兜底线程是托盘退出卡住的结构性原因" | 它是超时自毁兜底，`qApp->quit()` 在其后立即发起 | 亲自读 `mainwindow_ipc.cpp:330-337`：确认因果倒置 | **改写为"卡死解药"** |

### 13.2 被推翻但我复核后不完全采纳的

- 审核代理 B 称「`settings_*` 拆分应降级、`session` 包"最好"评价过宽」——我**采纳方向、不采纳"同样差"的结论**：两者确实仍有跨页状态副本与 `forward.go` 混杂，但文件边界与职责边界基本重合，仍优于 `mainwindow_*` 与 `host/daemon/`。11 节已按此改写。
- 审核代理 A 称「`R7` 应包含 `force_idr` 共 4 处」——我**采纳并升级严重性**，因为 `force_idr` 对仅有 view 权限的对端开放且无冷却，危害比 `list_monitors` 更直接（见 R7）。
- 两个代理对「`host` 与 `net` 分进程收益」给出相反权重（"收益有限"vs"有真实价值"）——我按 6.1/6.2 分开写：真实收益存在但不是我初稿列的那几条。

### 13.3 数字纠错（已全部并入正文）

| 项 | 初稿 | 实测 |
|---|---|---|
| `core/src` 文件数 / 行数 | 20 / 8,748 | **15 / 8,547** |
| `net/mobile/engine.go` | 1,140 | **1,158** |
| `net/cmd/net-cli` | 632 | **1,055** |
| 版本号字符串处数 | 9 | 8 处字符串 + `app.rc` 四元组（6 个文件） |
| `RemoteView` 成员数 | ~80 | **≥89** |
| `Manager` 体量 | 2,247（含测试） | `manager.go` **447**；2,247 是包内 8 个非测试文件合计 |
| `media.rs` 整帧复制行 | `:99`（空行） | **`:90`** |
| `signal/client.go` 双序列化 | `:423,744` | **`:417,738`** |
| `host/src/main.rs` fps parser | `:29` | **`:26`**（`:29` 是 bitrate） |
| `protocol.md` `session.incoming` 行 | `:92` | **`:93`** |
| `device.info` 未列字段 | 6 | **5** |

### 13.4 复核对"初稿方法论"的判定

两个代理都明确指出：初稿第 13 节预先写下的"复核未发现被推翻的核心定论"是不可信的——因为初稿在那个位置给出的四条"成立"结论里，有三条恰恰是最容易被 grep 证伪的（空行行号、日志键当 wire 字段、match 分支读错行）。这个批评成立，本节的记录就是按"先被推翻、再复核、再处置"的真实顺序重写的。**审查报告本身也需要被审查**，这是本轮最值得记录的一条方法论结论。

## 14. 未验证清单

1. `NyaDesk_SERVER`（Worker + Durable Objects）全部实现：`publicKeyIdentity` 与 `device.go:42-45` 是否逐位一致、challenge 一次性与 TTL、配对码限流 10/分钟与 30/分钟、`/v1/ws` 与 `/v1/relay` 的 `session_id`/`peer`/`role` 授权、CORS。
2. 任何运行时行为：未编译、未跑 `go test`/`cargo test`/`make e2e`、未用 `-race` 复现任何并发问题。
3. Windows `winio.ListenPipe` 同名多实例是否互斥；同 profile 起两个 net 的实际表现。
4. 移动端 UI（Android/iOS 桥接、Kotlin/Swift）与 `capi` 的真实调用方。
5. 依赖 CVE 状态：未联网比对 advisory，不声称存在或不存在已知漏洞。
6. 真机网络行为：TLS 版本协商、0-RTT 拒绝、打洞成功率、中继限速效果。
7. `dist/` 既有产物、安装包签名（`nyadesk.iss` 未见签名步骤）、Qt 插件来源校验、`.deb` 的 postinst。
8. `capture/windows.rs` 的 DXGI 重开重试与 HDR 路径、`decode/ffmpeg.rs` 的 interop blitter 逐行正确性。