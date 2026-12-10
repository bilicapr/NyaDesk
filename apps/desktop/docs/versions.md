# 版本锁定（M0，2026-12-06）

| 组件 | 版本 | 说明 |
|---|---|---|
| Rust | 1.99.0 | x86_64-pc-windows-msvc |
| Rust edition | 2024 | resolver 3 |
| MSVC | 14.44.35207 | VS2022 Community |
| Windows SDK | 10.0.26100.0 | |
| Go | 1.27.4 | quic-go v0.66.0 要求 ≥1.26 |
| Node | 24.21.0 | |
| wrangler | 4.x | Worker 开发 |
| Python | 3.13.17 (embeddable) | `%LOCALAPPDATA%\Programs\NyaDeskTools\python`，免 MSI |
| aqtinstall | 3.3.0 | 从官方 source 安装 Qt（清华镜像缺 6.12.1） |
| Qt | 6.8.3 LTS | win64_msvc2022_64，`%LOCALAPPDATA%\Qt`（6.12.1 在线仓库缺 Updates.xml） |
| CMake / Ninja | 4.5.1 / 1.13.2 | pip 安装（Python Scripts）；CMake 使用 VS 生成器 |
| GNU make | 4.4.1 | ezwinports，`%LOCALAPPDATA%\Programs\NyaDeskTools\make`，顶层 Makefile 入口 |
| `windows` (crate) | 0.101.0 | DXGI、SendInput |
| `x11rb` | 0.14.0 | XShm、XTest |
| `ashpd` | 0.14.3 | ScreenCast/RemoteDesktop portal |
| `pipewire` | 0.10.1 | Wayland 捕获 |
| `openh264` / `openh264-sys2` | 0.9.10 | H.264 编解码 |
| `reis` | 0.7.1 | Wayland EIS 输入 |
| `yuv` | 0.8.21 | 颜色转换（备选） |
| `evdev` | 0.13.2 | uinput 回退（默认不启用） |
| `cbindgen` | 0.29.4 | C 头生成 |
| `quic-go` | v0.66.0 | QUIC |
| `pion/stun/v4` | v4.0.1 | STUN 编码/解码 |
| `go-stun` | v0.1.6 | NAT 行为诊断（可选） |

## 硬件编解码

| 组件 | 版本 | 用途 |
|---|---|---|
| FFmpeg（BtbN LGPL shared） | 9.1 | 控制端 D3D11VA 硬解 + swscale 颜色转换 |
| ffmpeg-sys-next | 9.1.1 | Rust 绑定（bindgen，构建需 libclang） |
| kodecs-nvenc | 0.3.0 | NVENC 绑定（动态加载 nvEncodeAPI64.dll） |
| libclang | PyPI 包 | 仅供 ffmpeg-sys-next 的 bindgen 构建使用 |

开发机约定：FFmpeg 开发包在 `%LOCALAPPDATA%\Programs\NyaDeskTools\ffmpeg`，
路径写在 `.cargo/config.toml` 的 `[env]`（可用同名环境变量覆盖）；
LTSC/IoT 镜像需运行 `scripts/patch-ffmpeg-ucrt.py`（`scripts/ffmpeg-deps.sh` 自动处理）。

## 决策

- Rust 产物为 **cdylib**（Windows DLL / Linux .so），Qt 通过导入库链接；`cbindgen --lang c` 生成头文件。
- OpenH264 默认源码编译（BSD-2）；分发前需单独确认 AVC 专利与 Cisco 二进制条款。
- Windows 捕获手写 DXGI；`windows-capture` 仅作参考，避免与 windows 0.101.0 类型混用。
- Worker DO 使用 SQLite-backed + `exports` 声明（2026 推荐），不使用旧 migrations 混写。
