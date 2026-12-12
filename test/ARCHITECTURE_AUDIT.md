# NyaDesk 架构审计报告

审计日期：2026-12-13。基线：0.2.91+38 工作区。原审计为静态抽查；本次另核对了桌面启动日志和测试记录。行数含注释和空行。

**验证范围**：Go 全套测试、Flutter 静态分析及测试（39 通过、2 跳过）、Rust 测试（80 通过、2 忽略）、服务端类型检查及本地中继验证和吞吐脚本通过。Windows 安装器版本为 0.2.91.0；最终 ZIP 解压后窗口响应正常，网络组件哈希与构建产物一致。未执行安装器安装。未验证 Android 实机或 4K 实际输出。

**启动基线**：从 shell start 到 signaling ready，02:06 样本耗时 6.63 秒（首次拨号失败 4.38 秒、等待 0.30 秒、再次拨号成功 1.70 秒），02:07 样本首次成功，共 2.10 秒。两者都是优化前记录，不代表提速幅度。参见[重试循环](../apps/network/internal/signal/client.go#L509)和[握手](../apps/network/internal/signal/client.go#L566)。

**结论：保留现有分层，优先处理移动端引擎职责集中、跨端命令重复和 IPC 取消语义。** 主要维护成本来自上层同时协调多个模块，而非底层缺少模块。

## 1. 前后端分离：桌面端有明确的进程边界

以查询设备信息为例，[Flutter 状态层](../apps/desktop/flutter/lib/app/app_state.dart#L217) 发出 device.info 请求，经[本地管道](../apps/desktop/flutter/lib/ipc/pipe.dart#L111)进入 [Go IPC 路由](../apps/network/internal/ipc/router.go#L252)，由[桌面 RPC 表](../apps/network/cmd/nyadesk-net/rpc.go#L35)映射到设备处理函数。界面不必直接实现网络传输。移动端则通过引擎接口调用业务，不能据此推断它与桌面端采用相同的进程模型。

前端内部还有耦合：[AppState](../apps/desktop/flutter/lib/app/app_state.dart#L143) 同时协调后台启动、刷新、配对、会话操作及事件分发；[设置页](../apps/desktop/flutter/lib/pages/settings_page.dart#L158) 同时处理后台设置、本地偏好保存和配对模式切换。建议把连接管理和业务流程移出页面，保留展示状态及用户交互。

## 2. 业务模块化：底层分工明确，上层编排集中

- **Go**：[引擎依赖](../apps/network/mobile/engine.go#L27)显示设备、配对、打洞、QUIC、会话和信令已有独立包。修改公共命令时仍需对照桌面和移动两处入口。
- **云端**：[HTTP 路由表](../apps/server/src/http/router.ts#L9)将设备、配对和连接请求交给独立处理函数。设备在线状态、中继与配对也分别维护。抽查未发现明显的全能文件。
- **Rust**：采集、格式转换、编码和解码按技术职责拆分，但主机端仍在同一文件协调网络反馈和编码循环。
- **Android**：[宿主会话管理器](../apps/android/app/src/main/java/com/nyadesk/android/host/DefaultHostSessionManager.kt#L235)集中处理观察订阅、会话状态、权限和网络反馈。后续扩展时应区分会话状态转换与平台操作。

## 3. 中间路由层：有统一分发和错误处理，超时依赖业务配合

| 入口 | 已确认的机制 | 维护影响 |
| --- | --- | --- |
| [云端 HTTP](../apps/server/src/http/router.ts#L20) | 路径和方法分别处理，返回 404、405；捕获异步处理异常并返回 500 | 路由职责清晰，可继续复用 |
| [桌面 IPC](../apps/network/internal/ipc/router.go#L100) | 帧检查、握手、请求解析、按 ID 回复；RPC 表集中登记方法和调用角色 | 通信协议与业务分发分开维护 |
| [移动端 Call](../apps/network/mobile/engine.go#L635) | 通过独立 switch 分发设备、配对、会话等命令 | 公共命令的参数和错误映射可能随版本演进而不同，尚未证实行为差异 |

**15 秒不是强制返回上限。** [读取循环](../apps/network/internal/ipc/router.go#L90)同步调用路由；[routeCall](../apps/network/internal/ipc/router.go#L256)创建带截止时间的上下文，等待处理函数返回后才检查超时。如果处理函数未响应取消，同一连接的后续请求可能等待更久。这是静态推断，不是已复现的卡顿。

## 4. God File：按职责和依赖判断，不以行数定性

| 文件 | 行数 | 判断与依据 |
| --- | ---: | --- |
| [移动端 Engine](../apps/network/mobile/engine.go#L248) | 1,393 | 明确的 God File。启动关闭、网络切换、媒体发送、命令分发和回调调度都随同一引擎演进 |
| [Rust 主机采集](../apps/core/host/src/capture.rs#L62) | 1,470 | 强候选。网络反馈、采集线程、编码循环和自检有不同的修改原因 |
| [Android 宿主会话管理器](../apps/android/app/src/main/java/com/nyadesk/android/host/DefaultHostSessionManager.kt#L366) | 751 | 多类会话事件及平台操作集中，需关注状态归属 |
| [Flutter AppState](../apps/desktop/flutter/lib/app/app_state.dart#L255) | 430 | 虽然较短，仍跨连接、配对和会话三个领域 |
| [FFmpeg 解码实现](../apps/core/core/src/decode/ffmpeg.rs) | 1,832 | 文件最长，但仅凭规模不足以判定职责失控 |

## 5. 改进顺序与回归检查

**0.2.91 已改动与验证边界**

- 桌面输入修正按键释放、失焦清理和小幅滚轮累计，视频解码移出 UI 路径；断连时清理旧帧和统计，信令状态与本地 IPC 分开显示。回归见 [输入](../apps/desktop/flutter/test/session_input_test.dart)、[视频](../apps/desktop/flutter/test/video_pipeline_test.dart)和[会话](../apps/desktop/flutter/test/session_state_test.dart)。
- [客户端](../apps/network/internal/relay/batch.go#L13)与[服务端](../apps/server/src/relay/batch.ts#L3)协商批量中继，未协商时继续逐包发送。服务端部署不属于本地验证。
- [首次 HTTPS 拨号](../apps/network/internal/signal/client.go#L575)在已有注册信息时将 TLS 超时从 4 秒调整为 2.5 秒，重试仍用原预算。慢但能成功的握手可能因此多重试一次。最终 ZIP 独立复测：02:33:50.749 启动，首次拨号约 2.92 秒后失败，重试后于 02:33:58.426 就绪，共 7.68 秒。确认可恢复，但比此前重试样本慢约 1.05 秒，不能认定整体提速。

以下为后续建议，不能从上述测试推断架构重构已经完成。

| 优先级 | 改动 | 如何验证 |
| --- | --- | --- |
| P1 | 明确 IPC 处理函数的取消约定 | 分别模拟响应取消、延迟返回和连接关闭，记录调用结束时间及后续请求等待时间 |
| P1 | 为两端公共命令建立契约，平台特有命令单独列出 | 用同一组设备查询、配对和会话用例比较参数、响应和错误映射 |
| P1 | 保留 Engine 对外接口，分离命令处理、媒体回调与生命周期，明确各自拥有的状态 | 验证重复启动关闭、网络切换及关闭后的回调行为 |
| P2 | 分离 Flutter 连接管理与会话状态；先从 Rust 采集流程提取反馈计算 | 验证重连后状态刷新；对比相同输入的反馈结果、帧率和编码延迟 |
| P3 | 按交互流程拆分设置页 | 分别验证本地偏好保存和后台设置更新失败时的界面表现 |
