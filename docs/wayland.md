# Linux Wayland 支持

Wayland 的屏幕采集与输入注入都必须经过 xdg-desktop-portal 授权，且采集与输入是**两项独立能力**。
NyaDesk 的规则：采集成功但输入授权失败时进入**仅观看**，不静默降级到特权方案。

## 1. 采集：ScreenCast portal

1. `ashpd::desktop::screencast::Screencast::new()`
2. `create_session()` 持有会话直到采集结束
3. `select_sources()`：按后端支持的 `AvailableSourceTypes`/`AvailableCursorModes` 选择显示器或窗口
4. `start()` 返回 `Streams`（v6 后端优先用 `pipewire_serial()`，否则 node id）
5. `open_pipe_wire_remote()` 取得受限的 PipeWire fd
6. `ContextBox::connect_fd` + `StreamBox`，在 `param_changed` 解析 `VideoInfoRaw`，
   `process` 中 `dequeue_buffer()` 取帧

依赖：`libpipewire-0.3-dev`、`pkg-config`、SPA 头文件；运行期需要用户的图形会话、
PipeWire 与匹配桌面的 portal 后端。

## 2. 输入：RemoteDesktop portal / EIS

需要控制时，用**同一个 RemoteDesktop 会话**：

1. `RemoteDesktop::create_session()`
2. `select_devices()`（键盘/指针）
3. 在同一 session 上调用 `ScreenCast::select_sources()`（视频源）
4. 只调用一次 `RemoteDesktop::start()`
5. `connect_to_eis()` 取得 EIS fd（RemoteDesktop v2 每会话只能调用一次）
6. `reis` 握手为 sender、绑定 seat 能力、等待 device resumed，再发送输入与 frame

后端差异（2026-12 核对）：

| 桌面 | ScreenCast | RemoteDesktop | 备注 |
|---|---|---|---|
| GNOME 51 | v5 | v2 | 输入由 Mutter 处理 |
| KDE Plasma（上游） | v6 | — | 输入经 KWin EIS |

不要在 EIS 建立后混用旧的 `Notify*` 方法。高 DPI/分数缩放下，视频像素坐标与逻辑坐标不同，
输入坐标必须按流的逻辑坐标映射。

## 3. uinput 回退

`evdev` + `/dev/uinput` 只适用于明确管理的专用机：

- 需要 udev 规则只对专用服务组授予 `0660`，不影响普通桌面客户端
- 默认安装不创建全局可写的 `/dev/uinput`
- 用户拒绝 portal 授权后**不得**自动切换到 uinput
- 会话结束/设备销毁要显式清理

## 4. 已知限制

- 锁屏后授权会话可能失效，需重新授权
- 部分合成器（sway/wlroots）portal 实现不完整，可能只支持采集或完全不支持
- 绝对指针映射依赖 portal 返回的流几何信息
- 首版只承诺经过实测的发行版 + 桌面组合，其他组合按可用能力降级并提示
