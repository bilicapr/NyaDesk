# Linux / macOS 桌面开发与验证

本阶段的范围是 **控制端开发构建**：Qt 桌面程序、Go 网络进程、Rust 媒体核心和双通道本机 IPC。Unix 使用现有的 OpenH264 软件解码，不依赖 Windows 的 FFmpeg、DXGI 或 WGL。桌面 UI 在 Unix 不启动尚无采集/输入后端的 `nyadesk-host`；没有本地被控进程时，网络进程会明确拒绝远程协助请求，不弹出无法完成的审批。

正式分发仍仅有 Windows x64。Unix 构建不是被控端，也不等于已验证真实桌面上的视频、输入或系统权限行为。WSL 或 CI 的验证不代替桌面实机测试。

## 从源码构建

需要 Go（见 [`net/go.mod`](../net/go.mod)）、稳定版 Rust、CMake 3.24+、C++20 编译器、Ninja，以及 Qt 6 的 Widgets、Network、OpenGL / OpenGLWidgets、Svg、LinguistTools。

- Debian / Ubuntu：安装 `build-essential cmake ninja-build nasm libgl-dev libegl-dev qt6-base-dev libqt6opengl6-dev qt6-tools-dev qt6-svg-dev`。
- macOS：准备 Xcode Command Line Tools。使用 Homebrew 时可安装 `qtbase qtsvg qttools ninja cmake`，并把 `qtbase` 加入 `CMAKE_PREFIX_PATH`，将分开安装的组件加入 Qt 的专用搜索路径：

  ```sh
  export CMAKE_PREFIX_PATH="$(brew --prefix qtbase)"
  export QT_ADDITIONAL_PACKAGES_PREFIX_PATH="$(brew --prefix qtsvg):$(brew --prefix qttools)"
  ```

  本流程使用本机架构，不生成 universal `.app`。

在仓库根目录执行：

```sh
(cd net && go build -o ../target/release/nyadesk-net ./cmd/nyadesk-net)
cmake -S . -B build-unix -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DNYADESK_NET_EXECUTABLE="$PWD/target/release/nyadesk-net"
cmake --build build-unix --parallel
ctest --test-dir build-unix --output-on-failure
NYADESK_BIN_DIR="$PWD/target/release" ./build-unix/ui/nyadesk
```

Cargo 产物在 `build-unix/cargo/` 下按配置分开，生成的主程序在构建树内查找对应的 `.so` 或 `.dylib`。开发运行请保留构建树，暂不用 QtIFW 或 macOS 签名、打包工具。`NYADESK_BIN_DIR` 指向本机 Go 辅助程序；UI 在它需要启动本地守护进程时使用这个路径。已有同 profile 的守护进程时会优先连接它。

## 回归范围

- [Unix CI](../.github/workflows/unix-desktop.yml) 在 Linux / macOS 的原生 runner 上构建 Qt 和 Rust，运行 Go/Rust 测试，并启动一个隔离的 `--no-signal` Go 守护进程检查 Qt 对控制和媒体端点的握手。
- `cd net && go run ./cmd/net-cli selftest` 使用模拟信令和两个本机守护进程验证配对、QUIC、媒体及输入消息，不调用真实桌面采集或注入。
- Unix 端点规则见[本地 IPC 协议](../proto/protocol.md#2-本地-ipc)。未设置 `XDG_RUNTIME_DIR` 或路径过长时，两条连接都使用同一用户的短路径。升级旧开发构建后请一并重启 Qt UI、Go 守护进程和手动运行的 Rust IPC 客户端。

## 后续验收顺序

1. **先验证控制端**：在真实的 Linux X11 / Wayland 和 macOS 桌面连接 Windows 被控端，分别检查 H.264 画面、HiDPI 映射、组合键、剪贴板、切换显示器和重连；记录各版本与会话类型。
2. **实现只观看，再接入控制**：macOS 评估 ScreenCaptureKit 与系统的屏幕录制/辅助功能授权；Linux 分开实现 [Wayland portal/PipeWire、RemoteDesktop/EIS](wayland.md) 和 X11 后端。采集授权不等于输入授权；拒绝或撤销输入权限时不得回退到更高权限，已有输入状态须释放。
3. **最后做发行**：分别验证 Linux 目标桌面和运行库，以及 macOS 的签名、公证、权限请求和升级体验。通过验收前，不上传 Unix 安装包或宣称正式支持。
