# 当前版本与工具链

> 早先的「版本锁定（M0，2026-12-06）」记录描述的是 Qt6 + CMake 方案（已移除）。现行版本以清单为准，下表是本次核对（2026-12，仓库版本 0.3.4）。

## 应用版本（唯一来源与同步点）

| 位置 | 当前值 | 说明 |
|---|---|---|
| `apps/desktop/VERSION` | `0.3.4` | 唯一来源；`dist.sh`、`make-installer.sh`、`dist-linux.sh`、`dist-macos.sh`、`release-all.ps1`、`publish-release.ps1` 均读取它 |
| `apps/core/Cargo.toml`（`[workspace.package]`）与 `apps/core/Cargo.lock` | `0.3.4` | Rust 媒体核心、被控端 |
| `apps/desktop/shell/Cargo.toml` 与 `apps/desktop/shell/Cargo.lock` | `0.3.4` | `nyadesk-shell`，产出 `nyadesk.exe` |
| `apps/network/cmd/nyadesk-net/main.go` | `const version = "0.3.4"` | Go 守护进程 |
| `apps/network/mobile/engine.go` | `Version = "0.3.4"` | 移动端 Go 引擎 |
| `apps/nyadesk_ui/pubspec.yaml` | `version: 0.3.4+32` | Flutter 应用版本 + 构建号 |
| `apps/nyadesk_ui/windows/CMakeLists.txt` | `FLUTTER_VERSION "0.3.4+32"` | Flutter Windows 资源版本 |
| `apps/android/app/build.gradle.kts` | `nyadeskVersionName`（+ versionCode） | Android APK |

## 工具链声明（来源）

| 组件 | 声明位置 | 要求 / 本次核对值 |
|---|---|---|
| Rust | `apps/core/Cargo.toml`、`apps/desktop/shell/Cargo.toml` | `edition = "2024"`、`rust-version = "1.89"`；本机实际 `rustc 1.93.1` / `cargo 1.93.1` |
| Go | `apps/network/go.mod` | `go 1.26.0`；本机实际 `go1.27.4 windows/amd64`（`quic-go v0.66.0`、`pion/stun/v4 v4.0.1`）；`scripts/setup-toolchain.ps1` 默认安装 Go 1.27.4 |
| Flutter / Dart | `apps/nyadesk_ui/pubspec.yaml` | `sdk: ^3.12.2`（README 桌面写 Flutter 3.35+，Android 构建以 3.44.4 为准）；本轮未执行 `flutter --version` 复验 |
| Node / Worker 工具 | `apps/server/package.json` | `node >= 24`（本机 `v24.15.0`）、`wrangler ^4.171.0`、`typescript ~6.0.0`、`esbuild 0.28.2` |
| Python | `scripts/setup-toolchain.ps1` | 3.13.17 embeddable（仅辅助脚本/打包用；macOS 远程构建另需 `paramiko`） |
| Windows 原生工具链 | README | Visual Studio 2022「使用 C++ 的桌面开发」（Rust MSVC 与 Flutter Windows 都需要）、Inno Setup 6.3+；不再需要 Qt6/MSVC Qt 套件/CMake 桌面工程/windeployqt |

## 关键依赖（按清单）

| 组件 | 版本 | 来源 |
|---|---|---|
| `quic-go` | v0.66.0 | `apps/network/go.mod` |
| `pion/stun/v4` | v4.0.1 | `apps/network/go.mod` |
| FFmpeg（BtbN LGPL shared） | 9.1 | `apps/core/Cargo.toml` / `scripts/ffmpeg-deps.sh`；`ffmpeg-sys-next 9.1.1` 绑定，构建需 `libclang` |
| openh264 / openh264-sys2 | 0.9.10 | `apps/core/Cargo.toml`（Cisco 二进制许可/BSD-2，默认源码编译） |
| kodecs-nvenc | 0.3.0 | `apps/core/Cargo.toml`（动态加载 `nvEncodeAPI64.dll`） |
| Rust 平台/媒体 crates | 以 `apps/core/Cargo.toml`、`apps/desktop/shell/Cargo.toml` 为准 | `windows`、`x11rb`、`ashpd`、`pipewire`、`reis`、`yuv`、`evdev`、`ffmpeg-sys-next` 等（以 `Cargo.toml`/`Cargo.lock` 实际条目为准） |
| Flutter 插件/Dart 包 | 以 `apps/nyadesk_ui/pubspec.yaml` 与 `pubspec.lock` 为准 | 锁定文件随仓库提交，Linux 打包脚本会在构建后恢复 `pubspec.lock` |

## 开发机约定

- FFmpeg 开发包默认在 `%LOCALAPPDATA%\Programs\NyaDeskTools\ffmpeg`；路径可经 `FFMPEG_DIR` 覆盖（`scripts/dist.sh`、`scripts/ffmpeg-deps.sh` 使用）。LTSC/IoT 镜像需 `scripts/patch-ffmpeg-ucrt.py`（`ffmpeg-deps.sh` 自动处理）。
- `scripts/setup-toolchain.ps1` 只安装 Go 与嵌入式 Python（含 pip）；Rust 用 rustup 安装，Flutter 用官方 SDK，C++ 工具链用 VS 2022 Installer，Inno Setup 6 单独安装。脚本不再安装 Qt/CMake/Ninja/aqtinstall，也不再写 `QTDIR`/`CMAKE_PREFIX_PATH`。

## 决策

- Rust 产物为 **cdylib**（Windows `nyadesk_core.dll` / Linux `libnyadesk_core.so` / macOS 动态库），由 Flutter 宿主进程通过 FFI 加载，导出 C ABI 符号。
- OpenH264 默认源码编译（BSD-2）；分发前需单独确认 AVC 专利与 Cisco 二进制条款。
- Windows 捕获手写 DXGI；输入用 `SendInput`。
- Worker DO 使用 SQLite-backed 存储 + `exports` 声明，不混写旧 migrations。
- 桌面窗口壳是 `apps/desktop/shell` 的 Rust 程序（Flutter embedding C API），不再使用 Qt6，也不再依赖 Flutter 的 C++ runner 生成 exe。

## 历史（M0，2026-12-06，Qt6/CMake 方案，仅供考古）

| 组件 | 当时版本 |
|---|---|
| Rust 1.99.0 / MSVC 14.44.35207 / Windows SDK 10.0.26100.0 | M0 基线 |
| Go 1.27.4 / Node 24.21.0 / wrangler 4.x / Python 3.13.17 | M0 基线 |
| aqtinstall 3.3.0 / Qt 6.8.3 LTS win64_msvc2022_64 / CMake 4.5.1 / Ninja 1.13.2 / GNU make 4.4.1 | 已移除，不再安装或使用 |
| openh264 0.9.10、quic-go v0.66.0、pion/stun/v4 v4.0.1、FFmpeg 9.1、kodecs-nvenc 0.3.0 | 仍在使用（见上） |
