# Linux / macOS 桌面开发与验证

Linux / macOS 提供主控和被控的开发预览。桌面界面由 Flutter 工程 `apps/nyadesk_ui` 编译，运行在 Rust 壳 `apps/desktop/shell` 里，通过本机 IPC 连接 Go 网络进程 `nyadesk-net` 和 Rust 被控进程 `nyadesk-host`。Unix 使用 OpenH264 软件编解码。Ubuntu 24.04 x64 可使用 `.deb` 安装，macOS 可从源码构建。[Linux 安装说明](../../../README.md#安装-linux-客户端ubuntu-2404-x64)

## 从源码构建

需要 Go（版本见 [`apps/network/go.mod`](../../network/go.mod)，当前 `go 1.26.0`）、Rust stable（`rust-version = 1.89`，edition 2024）、Flutter SDK（`apps/nyadesk_ui/pubspec.yaml` 要求 Dart `^3.12.2`；Android 文档以 Flutter 3.44.4 为基准），以及各平台原生的 Flutter 桌面构建依赖。不再需要 Qt、aqtinstall 或桌面端 CMake 工程。

- Debian / Ubuntu：安装 Flutter Linux 桌面依赖 `clang cmake ninja-build pkg-config libgtk-3-dev libblkid-dev liblzma-dev`，打包还需 `dpkg-dev file`；Wayland 运行时依赖 PipeWire 与 xdg-desktop-portal（`.deb` 中列为 Recommends）。
- macOS：完整 Xcode（ScreenCaptureKit 等系统框架）与 CocoaPods，按 Flutter macOS 桌面文档准备；`cargo`、`go`、`flutter` 在 `PATH` 中。

打包脚本会自行编译全部组件，在 `apps/desktop/` 下运行：

```sh
# Ubuntu 24.04 x64 -> dist/nyadesk_<version>_amd64.deb
bash scripts/dist-linux.sh

# macOS -> dist/NyaDesk-<version>-macos-<arch>.dmg / .zip
bash scripts/dist-macos.sh
```

`scripts/dist-linux.sh` 只能对 Linux 调用（从 Windows 可用 `release-all.ps1` 经 WSL 的 `scripts/build-linux-wsl.sh` 执行，或在 WSL 里直接运行）。`dist-macos.sh` 同样只能对 macOS 调用；从 Windows 远程构建使用 `python apps/desktop/scripts/build-macos-remote.py --host <mac> --user <user> --root <repo> --version <x.y.z>`：SSH 仅用密钥（`--identity` 或 `ssh-agent`），主机密钥必须在 `known_hosts` 或由 `MAC_HOST_FINGERPRINT=SHA256:...` 首次钉住，不再使用 `MAC_PASS`；脚本在远端运行 `dist-macos.sh`，下载产物后比对 SHA-256。

脚本产出的目录布局：Linux 全部装在 `/usr/lib/nyadesk/`（Flutter bundle、`lib/`、`data/`、`bin/nyadesk-net`、`bin/nyadesk-host`、`libnyadesk_core.so`），`/usr/bin/nyadesk` 是软链；macOS 是 `dist/NyaDesk.app` 再封装 dmg/zip。开发时也可以单独编译：

```sh
(cd ../network && go build -o ../core/target/release/nyadesk-net ./cmd/nyadesk-net)
cargo build --locked --release -p nyadesk-core -p nyadesk-host --manifest-path ../core/Cargo.toml
cargo build --locked --release --manifest-path shell/Cargo.toml
(cd ../nyadesk_ui && flutter build linux --release)   # 或 flutter build macos --release
```

壳会在 `nyadesk.exe` / `nyadesk` 可执行文件所在目录或 `NYADESK_BIN_DIR` 指定的目录里查找 `nyadesk-net` / `nyadesk-host` 并自动启动；如果同 profile 的网络进程已在运行，会复用它，此时被控端也需有同 profile 的 `nyadesk-host`。缺少被控进程时仍可发起远程协助。

## 被控端授权

在被控机登录的图形会话中启动 NyaDesk。收到邀请后，本机先选择 **同意** 或 **仅观看**，再完成桌面系统要求的授权。可以在同一图形会话中运行（在 `apps/core/` 下）`cargo run --release -p nyadesk-host -- --check-permissions` 查询当前权限和后端能力；该命令只查询状态（Unix 构建才有此参数，实现在 `apps/core/host/src/unix_desktop.rs`）。

- **macOS** 使用 ScreenCaptureKit 共享主显示器，需在 **系统设置 → 隐私与安全性** 中授予屏幕录制权限。键鼠控制还需辅助功能权限。系统要求重新打开程序时，退出并重启开发程序及辅助进程。仅有屏幕权限时可观看，撤销辅助功能权限后会话也会降为仅观看。屏幕共享权限结束时会断开。
- **Linux X11** 使用当前用户的本地 `DISPLAY`。读取屏幕需能连接该 X server，键鼠控制取决于 XTEST 扩展。窗口系统不提供独立的共享选择器，当前共享所连接 X screen 的根窗口。
- **Linux Wayland** 需要用户会话中的 PipeWire、`xdg-desktop-portal` 及匹配当前桌面的 portal 后端。每次会话在系统选择器中选择一个显示器。仅观看使用 ScreenCast，键鼠控制还需 RemoteDesktop 授予键盘和指针。控制能力不可用时可仅观看。拒绝系统共享会结束本次请求，从桌面停止共享会断开会话。[实现和限制](wayland.md)

## 回归范围

- `cd apps/core && cargo test --workspace`（Rust 核心与被控端）；`cd apps/network && go test ./...`（Go 模块，含 Unix 端点/IPC 测试）；`cd apps/nyadesk_ui && flutter test`（Flutter 页面、管道、会话控制等）。
- `cd apps/network && go run ./cmd/net-cli selftest` 使用模拟信令和两个本机守护进程验证配对、QUIC、媒体及输入消息，不调用真实桌面采集或注入。
- 桌面打包与快速烟测：Linux `cd apps/desktop && bash scripts/dist-linux.sh`；macOS `bash scripts/dist-macos.sh`；`make test` 在装有 Flutter Linux/macOS 桌面支持的机器上运行四套测试。
- 历史说明：Qt 时代的 `unix-desktop.yml` 工作流、`--no-signal` 握手脚本与隔离 Xvfb 测试不在当前仓库（本检出没有 `.github/workflows`），以上命令只列出现行入口；本轮未在 Linux/macOS 实机复验桌面包。
- Unix 端点规则见[本地 IPC 协议](../proto/protocol.md#2-本地-ipc)。未设置 `XDG_RUNTIME_DIR` 或路径过长时，两条连接都使用同一用户的短路径。升级旧开发构建后请一并重启桌面壳、Go 守护进程和手动运行的 Rust IPC 客户端。

## 后续验收顺序

1. 在 macOS 和 Linux X11 / Wayland 实机上分别验证主控与被控，覆盖首次授权、拒绝、仅观看、控制、停止共享及会话重连。
2. 检查分数缩放、组合键、指针定位、桌面锁定和撤权后的按键状态。记录 macOS 版本或 Linux 发行版、桌面与 portal 后端版本。
3. 扩展 Linux 包的验证范围，并在 macOS 验证签名、公证、权限请求和升级体验。
