<img src="./LOGO.png" width="112" alt="NyaDesk 标志" align="right">

# NyaDesk

NyaDesk 是一款远程桌面与远程协助工具。在两台电脑上运行同一个客户端，就可以发起协助、查看对方的桌面，或在获得授权后操作键盘和鼠标。连接优先尝试 P2P 直连，也可以使用自己部署的信令服务。

**GitHub Releases 提供 Windows x64 安装版和便携版，以及 Ubuntu 24.04 x64 的 Linux 预览安装包。** macOS 提供源码开发预览。Linux 和 macOS 的被控端需本机同意后才会共享桌面。

[安装与连接](#安装与连接) · [信令服务](#信令服务) · [源码构建](#源码构建) · [测试与打包](#测试与打包) · [常见问题](#常见问题) · [开发文档](#开发文档)

## 主要功能

- **远程协助**：通过设备 ID 发出邀请，也可以使用配对码查找设备；被控端可对请求选择同意、仅观看或拒绝。
- **独立远程窗口**：会话在单独的窗口中打开，可切换远端显示器、全屏、截图，并查看实时延迟和解码帧率。
- **画质与输入**：支持调整分辨率、帧率与码率；默认使用 H.264，HEVC 能否使用取决于设备和驱动。获得控制权限后，可转发键鼠与系统快捷键，也可以在控制中心切换双向文本剪贴板同步。
- **设备与偏好**：支持收藏设备、最近连接和系统托盘；界面提供简体中文、繁體中文、English、日本語，以及浅色和深色外观。
- **直连与中继**：通过 STUN 获取候选地址，优先尝试 IPv6，并探测 IPv4 直连路径。若 UDP 直连失败，且两端配置及服务端支持中继，可回退到 WebSocket 中继，内部仍传输加密的 QUIC 数据。

## 安装与连接

### 安装 Windows 客户端

若 [GitHub Releases](https://github.com/bilicapr/NyaDesk/releases) 提供 Windows x64 预构建包，可选择安装版或便携版；没有预构建包时，可按下文[从源码构建](#源码构建)并[打包](#测试与打包)。

- **安装版**：运行 `NyaDesk-Setup-<版本>.exe`，安装向导可能请求管理员权限；安装后从开始菜单或桌面启动 NyaDesk。
- **便携版**：解压整个 `NyaDesk-win64` 压缩包，再运行其中的 `nyadesk.exe`。不要只复制主程序：`bin/` 中的守护进程、Qt 插件目录和同目录下的 DLL 都需要保留。

正常启动时，`nyadesk.exe` 会自动启动本机的 `nyadesk-net.exe` 和 `nyadesk-host.exe`，无需分别手动启动。若 Windows 防火墙询问是否允许 `nyadesk-net.exe` 通信，请按所在网络的安全策略允许需要的 UDP 通信，不必关闭防火墙。

### 安装 Linux 客户端（Ubuntu 24.04 x64）

从 [GitHub Releases](https://github.com/bilicapr/NyaDesk/releases) 下载 `nyadesk_<版本>_amd64.deb`，在下载目录运行以下命令。将 `<版本>` 替换为文件名里的版本号。

```bash
sudo apt install './nyadesk_<版本>_amd64.deb'
```

安装后从应用菜单启动 NyaDesk，也可以运行 `nyadesk`。更新时安装新版 `.deb`，卸载使用 `sudo apt remove nyadesk`。Wayland 被控端需要当前桌面对应的 portal 后端。[被控端授权](docs/desktop-portability.md#被控端授权)

### 第一次远程协助

1. **两端**打开 NyaDesk。在 **设置 → 网络 → 信令服务器** 填入同一个可信服务的地址，等待左侧显示 **信令已连接**。源码的默认地址 `http://127.0.0.1:8787` 只用于本机开发；两台电脑上的 `127.0.0.1` 分别指向自己，即使在同一局域网也不能用它共享信令。还没有服务时，见[信令服务](#信令服务)。
2. **被控端**进入 **开始协助 → 本设备**，把显示的 9 字符设备 ID 发给可信的协助者。
3. **控制端**进入 **开始协助 → 远控伙伴设备**，把对方的 ID 填入 **伙伴的设备ID**，点击 **连接**。
4. **被控端**核对邀请方设备后，选择 **同意**、**仅观看** 或 **拒绝**。只有获得控制权限后才能操作键鼠；仅观看时可以看到画面。
5. 协助结束时，在远程窗口关闭会话，或由被控端点击 **断开**。若关闭主窗口后程序留在托盘，仍可收到邀请；要下线，请从托盘选择 **退出 NyaDesk**。

### 配对码和自动接受

- **临时配对码**是 6 位数字，可直接填在 **伙伴的设备ID** 输入框，用它查找并连接设备。若提示无效或过期，可让对方点击 **立即刷新** 再发送。
- 被控端可在 **验证方式** 中切换验证码类型，在 **设置 → 安全** 编辑自定义验证码（6 位英文字母或数字，区分大小写），并通过验证码旁的 **刷新策略** 调整临时码更换频率。使用字母时，主控端、被控端和信令服务都需要支持新版规则。**设置 → 安全** 中用于锁定客户端设置的 **安全密码** 不是远程连接验证码。
- 被控端可以用 **复制并分享** 复制设备 ID 和当前配对码。控制端开启 **设置 → 常规 → 远程协助剪贴板识别** 后，复制对方发来的邀请文字可以触发连接提示。
- **允许他人远程协助** 开关控制是否自动接受已通过配对码验证的请求。默认关闭；只用设备 ID 发出的请求始终需要人工确认。有人值守时建议保留手动确认，不要把验证码发到公开聊天或截图中。

## 信令服务

[NyaDesk_SERVER](https://github.com/bilicapr/NyaDesk_SERVER) 是独立仓库，使用 Cloudflare Worker 和 Durable Objects，负责设备注册、在线状态、配对码以及连接协商。直连时，远程画面、输入和剪贴板数据不经过信令服务；中继时，服务只转发加密后的数据。两端客户端均需能访问同一个信令服务，但不需要各自部署一份。

### 本机开发

安装 Node.js 24+ 和 npm。在本仓库根目录使用 Git Bash 执行：

```bash
# 如果还没有服务端仓库，将它克隆到本仓库的同级目录
git clone https://github.com/bilicapr/NyaDesk_SERVER.git ../NyaDesk_SERVER
(cd ../NyaDesk_SERVER && npm ci)
make server-dev
```

在另一个终端用 `curl -f http://127.0.0.1:8787/v1/health` 检查服务是否启动。此后，本机客户端可使用默认地址 `http://127.0.0.1:8787`。如服务端不在同级目录，`make server-dev` 可用 `SERVER_DIR=...` 指定路径；端到端测试脚本使用的是 `NYADESK_SERVER_DIR` 环境变量。

### 两台设备或公网部署

部署步骤见 [NyaDesk_SERVER 的说明](https://github.com/bilicapr/NyaDesk_SERVER#readme)。选择一种方式即可：

- **Cloudflare Worker**：在服务端仓库安装依赖后，使用 `npx wrangler login` 登录，再用 `npx wrangler deploy` 部署。
- **Docker 自托管**：在服务端仓库运行 `docker compose up -d --build`。默认宿主端口为 `12827`，可在服务器上用 `curl -f http://127.0.0.1:12827/v1/health` 检查服务是否启动；对外使用时请配置支持 WebSocket 的 HTTPS 反向代理。

两端在 **设置 → 网络 → 信令服务器** 填写可访问的 **HTTPS 服务地址**，例如 `https://signal.example.com`，不附加 `/v1/health` 或 `/v1/ws`。地址保存后客户端会重新连接。若需调整 **STUN 服务器**，每行填一项 `主机名:端口`；通常保留默认列表即可。

## 源码构建

以下步骤以 **Windows x64、Visual Studio 2022、Git Bash** 为例。Makefile 调用 Cargo、Go 和 CMake，并使用 `Visual Studio 17 2022` 生成器，不需要手动运行 `vcvars`。

### 安装工具链

| 依赖 | 要求 |
| --- | --- |
| 编译器 | Visual Studio 2022 或 Build Tools，安装 **使用 C++ 的桌面开发**工作负载（含 MSVC 与 Windows SDK）；Rust 使用 `x86_64-pc-windows-msvc` 工具链。 |
| 构建工具 | Git for Windows（含 Git Bash）、GNU Make、Go 1.26+、CMake 3.24+；不要把 WSL 的 `bash.exe` 当作此处的 Git Bash。 |
| Qt | Qt 6 的 **MSVC 2022 64-bit** 套件，包含 Widgets、Network、OpenGL、OpenGLWidgets、Svg 和 LinguistTools。`QTDIR` 应指向套件根目录；已有 Qt 时也可向 `make` 传入 `QT_PREFIX=...`。 |
| FFmpeg、libclang | FFmpeg 9.1 的 Windows x64 **LGPL shared 开发包**（含 `bin/`、`include/`、`lib/`），以及供 Rust `bindgen` 使用的 `libclang.dll`。不要只下载静态版 `ffmpeg.exe`；Qt 构建也会查找对应的 FFmpeg DLL。 |
| 按需安装 | 本地信令和 E2E 测试需要 Node.js 24+ 与 npm。制作 Windows 安装包需要 Inno Setup 6（`ISCC.exe`，6.3 或更高）。 |

可用 [Windows 工具链脚本](scripts/setup-toolchain.ps1) 安装 Go、Python、CMake、Ninja、aqtinstall 和 Qt，并配置用户级 `QTDIR`。Rust、Visual Studio、GNU Make、Git Bash、FFmpeg 和 libclang 仍需自行准备。

```powershell
# 尚未取得源码时先克隆
git clone https://github.com/bilicapr/NyaDesk.git
cd NyaDesk
.\scripts\setup-toolchain.ps1
```

将兼容的 FFmpeg 开发包解压到 `%LOCALAPPDATA%\Programs\NyaDeskTools\ffmpeg`（也可用其他目录）。可从 [FFmpeg-Builds](https://github.com/FFmpeg-Builds/FFmpeg-Builds/releases) 下载名称包含 `win64-lgpl-shared-9.1` 的构建；确认 `bin/` 里有当前 CMake 需要的 `avcodec-63.dll`、`avutil-61.dll`、`swresample-7.dll` 和 `swscale-10.dll`。重新打开 Git Bash，在仓库根目录设置构建环境：

```bash
export FFMPEG_DIR="$(cygpath -w "$LOCALAPPDATA/Programs/NyaDeskTools/ffmpeg")"
export PATH="$(cygpath -u "$FFMPEG_DIR")/bin:$PATH"

# 如已有 libclang.dll，可直接将 LIBCLANG_PATH 指向它所在的目录
python -m pip install libclang
export LIBCLANG_PATH="$(python -c 'from pathlib import Path; import clang; print(Path(clang.__file__).resolve().parent / "native")')"
```

### 编译并运行开发版

```bash
make core
(cd net && go build -o ../target/debug/nyadesk-net.exe ./cmd/nyadesk-net)
make deploy
./build/ui/Debug/nyadesk.exe
```

`make core` 构建 Rust 媒体库与被控进程；`make deploy` 构建 Qt 桌面端并用 `windeployqt` 部署 Qt 运行库。单独执行 `make` 或 `make net` 会编译检查 Go 包，但不会把网络进程输出到 `target/debug/nyadesk-net.exe`，所以源码运行时不要省略上面的 `go build -o`。

如需在同一台 Windows 电脑上手动联调，先启动本地信令，然后在两个终端中分别运行以下命令。不同的 `NYADESK_PROFILE` 会让两端使用不同的设备身份和 IPC 端点：

```bash
# 终端 A：被控端
NYADESK_PROFILE=host-dev ./build/ui/Debug/nyadesk.exe

# 终端 B：控制端
NYADESK_PROFILE=viewer-dev ./build/ui/Debug/nyadesk.exe
```

### Linux / macOS 开发构建（含被控端预览）

参见[跨平台开发与验证](docs/desktop-portability.md)，了解构建方法、X11／Wayland／macOS 的授权步骤和当前限制。

## 测试与打包

| 命令 | 用途 |
| --- | --- |
| `make test` | 运行 Rust 工作区和 Go 模块的测试。 |
| `make e2e` | 本机启动 Worker、两个网络进程和一个被控进程，验证配对、连接协商、QUIC 和视频帧接收。 |
| `make e2e-ui` | 用 Qt 客户端发起连接，并保存主窗口与远程窗口截图；先执行 `make deploy`。 |
| `make e2e-input` | 验证输入事件能到达被控端；被控进程只记录事件，不向本机系统注入键鼠。 |
| `make dist` | 在 Windows 构建安装版和便携版，在 Ubuntu 24.04 构建 Linux `.deb` 安装包。 |

运行 `make e2e*` 前，先在服务端仓库执行 `npm ci`，退出占用 `8787` 的本地开发服务，并保持 Windows 图形会话登录且解锁。脚本会自行启动 Worker，测试日志和截图写入 `logs/e2e/`，该目录会在下一次运行时重建。更多验证步骤见[测试文档](docs/testing.md)。

Windows 上 `make dist` 默认生成用于开发验证的 `Debug` 版，可能依赖 MSVC 调试运行库。

| 产物 | 内容 |
| --- | --- |
| `dist/NyaDesk-Setup-<版本>.exe` | Inno Setup 离线安装包。 |
| `dist/NyaDesk-win64-<版本>.zip` | Windows x64 便携包。 |
| `dist/NyaDesk/` | 未压缩的分发目录，便于检查文件和调试。 |
| `dist/nyadesk_<版本>_amd64.deb` | Ubuntu 24.04 x64 安装包。 |

### 为非开发机打包 Release 版

`make dist CONFIG=Release` 不会调整所有步骤：它仍把两个守护进程放在 `target/debug/`，并以 `--debug` 部署 Qt。面向非开发机分发时，保持上文的构建环境，改为显式构建和打包 Release 产物：

```bash
make ui CONFIG=Release
cargo build --release -p nyadesk-host
(cd net && go build -o ../target/release/nyadesk-net.exe ./cmd/nyadesk-net)
"$(cygpath -u "$QTDIR")/bin/windeployqt.exe" --release --no-translations ./build/ui/Release/nyadesk.exe
CONFIG=Release bash scripts/dist.sh
bash scripts/make-installer.sh
```

如果使用自备的 Qt 套件，先将 `QTDIR` 指向其根目录。若编译器不在默认路径，把 `ISCC` 指向 `ISCC.exe`。打包会重新生成 `dist/NyaDesk/` 和带版本号的 ZIP；将 ZIP 与安装包一同发布到 GitHub Releases。迁移旧安装和验证步骤见[打包文档](docs/packaging.md)。

### 打包 Ubuntu 24.04 x64 安装版

在 Ubuntu 24.04 x64 上安装源码构建依赖及 `dpkg-dev`、`file`，使用发行版的 Qt 6，然后在仓库根目录运行 `make dist` 或 `bash scripts/dist-linux.sh`。脚本构建 Release 程序，运行本地 IPC 测试并生成 `dist/nyadesk_<版本>_amd64.deb`。GitHub Actions 的 Unix desktop 工作流也会生成和验证此安装包。[Linux 构建依赖](docs/desktop-portability.md#从源码构建)

## 常见问题

| 现象 | 建议检查 |
| --- | --- |
| 显示 **信令离线** 或找不到对方 | 确认双方填写的是同一个服务地址，避免两台电脑都使用默认回环地址。先检查 `/v1/health`，再从调试日志检查注册和 WebSocket 是否成功。 |
| 能看到对方在线，但连接超时 | 查看日志里失败的是候选地址探测、QUIC 握手还是中继。检查双方防火墙和 UDP 连通性；使用 VPN/TUN 时留意路由策略。如需中继，还要确认双方配置和信令服务都支持。 |
| 提示配对码无效或已过期 | 请被控端确认当前验证码，必要时点 **立即刷新**。若控制端在 **收藏设备** 保存过验证码，也要更新或清除旧值，否则按设备 ID 发起连接时仍可能带上旧码。 |
| 连接成功但不能操作 | 先确认被控端没有选择 **仅观看**。Windows 锁屏、UAC 安全桌面和权限更高的程序可能限制采集或输入；客户端运行在登录后的图形会话中，不是系统服务。 |
| 黑屏、卡顿或画质不稳定 | 先保持被控端桌面解锁，尝试切回 H.264，并降低分辨率、帧率或码率。在远程窗口查看延迟、解码帧率和 **调试** 日志，区分网络和编解码问题。 |
| 本地守护进程未连接或提示缺少 DLL | 便携版应完整解压；源码构建确认已生成 `target/debug/nyadesk-net.exe` 并执行 `make deploy`，同时检查 `FFMPEG_DIR` 和 `PATH`。若提示缺少 `VCRUNTIME140D.dll` 等调试运行库，普通 VC++ 运行库不包含这些文件；非开发机应使用 Release 构建。 |

### 配置和日志位置

- Windows 默认网络配置与设备身份位于 `%APPDATA%\NyaDesk\`。`settings.json` 存放网络与协助设置，`device.json` 保存设备身份和认证材料，`peers.json` 保存对端身份记录。非默认 profile 的网络数据放在 `profiles\<profile>\` 下。
- 桌面端日志位于 `%APPDATA%\NyaDesk\logs\`，也可以在侧栏点击 **调试日志 → 导出 .log 文件**。反馈问题时请附两端 NyaDesk 版本、Windows 版本、复现步骤和经脱敏的连接日志，不要上传 `device.json`、访问令牌或验证码。
- 开启 **设置 → 网络 → P2P 优先使用实体网卡** 后，新建直连可能绕过 TUN，并把真实网络出口 IP 暴露给对端。仅在所在网络允许、且知晓这个影响时使用；该选项不影响信令和中继使用的系统路由。

## 架构与安全

```text
nyadesk (UI) ── IPC ── nyadesk-net  ◀── QUIC ──▶  nyadesk-net ── IPC ── nyadesk-host
                            │                         │
                            └───── 信令服务 ──────────┘
```

Qt 客户端通过 C ABI 调用 Rust 媒体核心解码，由独立窗口呈现画面；Windows 被控端使用 DXGI 捕获屏幕，编码后送往网络进程，并在获准的会话中通过 SendInput 注入键鼠。两端各自的 Go 守护进程负责网络协商和 QUIC 会话；本地 IPC 分开承载控制消息与媒体帧。一个桌面端可发起协助，也可作为被控端接收协助。

设备身份基于本地生成的 Ed25519 密钥。会话使用 QUIC / TLS 1.3，并校验对端身份与证书指纹。信令仍参与设备注册和身份信息交换，且可以看到连接元数据；因此应使用可信信令服务，并为跨设备部署启用 HTTPS。仅观看与远程控制是不同的会话权限，能看到画面不代表获得输入权限。关于首次连接的信任假设，见[安全模型](docs/security.md#2-信任假设)。

## 开发文档

下列文档包含早期设计和分阶段测试记录；当前的平台支持及运行方式以本页为准。

| 路径 | 内容 |
| --- | --- |
| [`ui/`](ui/) | C++ / Qt Widgets 桌面程序：主窗口、远程会话与本地 IPC。 |
| [`core/`](core/) · [`host/`](host/) | Rust 媒体核心、C ABI 与被控端进程。 |
| [`net/`](net/) | Go 网络进程、IPC、信令、STUN、UDP 打洞、QUIC 和中继。 |
| [`proto/protocol.md`](proto/protocol.md) | 本地 IPC、信令和会话协议。 |
| [`docs/architecture.md`](docs/architecture.md) · [`docs/security.md`](docs/security.md) | 进程与模块边界、身份和授权模型。 |
| [`docs/testing.md`](docs/testing.md) · [`docs/packaging.md`](docs/packaging.md) · [`docs/versions.md`](docs/versions.md) | 分阶段验证记录、安装器与工具链参考。 |
| [`docs/wayland.md`](docs/wayland.md) | Linux Wayland 采集与输入相关的设计和后续计划。 |

## 许可证

本仓库采用 [Apache License 2.0](LICENSE)。Qt、FFmpeg、OpenH264 等第三方组件各自适用其许可证；分发二进制时请同时核对所用组件的分发要求。
