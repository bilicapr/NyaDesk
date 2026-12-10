# Linux / macOS 桌面开发与验证

Linux / macOS 提供主控和被控的开发预览。Qt 桌面程序通过本机 IPC 连接 Go 网络进程和 Rust 被控进程。Unix 使用 OpenH264 软件编解码。Ubuntu 24.04 x64 可使用 `.deb` 安装，macOS 可从源码构建。[Linux 安装说明](../../../README.md#安装-linux-客户端ubuntu-2404-x64)

## 从源码构建

需要 Go（见 [`net/go.mod`](../net/go.mod)）、稳定版 Rust、CMake 3.24+、C++20 编译器、Ninja，以及 Qt 6 的 Widgets、Network、OpenGL / OpenGLWidgets、Svg、LinguistTools。

- Debian / Ubuntu 安装 `build-essential cmake ninja-build nasm pkg-config libgl-dev libegl-dev qt6-base-dev libqt6opengl6-dev qt6-tools-dev qt6-svg-dev libpipewire-0.3-dev libclang-dev`。运行隔离 X11 测试时另需 `xvfb xauth`。
- macOS 使用完整版 Xcode 26 或更新版本。ScreenCaptureKit 的 Swift 依赖需要 macOS 26 SDK，可运行 `xcrun --sdk macosx --show-sdk-version` 核对当前选择的 SDK。Homebrew 可安装 `qtbase qtsvg qttools ninja cmake`。将各个 Qt 组件的安装前缀加入 CMake 搜索路径。

  ```sh
  export CMAKE_PREFIX_PATH="$(brew --prefix qtbase)"
  export QT_ADDITIONAL_PACKAGES_PREFIX_PATH="$(brew --prefix qtsvg):$(brew --prefix qttools)"
  ```

  本流程生成本机架构的开发程序。

在仓库根目录执行：

```sh
(cd net && go build -o ../target/release/nyadesk-net ./cmd/nyadesk-net)
cargo build --locked --release -p nyadesk-host
cmake -S . -B build-unix -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DNYADESK_NET_EXECUTABLE="$PWD/target/release/nyadesk-net"
cmake --build build-unix --parallel
ctest --test-dir build-unix --output-on-failure
NYADESK_BIN_DIR="$PWD/target/release" ./build-unix/ui/nyadesk
```

Qt 构建使用 `build-unix/cargo/` 中的 Rust 媒体核心，开发运行时请保留构建树。`NYADESK_BIN_DIR` 指向同时包含 `nyadesk-net` 和 `nyadesk-host` 的目录，Qt 会自动启动找到的两个辅助进程。如果同 profile 的网络进程已在运行，Qt 会复用它，此时被控端也需有同 profile 的 `nyadesk-host`。缺少被控进程时仍可发起远程协助。

## 被控端授权

在被控机登录的图形会话中启动 NyaDesk。收到邀请后，本机先选择 **同意** 或 **仅观看**，再完成桌面系统要求的授权。可以在同一图形会话中运行 `target/release/nyadesk-host --check-permissions` 查询当前权限和后端能力。该命令只查询状态。

- **macOS** 使用 ScreenCaptureKit 共享主显示器，需在 **系统设置 → 隐私与安全性** 中授予屏幕录制权限。键鼠控制还需辅助功能权限。系统要求重新打开程序时，退出并重启开发程序及辅助进程。仅有屏幕权限时可观看，撤销辅助功能权限后会话也会降为仅观看。屏幕共享权限结束时会断开。
- **Linux X11** 使用当前用户的本地 `DISPLAY`。读取屏幕需能连接该 X server，键鼠控制取决于 XTEST 扩展。窗口系统不提供独立的共享选择器，当前共享所连接 X screen 的根窗口。
- **Linux Wayland** 需要用户会话中的 PipeWire、`xdg-desktop-portal` 及匹配当前桌面的 portal 后端。每次会话在系统选择器中选择一个显示器。仅观看使用 ScreenCast，键鼠控制还需 RemoteDesktop 授予键盘和指针。控制能力不可用时可仅观看。拒绝系统共享会结束本次请求，从桌面停止共享会断开会话。[实现和限制](wayland.md)

## 回归范围

- Unix CI 在 Linux / macOS 的原生 runner 上构建 Qt 和 Rust，运行 Go/Rust 测试，并启动一个隔离的 `--no-signal` Go 守护进程检查 Qt 对控制和媒体端点的握手。Linux 另用 Xvfb 测试采集、输入、审批和释放按键。[Unix CI](../.github/workflows/unix-desktop.yml)
- `cd net && go run ./cmd/net-cli selftest` 使用模拟信令和两个本机守护进程验证配对、QUIC、媒体及输入消息，不调用真实桌面采集或注入。
- Unix 端点规则见[本地 IPC 协议](../proto/protocol.md#2-本地-ipc)。未设置 `XDG_RUNTIME_DIR` 或路径过长时，两条连接都使用同一用户的短路径。升级旧开发构建后请一并重启 Qt UI、Go 守护进程和手动运行的 Rust IPC 客户端。

## 后续验收顺序

1. 在 macOS 和 Linux X11 / Wayland 实机上分别验证主控与被控，覆盖首次授权、拒绝、仅观看、控制、停止共享及会话重连。
2. 检查分数缩放、组合键、指针定位、桌面锁定和撤权后的按键状态。记录 macOS 版本或 Linux 发行版、桌面与 portal 后端版本。
3. 扩展 Linux 包的验证范围，并在 macOS 验证签名、公证、权限请求和升级体验。
