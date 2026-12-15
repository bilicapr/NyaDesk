<p align="center"><img src="LOGO.png" width="112" alt="NyaDesk Logo"></p>

<h1 align="center">NyaDesk</h1>

<p align="center">
开源的远程桌面与远程协助工具：P2P QUIC 直连优先，失败时回退加密中继。<br>
Windows / Linux / Android / iOS，自托管信令，端到端 TLS 1.3 + 身份校验。
</p>

<p align="center">
<img alt="License: GPL-3.0" src="https://img.shields.io/badge/license-GPL--3.0-blue">
<img alt="Platform" src="https://img.shields.io/badge/platform-Windows%20%7C%20Linux%20%7C%20Android%20%7C%20iOS-lightgrey">
<img alt="Signal" src="https://img.shields.io/badge/signal-Cloudflare%20Workers-orange">
</p>

<p align="center">
<a href="https://github.com/bilicapr/NyaDesk/releases">下载</a> ·
<a href="#部署信令服务">部署信令服务</a> ·
<a href="#从源码构建">源码构建</a> ·
<a href="#常见问题">常见问题</a> ·
<a href="#开发文档">开发文档</a>
</p>

---

NyaDesk 是一款远程桌面与远程协助工具。在两台设备上运行同一个客户端，就可以发起协助、查看对方桌面，或在获得授权后操作键盘鼠标。连接优先尝试 P2P 直连，也可以回退到你自己部署的信令与中继服务。

GitHub Releases 提供 Windows x64 安装版和便携版，以及 Ubuntu 24.04 x64 的 Linux 预览安装包；Android 提供调试签名的 Pre-release APK。macOS 提供源码开发预览，iOS 当前为源码构建的控制端。Linux / macOS / Android 的被控端需本机同意后才会共享桌面。

## 主要功能

- **远程协助**：通过 9 字符设备 ID 发出邀请，或用 6 位配对码查找设备；被控端可对请求选择同意、仅观看或拒绝，仅观看与控制是两种不同权限。
- **独立远程窗口**：会话在单独窗口中打开，可切换远端显示器、全屏、截图，并查看实时延迟与解码帧率。
- **会话控制中心**：远程窗口右下角的悬浮球打开与手机底部面板共用的一套分组（画质、屏幕、窗口、声音、安全、外设、工具、更多）；只显示当前端真正能执行的条目，仅观看时自动收起画质、输入与安全类开关。
- **画质与输入**：可调分辨率、帧率与码率；默认 H.264，HEVC 取决于设备与驱动。获得控制权限后可转发键鼠与系统快捷键，支持双向文本剪贴板同步。
- **设备与偏好**：收藏设备、最近连接、系统托盘；界面提供简体中文、繁體中文、English、日本語，支持浅色 / 深色外观。
- **直连与中继**：STUN 探测候选地址，优先 IPv6，兜底 IPv4；UDP 直连失败且两端配置允许时回退 WebSocket 中继，内部仍是加密的 QUIC 数据，信令服务看不到画面与输入内容。

## 下载

| 平台 | 安装包 | 说明 |
| --- | --- | --- |
| Windows x64 | `NyaDesk-Setup-<版本>.exe` / `NyaDesk-win64-<版本>.zip` | 安装版 / 便携版，见 [Releases](https://github.com/bilicapr/NyaDesk/releases) |
| Ubuntu 24.04 x64 | `nyadesk_<版本>_amd64.deb` | `sudo apt install './nyadesk_<版本>_amd64.deb'` |
| Android 8.0+ | `NyaDesk-Android-<版本>-<架构>-debug-signed.apk` | arm64-v8a / armeabi-v7a / x86_64，Pre-release，见 [归档仓库 Releases](https://github.com/bilicapr/NyaDesk_Phone/releases) |
| macOS | 源码构建 | 开发预览，见[跨平台开发](apps/desktop/docs/desktop-portability.md) |
| iOS 16+ | 源码构建 | 控制端，见[从源码构建 → iOS](#ios) |

### 安装 Linux 客户端（Ubuntu 24.04 x64）

从 [Releases](https://github.com/bilicapr/NyaDesk/releases) 下载 `nyadesk_<版本>_amd64.deb`，在下载目录运行：

```bash
sudo apt install './nyadesk_<版本>_amd64.deb'
```

安装后从应用菜单启动 NyaDesk，也可以运行 `nyadesk`。更新时安装新版 `.deb`，卸载使用 `sudo apt remove nyadesk`。Wayland 被控端需要当前桌面对应的 portal 后端，见[被控端授权](apps/desktop/docs/desktop-portability.md#被控端授权)。

### 安装 Windows 客户端

Windows 便携版需完整解压，`bin/`、`data/`、`flutter_windows.dll`、`nyadesk_core.dll`、`D3Dcompiler_47.dll` 与同目录的其他 DLL（MSVC 运行库、FFmpeg）都要保留，不要只复制 `nyadesk.exe`。正常启动时主程序会自动拉起本机的 `nyadesk-net.exe` 与 `nyadesk-host.exe`。防火墙询问 `nyadesk-net.exe` 时按所在网络策略放行需要的 UDP，不必关闭防火墙。

## 第一次远程协助

1. **两端**打开 NyaDesk，在 **设置 → 网络 → 信令服务器** 填入同一个可访问的服务地址（如 `https://signal.example.com`），等待显示 **信令已连接**。源码默认的 `http://127.0.0.1:8787` 只用于本机开发：两台电脑上的 `127.0.0.1` 指向各自本机，同一局域网也不能用。
2. **被控端**进入 **开始协助 → 本设备**，把显示的 9 字符设备 ID 发给可信的协助者。
3. **控制端**进入 **开始协助 → 远控伙伴设备**，填入对方 ID，点击 **连接**。
4. **被控端**核对邀请方设备后，选择 **同意**、**仅观看** 或 **拒绝**。
5. 结束时在远程窗口关闭会话，或被控端点击 **断开**。关闭主窗口后程序留在托盘时仍可收到邀请；要下线请从托盘选择 **退出 NyaDesk**。

被控端可在 **设置 → 安全** 编辑自定义验证码（6 位英文字母或数字，区分大小写），并通过 **刷新策略** 调整临时码更换频率。**允许他人远程协助** 开关默认关闭；只用设备 ID 发出的请求始终需要人工确认。不要把验证码发到公开聊天或截图中。

## 部署信令服务

NyaDesk 的信令服务位于 [`apps/server/`](apps/server/)，是 Cloudflare Worker + SQLite-backed Durable Objects，负责设备注册（Ed25519 签名挑战）、一次性配对码、在线状态与 offer/answer/candidate 转发。视频与键鼠流量不经过这里（P2P QUIC 直连），中继时也只转发加密数据。两端客户端连接同一个信令服务即可，不需要各自部署一份。

### 方式一：Cloudflare 连接仓库直接部署（推荐）

仓库根目录已带 Workers Builds 需要的全部配置：[`package.json`](package.json)（wrangler 依赖与锁文件）和 [`wrangler.jsonc`](wrangler.jsonc)（Worker 名、入口 `apps/server/src/index.ts`、三个 SQLite Durable Object 及其绑定），信令源码仍然位于 [`apps/server/`](apps/server/)。在 Cloudflare 控制台连接仓库即可部署，**不需要填写 root directory**：

1. 登录 [Cloudflare Dashboard](https://dash.cloudflare.com/) → **Workers & Pages** → **Create** → **Workers** → **Connect to Git**。
2. 授权 GitHub 并选择仓库 `bilicapr/NyaDesk`，分支 `main`。
3. Build command 填 `npm ci`，Deploy command 保持默认的 `npx wrangler deploy`。若构建环境 Node 低于 24，在构建设置里加环境变量 `NODE_VERSION=24`。
4. 点击 **Deploy**，得到 `https://nyadesk-signal.<你的子域>.workers.dev` 地址，填进客户端的 **信令服务器** 设置。

也可以使用一键按钮（自动引导授权并创建 Worker）：

[![Deploy to Cloudflare](https://deploy.workers.cloudflare.com/button)](https://deploy.workers.cloudflare.com/?url=https://github.com/bilicapr/NyaDesk)

之后每次向 `main` 推送（包括 `apps/server/` 的改动）都会自动构建部署。免费额度注意：Durable Object 请求按条计费，不适合用它承载视频中继；此服务只做信令与加密转发。

### 方式二：本机开发

可以在仓库根直接启动本地信令（根配置指向 `apps/server/src/index.ts`，与子目录行为一致）：

```bash
npm install && npm run dev    # wrangler dev，默认端口 8787
```

类型检查与端到端验证使用子目录的独立依赖与 `tsconfig`：

```bash
cd apps/server
npm ci
npm test                      # tsc --noEmit
npm run verify                # 端到端验证（需先启动 dev）
```

单独跑 `npm run verify` 时可用 `npm run dev -- --var PAIRING_TTL_MS:1000 --persist-to .data/verify` 启动测试实例，使用独立测试数据并缩短配对码过期时间。验证套件末尾会故意耗尽未认证注册的全局预算（600 次/分钟），所以每次请用全新的 `--persist-to` 目录（或等一分钟让计数窗口滑过）再重跑；本地直连会被 `wrangler dev` 记为 `127.0.0.1`，测试里的普通请求会自带合成的基准测试地址来模拟不同客户端来源。

### 方式三：手动 wrangler 部署

```bash
npm ci
npx wrangler login
npx wrangler deploy           # 仓库根即可，配置文件自动发现
```

### 方式四：Docker 自托管（不用 Cloudflare 账号）

```bash
cd apps/server
docker compose up -d --build
docker compose ps
curl http://127.0.0.1:12827/v1/health
```

容器内用 `wrangler dev` 的本地 workerd 模式运行。默认只绑定 `127.0.0.1:12827`，容器自身不终结 TLS，对公网服务必须由 Caddy/Nginx 反代接管并在 `127.0.0.1` 上转发；反代需透传 WebSocket 的 `Upgrade` / `Connection` 头。

设备注册、令牌与 Durable Objects 的 SQLite 状态都在 `apps/server/data`（实际根是 `./data/v3`）。`docker compose down` 不会删它，手动删除才会清空。备份前先 `docker compose stop signal`，再连同 `-wal`/`-shm` 整个目录一起拷，运行中直接拷是 WAL 活动库，可能拿到不一致快照。

按来源地址限流默认开启：两处 `wrangler.jsonc` 的 `vars.TRUSTED_CLIENT_IP_HEADER` 都是 `CF-Connecting-IP`。Cloudflare 生产边缘会覆盖这个头，那里它是可信的真实客户端地址；**只有 Cloudflare 边缘、或自己会覆盖它的反向代理，才能信任这个头**。Docker 自托管默认 `TRUSTED_CLIENT_IP_HEADER=none`，不信任任何地址头（直连客户端可以伪造），此时只剩按设备/全局的限额；由 Caddy/Nginx 反代覆盖该头的部署才可设置 `TRUSTED_CLIENT_IP_HEADER=CF-Connecting-IP`，并让反代写入真实客户端 IP（Nginx：`proxy_set_header CF-Connecting-IP $remote_addr;`；Caddy：`header_up CF-Connecting-IP {remote_host}`）。`wrangler dev` 会把请求自带的同名头原样透传，本地直连则自动填 `127.0.0.1`，所以本地 dev 仅供测试，不能直接暴露到公网。可信头为 `none`、名字非法或未配置时，按来源的配额自动关闭。

限流一览（除了退避惩罚，均为 60 秒滑动窗口，超限返回 429 `RATE_LIMITED`）：

- 配对创建/查询：按设备 10 次、按来源 30 次；猜码或已消费/过期的码还会计入失败惩罚——设备连续 8 次或来源连续 20 次失败后，从 1 秒起倍增、上限 5 分钟，成功一次清零设备计数。
- 设备注册 `begin`/`complete`：按来源各 20 次，另有未认证全局 600 次/分钟预算；`complete` 连续失败 10 次后按来源退避。
- 信令中继：每设备 30 次入房/分钟、最多同时保留 16 个活跃房间；每个房间最多 2 个端点，房满返回 429 `RATE_LIMITED`。
- 设备 WebSocket：信令发送与接收各 300 条/分钟，超限只回错误不关连接；信令大小仍受 64 KiB 帧上限约束（offer/answer 最多 32 个 candidate，会话 ID/指纹/原因等字段有长度上限）；未知帧类型直接丢弃，不再写 KV；presence 每分钟最多新增 64 个订阅，表满 32 时淘汰最早过期项，并向被淘汰的一方补发 `peer_online:false`。

6 位配对码的格式与既有客户端流程保持不变（生成码仍由 shard 随机分配，自定义码续期也计入配额）。按来源限流依赖上面的可信地址头：若攻击者能从大量不同地址发起请求，只能靠全局预算和设备侧退避兜底，这属于残余风险。

健康检查只探 `/v1/health`（进程存活），不校验 DO 存储；存储只读或损坏时它仍可能报 healthy，排查时请直接打一次注册/配对接口。

## 架构

```text
控制端                                   被控端
nyadesk-ui ── IPC(control+media) ── nyadesk-net ◀──QUIC/UDP(P2P)──▶ nyadesk-net ── IPC ── nyadesk-host
                                        │                                  │
                                        └──────── WS 信令 ── Worker ────────┘
```

| 组件 | 语言 | 形态 | 职责 |
| --- | --- | --- | --- |
| `nyadesk-net` | Go | 每图形会话一个守护进程 | 信令客户端、STUN/打洞、QUIC 会话、本地 IPC 服务 |
| `nyadesk-core` | Rust | cdylib + rlib | 屏幕捕获、H.264 编解码、输入注入、C ABI |
| `nyadesk-host` | Rust | 被控端守护进程 | 经 IPC 接入 net；采集→编码→推帧；收输入→注入 |
| `nyadesk-ui` | Flutter/Dart | 控制端 GUI | 设备/配对码、远程画面、键鼠转发、设置 |
| `nyadesk-signal` | TypeScript | Cloudflare Worker + DO | 设备注册、配对码、在线状态、信令转发 |

Flutter 客户端通过 C ABI 调用 Rust 媒体核心解码，把画面逐帧贴到会话页；Windows 被控端使用 DXGI 捕获，编码后送往网络进程，并在获准的会话中通过 SendInput 注入键鼠。一个桌面端既能发起协助，也能作为被控端接收协助。整个桌面端只由 Dart、Go 与 Rust 三种语言构成，没有 C++ 中间层。

### 连接建立

两端按固定阶梯尝试建立会话，任一步成功即停止：

1. **普通 P2P 打洞** — 双方向彼此的候选地址互发 UDP 探测，NAT 宽松时一步直连。
2. **端口预扫射** — 探测超时后，先向对端公网 IP 的一个端口窗口（默认每个观测端口上下各 1024）各发一个探测包，再重试一轮。这一步对付的是「对称型 NAT / 运营商 CGNAT，源端口每次都换」：包本身到不了对端，但本地 NAT 已经放行那个地址段，对方随后从任意端口发来的包就能进来。设 `NYADESK_DISABLE_SPRAY=1` 可关闭该段。
3. **中继** — 两端都打不通时改走信令服务的中继通道，加密方式与 P2P 相同，代价是延迟与带宽。
4. **失败** — 三段都不通才向用户报错。

带配对码发起连接时，被控端不再弹「是否允许控制」：配对码由被控端屏幕产生，能读到它就等于本机有人在场。只带设备 ID、不带配对码的连接仍然需要本机确认。

### 安全

设备身份基于本地生成的 Ed25519 密钥；会话使用 QUIC / TLS 1.3 并校验对端身份与证书指纹。信令服务参与设备注册和身份信息交换、能看到连接元数据，因此应使用可信的信令服务并为跨设备部署启用 HTTPS。仅观看与远程控制是不同的会话权限，能看到画面不代表获得输入权限。首次连接的信任假设见 [安全模型](apps/desktop/docs/security.md#2-信任假设)。

## 仓库结构

```
apps/
├── nyadesk_ui/  唯一的 Flutter 工程：桌面与移动共用一套页面，外加各自的平台宿主
├── desktop/     桌面壳与打包脚本（Rust 窗口层在 shell/，媒体核心在 core，Go net 在 network）
├── core/        Rust 媒体核心、C ABI 与被控端进程（core/ 与 host/ 两个 crate）
├── network/     Go 网络进程、IPC、信令、STUN、打洞、QUIC 与中继
├── server/      Cloudflare Worker 信令与中继服务（SQLite Durable Objects）
└── android/     Android/iOS 原生宿主：Kotlin 模块 + 嵌入式 Go 引擎（JNI 入口由 Go 直接导出）
```

- [`apps/nyadesk_ui/`](apps/nyadesk_ui/) 唯一的 Flutter 工程。`lib/` 根下是与平台无关的共享代码（`navigation.dart` 导航外壳与注册表、`design.dart` 主题与基础组件、`strings.dart` 四语文案、`devices.dart` 设备与协助、`session.dart` 会话框架、`settings.dart` 设置页骨架），`lib/desktop/` 与 `lib/mobile/` 是两端的平台适配层，`windows/` `linux/` `macos/` `android/` `ios/` 是各自的平台宿主。
- [`apps/network/`](apps/network/) Go 网络进程、IPC、信令、STUN、打洞、QUIC 与中继；`mobile/capi` 同时是移动端的 Go 引擎（含 JNI 导出）。
- [`apps/core/`](apps/core/) Rust 媒体核心、C ABI 与被控端进程。
- [`apps/server/src/`](apps/server/src/) Worker 路由、设备、配对与中继 DO。
- [`apps/android/app/`](apps/android/app/) Android 原生模块：会话、持久化、共享、输入与解码。

### 一套界面，两个外壳

桌面与移动的页面只写一次，全部在 `apps/nyadesk_ui/lib`：两端的入口是 `lib/desktop/main.dart` 与 `lib/mobile/main.dart`，`lib/main.dart` 按平台分发，所以 `flutter build windows` 与 `flutter build apk` 用的是同一个工程。

界面外观按 9c89511 的基线逐像素保留：桌面是 208px 深色侧栏 + 品牌字 + 分组标题 + 底部信令状态，移动是底部四页签。外壳与导航在 `navigation.dart` 的 `SharedHome`（`NavigationStyle.sidebar` / `NavigationStyle.tabs`），页面级组件在 `design.dart`。

新增页面时，在 `lib/` 写一次共享实现，再在 `lib/desktop/app/shell.dart` 与 `lib/mobile/src/screens/home_shell.dart` 各传一个工厂函数。平台差异（分享、通知、窗口控制）通过构造参数注入，不复制页面。

## 从源码构建

### 桌面端（Windows / Linux / macOS）

桌面与移动共用一份 Flutter 工程（`apps/nyadesk_ui/`），三个桌面平台共用同一套页面。构建前准备：

| 依赖 | 要求 |
| --- | --- |
| Flutter | 3.44+（Dart 3.12.2+，以 `apps/nyadesk_ui/pubspec.yaml` 的 `environment` 为准），先 `flutter config --enable-windows-desktop --enable-linux-desktop --enable-macos-desktop` |
| 平台工具链 | Windows：Visual Studio 2022 的「使用 C++ 的桌面开发」；Linux：`clang` `cmake` `ninja-build` `pkg-config` `libgtk-3-dev` `libblkid-dev` `liblzma-dev`；macOS：Xcode 命令行工具与 CocoaPods |
| Rust | stable 工具链（`x86_64-pc-windows-msvc` / `x86_64-unknown-linux-gnu` / `aarch64-apple-darwin`） |
| Go | 与 `apps/network/go.mod` 匹配的版本 |
| FFmpeg、libclang | Windows 需要 FFmpeg 9.1 x64 **LGPL shared** 开发包与 `libclang.dll`（`bindgen` 用），见下文 |

Windows 上从源码起一个开发实例（Git Bash）：

```bash
cd apps/desktop
cargo build --manifest-path ../core/Cargo.toml -p nyadesk-core -p nyadesk-host
(cd ../network && go build -o ../desktop/target/debug/nyadesk-net.exe ./cmd/nyadesk-net)
cargo build --manifest-path shell/Cargo.toml        # 原生壳，先于 flutter build
(cd ../nyadesk_ui && flutter run -d windows)         # 起 Flutter 壳
```

窗口层是 `apps/desktop/shell` 里的 Rust 程序，不是 Flutter 的 C++ runner：它用 Flutter 的 embedding C API 自己创建窗口，`apps/nyadesk_ui/windows` 下只有 `CMakeLists.txt` 与 `flutter/`，没有 `runner/`。`flutter build windows` 因此不产出 exe，只产出 `data/`、`flutter_windows.dll` 等引擎文件，安装步骤把 `shell/target/release/nyadesk.exe` 放进去。壳在 exe 所在目录（或 `NYADESK_BIN_DIR` 指定的目录）里找 `nyadesk-net.exe` 与 `nyadesk-host.exe`；想得到可分发的完整目录，直接用 `bash scripts/dist.sh`。

FFmpeg 与 libclang 的 Windows 准备方式不变：

```bash
export FFMPEG_DIR="$(cygpath -w "$LOCALAPPDATA/Programs/NyaDeskTools/ffmpeg")"
export PATH="$(cygpath -u "$FFMPEG_DIR")/bin:$PATH"
python -m pip install libclang
export LIBCLANG_PATH="$(python -c 'from pathlib import Path; import clang; print(Path(clang.__file__).resolve().parent / "native")')"
```

同一台机器手动联调时，先启动本地信令，再开两个终端分别运行（不同的 `NYADESK_PROFILE` 会隔离设备身份与 IPC 端点）：

```bash
NYADESK_PROFILE=host-dev bash apps/desktop/scripts/dist.sh && ./apps/desktop/dist/NyaDesk/nyadesk.exe
```

### Linux / macOS

两个平台都走 Flutter，不再需要 Qt 或桌面端 CMake 工程：

```bash
# Ubuntu 24.04 x64 → dist/nyadesk_<版本>_amd64.deb
cd apps/desktop && bash scripts/dist-linux.sh

# macOS（需要 Xcode 与 CocoaPods）→ dist/NyaDesk-<版本>-macos-<arch>.dmg / .zip
cd apps/desktop && bash scripts/dist-macos.sh
```

Linux 的 `.deb` 由脚本自行组装（`/usr/lib/nyadesk` 放 Flutter bundle，`/usr/bin/nyadesk` 是软链），依赖用 `dpkg-shlibdeps` 自动计算。X11／Wayland／macOS 的授权步骤与当前限制见[跨平台开发与验证](apps/desktop/docs/desktop-portability.md)。

### Android

要求 Flutter 3.44.4（Dart 3.12.2）、JDK 17（AGP 适配；JDK 21 亦可，不要用 JDK 25+）、与 `apps/network/go.mod` 匹配的 Go 工具链；Android SDK Platform 35/36、Build Tools 35.0.0+、NDK `28.2.13676358`，并设置 `ANDROID_HOME`。JNI 层由 Go 的 cgo 直接导出，不再需要 CMake 或 C 源文件。

```powershell
git clone https://github.com/bilicapr/NyaDesk.git
cd NyaDesk\apps\android
.\scripts\build-go-net.ps1     # 交叉编译 Go 引擎（自动使用 ..\network）
.\scripts\package-debug.ps1    # 测试、打包 APK 及 SHA-256 到 dist/
```

第一个脚本构建三个架构的 Go 网络库，第二个运行 Kotlin 单元测试、Flutter 分析和测试并生成带版本号的 APK；两个脚本都会去 `apps/nyadesk_ui` 取 Flutter 工程。Linux 或 macOS 上对应使用 `bash scripts/build-go-net.sh` 与 `gradlew :app:testDebugUnitTest`，再在 `apps/nyadesk_ui` 下 `flutter build apk --release --split-per-abi`。

### iOS

使用 Apple Silicon Mac、完整 Xcode，最低 iOS 16.0。iOS 与 Android 共用 Flutter 界面，当前为控制端（接收 H.264 画面、触控与键盘输入），本机屏幕共享尚在开发。

```bash
cd apps/android
GO_NET_DIR=../network bash scripts/build-ios-net.sh
cd ../nyadesk_ui
flutter pub get --enforce-lockfile
flutter build ios --simulator --debug --no-pub   # 模拟器产物
flutter build ios --debug --no-codesign --no-pub # 未签名真机构建
```

构建脚本用 `BridgeSmoke.swift` 验证 Swift 到 Go 的链接并生成 `dist/ios/NyaDeskNet.xcframework`。真机运行前在 Runner 中选择自己的开发团队和 Bundle ID。模拟器构建只验证可编译、可链接；实际配对、画面与输入需真机验收。

## 测试与打包

在 `apps/desktop/` 下运行（Git Bash；`cargo`、`go`、`flutter` 在 `PATH` 中）：

| 命令 | 用途 |
| --- | --- |
| `make test` | 依次运行 `cargo test --workspace`（`apps/core`）、`go test ./...`（`apps/network`）、`flutter test`（`apps/nyadesk_ui`）与 `npm test`（`apps/server` 的 `tsc --noEmit`）；也可用 `make test-core` / `test-network` / `test-ui` / `test-server` 单跑。 |
| `make dist` | Windows **Release**：`cargo build --locked --release -p nyadesk-core -p nyadesk-host` 与 Rust 壳 `shell/`、`go build -trimpath -ldflags "-s -w"` 生成 `nyadesk-net.exe`、`flutter build windows --release`，再由 `scripts/dist.sh` 打 ZIP、`scripts/make-installer.sh` 打安装器。 |
| `make e2e` | 本机启动 Worker、两个网络进程和一个被控进程，用 `net-cli` 验证配对、连接协商、QUIC 与视频帧接收（`scripts/e2e-local.sh`）。 |
| `make e2e-input` | 同上并加 `--dry-run-input` / `--input-test`，只验证输入事件到达被控端（被控进程只记录，不注入本机）。 |
| `make linux` / `make macos` | 调用 `scripts/dist-linux.sh` / `scripts/dist-macos.sh`，脚本自建全部产物（见下文）。 |
| `make installer` | 只运行 `scripts/make-installer.sh`（需要已有 `dist/NyaDesk`）。 |
| `make server-dev` | 在 `apps/server` 运行 `npm run dev`（wrangler，端口 8787）。 |

`scripts/e2e-local.sh` 里旧的 `E2E_UI=1` 分支（Qt 客户端截图）已随 Qt 客户端一起删除，现在传入会直接报错退出；UI 回归请用 `flutter test` 与 Flutter 应用实机检查。历史说明：e2e 的两个入口本轮未复验，运行前需在 `apps/server/` 执行 `npm ci`，退出占用 `8787` 的本地开发服务，并保持 Windows 图形会话登录且解锁；测试日志写入 `logs/e2e/`。运行 `make test` 前请确认 `PATH` 上有 Rust、Go、Flutter 与 Node。

| 产物 | 内容 |
| --- | --- |
| `dist/NyaDesk-Setup-<版本>.exe` | Inno Setup 离线安装包（Windows x64）。 |
| `dist/NyaDesk-win64-<版本>.zip` | Windows x64 便携包。 |
| `dist/NyaDesk-<版本>-macos-<arch>.dmg` / `.zip` | macOS 包（由 `dist-macos.sh` / Mac 构建机产出）。 |
| `dist/nyadesk_<版本>_amd64.deb` | Ubuntu 24.04 x64 安装包。 |

### 一条命令打全平台（推荐）

`apps/desktop/scripts/release-all.ps1` 把四个平台的打包串起来，连不上的构建机自动跳过并在结尾说明原因，不会卡住整轮发布：

```powershell
# 全平台（Windows 本机 + WSL 里的 Ubuntu 包 + Mac 构建机上的 macOS 包 + Android APK）
pwsh apps/desktop/scripts/release-all.ps1

# 只打其中几个 / 只看计划
pwsh apps/desktop/scripts/release-all.ps1 -Targets windows,android
pwsh apps/desktop/scripts/release-all.ps1 -DryRun

# 打完直接发 Release（草稿 → 上传 → 校验 → 发布）
pwsh apps/desktop/scripts/release-all.ps1 -Publish
```

各平台的构建入口也可以单独调用：

| 平台 | 入口 | 依赖与跳过条件 |
| --- | --- | --- |
| Windows | 脚本内联：`go`（`apps/network`）→ `cargo`（`apps/core` 的 core/host）→ `cargo`（`apps/desktop/shell` 的 `nyadesk.exe`）→ `flutter build windows --release` → `dist.sh` → `make-installer.sh` | 需要 `go`、`cargo`、Flutter（`-FlutterPath`，默认 `C:\flutter\bin\flutter.bat`）、Git Bash、Inno Setup 6（`ISCC.exe` 在 `PATH` 或默认安装目录）。不再需要 `QTDIR`/`-QtDir`/CMake/`windeployqt`。 |
| Ubuntu 24.04 x64 | `scripts/build-linux-wsl.sh`（在 WSL 里跑） | 需要名为 `Debian-13` 的 WSL 发行版（`-WslDistro` 可改），能应答 `wsl -- true`；缺的 apt 包会自动装 |
| macOS `<arch>` | `scripts/build-macos-remote.py` | 需要 `python`（含 `paramiko`）与 SSH **密钥** 认证：`--identity`/`MAC_IDENTITY`（默认 `~/.ssh/id_ed25519`、`id_ecdsa`、`id_rsa`，否则用 ssh-agent；口令只由 ssh-agent 或 `MAC_KEY_PASSPHRASE` 提供）。主机密钥必须已在 `~/.ssh/known_hosts`（或 `--known-hosts`/`MAC_KNOWN_HOSTS`）；首次连接用 `MAC_HOST_FINGERPRINT=SHA256:...` 显式钉住。不再读取 `MAC_PASS`。`MAC_HOST` 默认 `192.168.31.234`；不可达、主机密钥不可信或登录被拒按「跳过」处理，产物按 `uname -m` 命名，下载后本地比对远端 SHA-256 才落盘 |
| Android | `scripts/build-go-net.ps1` + `package-debug.ps1` | 需要 Flutter（`-FlutterPath`）、JDK、Android SDK |

脚本按 `apps/desktop/VERSION` 里的版本号（当前 `0.3.5`）归档产物，写到 `dist/BUILD-REPORT-<版本>.txt`（含每个包的字节数与 SHA-256）。退出码：`0` 全部成功，`1` 有失败，`2` 全部被跳过。`-Publish` 调用的 `scripts/publish-release.ps1` 先建草稿、逐个上传并复核，全部 `uploaded` 后才发布，只附加本轮真实产出的文件。

### 为非开发机打包 Release 版

`make dist` 现在本身就是 Release 流程：Rust（core/host 与壳）用 `--release`，Go 用 `-trimpath -ldflags "-s -w"`，Flutter 用 `flutter build windows --release`，`dist.sh` 从 `apps/nyadesk_ui/build/windows/x64/runner/Release` 取引擎并按 `CONFIG=Release` 打包，`make-installer.sh` 生成安装器。不再需要 `CONFIG=Release` 覆盖、`windeployqt` 或手工补 `target/release`。直接运行：

```bash
cd apps/desktop
make dist
```

### 打包 Ubuntu 24.04 x64 安装版

在 Ubuntu 24.04 x64 上准备 Flutter Linux 桌面构建依赖（`clang` `cmake` `ninja-build` `pkg-config` `libgtk-3-dev` `libblkid-dev` `liblzma-dev`）、Rust、Go 与 `dpkg-dev`、`file`，在 `apps/desktop/` 下运行 `bash scripts/dist-linux.sh`（不再需要 Qt 6 或 `make dist`）。脚本构建 Release 程序、组装 Flutter bundle 与 Go/Rust 进程并由 `dpkg-shlibdeps` 计算依赖，生成 `dist/nyadesk_<版本>_amd64.deb`。GitHub Actions 的 Unix desktop 工作流也会生成并验证此安装包。

## 常见问题

| 现象 | 建议检查 |
| --- | --- |
| 显示 **信令离线** 或找不到对方 | 确认双方填写的是同一个服务地址，避免两台电脑都使用默认回环地址。先检查 `/v1/health`，再从调试日志检查注册和 WebSocket 是否成功。 |
| 能看到对方在线，但连接超时 | 查看日志里失败的是候选地址探测、QUIC 握手还是中继。检查双方防火墙和 UDP 连通性；使用 VPN/TUN 时留意路由策略。 |
| 提示配对码无效或已过期 | 请被控端确认当前验证码，必要时点 **立即刷新**。若控制端在 **收藏设备** 保存过验证码，也要更新或清除旧值。 |
| 连接成功但不能操作 | 先确认被控端没有选择 **仅观看**。Windows 锁屏、UAC 安全桌面和权限更高的程序可能限制采集或输入；客户端运行在登录后的图形会话中，不是系统服务。 |
| 黑屏、卡顿或画质不稳定 | 保持被控端桌面解锁，尝试切回 H.264 并降低分辨率、帧率或码率。在远程窗口查看延迟、解码帧率和 **调试** 日志。 |
| 本地守护进程未连接或提示缺少 DLL | 便携版应完整解压；源码构建请在 `apps/desktop/` 执行 `make dist`（或至少构建 `apps/desktop/shell` 的 `nyadesk.exe`、`apps/core` 的 `nyadesk-host.exe` 与 `apps/network` 的 `nyadesk-net.exe`，把两个 exe 放到 `nyadesk.exe` 同目录或 `NYADESK_BIN_DIR` 指定的目录），并检查 `FFMPEG_DIR` 和 `PATH`。非开发机应使用 Release 构建。 |

### 配置和日志位置

- Windows 默认网络配置与设备身份位于 `%APPDATA%\NyaDesk\`：`settings.json` 存放网络与协助设置，`device.json` 保存设备身份和认证材料，`peers.json` 保存对端身份记录。非默认 profile 的数据在 `profiles\<profile>\` 下。
- 桌面端日志位于 `%APPDATA%\NyaDesk\logs\`，也可在侧栏点击 **调试日志 → 导出 .log 文件**。反馈问题时请附两端版本、系统版本、复现步骤和脱敏后的连接日志，不要上传 `device.json`、访问令牌或验证码。
- 开启 **设置 → 网络 → P2P 优先使用实体网卡** 后，新建直连可能绕过 TUN，并把真实网络出口 IP 暴露给对端。仅在所在网络允许且知晓影响时使用。

## 开发文档

| 路径 | 内容 |
| --- | --- |
| [`apps/desktop/proto/protocol.md`](apps/desktop/proto/protocol.md) | 本地 IPC、信令和会话协议（HTTP 路由、WS 消息、字段与错误码）。 |
| [`apps/desktop/docs/architecture.md`](apps/desktop/docs/architecture.md) | 进程与模块边界。 |
| [`apps/desktop/docs/security.md`](apps/desktop/docs/security.md) | 身份和授权模型、信任假设。 |
| [`apps/desktop/docs/desktop-portability.md`](apps/desktop/docs/desktop-portability.md) | Linux / macOS 构建与授权。 |
| [`apps/desktop/docs/testing.md`](apps/desktop/docs/testing.md) · [`packaging.md`](apps/desktop/docs/packaging.md) · [`versions.md`](apps/desktop/docs/versions.md) | 分阶段验证记录、安装器与工具链参考。 |
| [`apps/desktop/docs/wayland.md`](apps/desktop/docs/wayland.md) | Linux Wayland 采集与输入设计。 |
| [`apps/server/src/`](apps/server/src/) | Worker 路由（`http/`）、设备（`device/`）、配对（`pairing/`）与中继实现。 |

设备 id 推导与 `apps/server/src/auth.ts` 的 `publicKeyIdentity` 必须与 `apps/network/internal/device` 逐位一致（45 bit、5 bit/字符、Base32 字母表），详见协议文档。

## License
[GPL-3.0](LICENSE) 发布。
