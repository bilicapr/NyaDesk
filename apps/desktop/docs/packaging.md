# 打包与分发

## 产物

在 `apps/desktop/` 下运行 `make dist`（Windows，Git Bash，Release）：

| 文件 | 说明 |
|---|---|
| `dist/NyaDesk-Setup-<version>.exe` | Windows 离线安装向导（Inno Setup） |
| `dist/NyaDesk-win64-<version>.zip` | 便携版压缩包 |
| `dist/NyaDesk/` | 未压缩的目录树（调试用） |
| `dist/nyadesk_<version>_amd64.deb` | Ubuntu 24.04 x64 安装包（`bash scripts/dist-linux.sh` 或 `make linux`，在 Linux 上构建） |
| `dist/NyaDesk-<version>-macos-<arch>.dmg` / `.zip` | macOS 包（`bash scripts/dist-macos.sh` 或 Mac 构建机） |

版本号唯一来源是 `apps/desktop/VERSION`（当前 `0.3.4`）；`dist.sh`、`make-installer.sh`、`dist-linux.sh`、`dist-macos.sh`、`release-all.ps1` 都从这里读取。

`make dist` 的步骤：`cargo build --locked --release -p nyadesk-core -p nyadesk-host`（`apps/core`）→ `cargo build --locked --release --manifest-path shell/Cargo.toml`（Rust 窗口壳 `nyadesk.exe`）→ `go build -trimpath -ldflags "-s -w"`（`apps/network/cmd/nyadesk-net` → `apps/core/target/release/nyadesk-net.exe`）→ `flutter build windows --release`（`apps/nyadesk_ui`，其 CMake install 步骤把 Rust 壳装进 runner 输出）→ `CONFIG=Release bash scripts/dist.sh` → `bash scripts/make-installer.sh`。

### Windows 安装与覆盖更新

用 Inno Setup 6.3 或更高版本的 `ISCC.exe` 编译 `scripts/installer/inno/nyadesk.iss`。若编译器不在 `PATH` 或默认安装位置，可在 Git Bash 设置 `ISCC`：

```bash
ISCC='C:/Program Files (x86)/Inno Setup 6/ISCC.exe' bash scripts/make-installer.sh
```

- 安装包默认装到 `C:\Program Files\NyaDesk`，需要管理员权限，提供开始菜单快捷方式和「已安装的应用」卸载入口。
- 更新时先从托盘退出 NyaDesk，再运行新安装包。不需要先卸载；之前使用自定义目录的旧版，首次迁移时请选择原目录。此后安装包自动沿用已有目录及同一个卸载登记。
- 从历史 QtIFW 旧版更新时（仅升级旧安装才会触发迁移逻辑），只有新卸载登记写入成功后，才清理当前用户及系统范围中名称、发布者、安装路径和旧卸载器均匹配的历史登记。不会运行旧卸载器、清空安装目录或修改 `%APPDATA%\NyaDesk`。不要逐个点击重复旧条目的「卸载」，因为它们可能指向同一个目录。

可以通过命令行进行无人值守安装或卸载（默认仍需管理员权限）：

```powershell
.\NyaDesk-Setup-<version>.exe /VERYSILENT /SUPPRESSMSGBOXES /NORESTART
& 'C:\Program Files\NyaDesk\unins000.exe' /VERYSILENT /SUPPRESSMSGBOXES /NORESTART
```

在 Git Bash 传 `/VERYSILENT` 等参数时，使用 `MSYS2_ARG_CONV_EXCL='*'` 避免路径转换。

### 图标与品牌资源

品牌位图与图标在 `apps/desktop/branding/`：

- `nyadesk.ico`（9 个尺寸，16–256）：`make-installer.sh` 通过 `/DSetupIcon` 传给 `nyadesk.iss`（`SetupIconFile`），也用于 Rust 壳的窗口/程序图标；
- `nyadesk.png`（512px）：Linux `.deb` 安装到 `/usr/share/icons/hicolor/512x512/apps/`；
- `nyadesk-128.png`、`nyadesk-64.png`：安装器图标位与 Flutter/移动端图标来源；
- Flutter 界面使用的品牌图在 `apps/nyadesk_ui/assets/logo.png` 与 `apps/nyadesk_ui/assets/images/nyadesk_logo.png`（在 `pubspec.yaml` 中声明）。

仓库根的 `LOGO.png` 是历史源图；Qt 时代的 `ui/assets/`、`ui/app.rc`、`ui/resources.qrc` 已移除。修改品牌图时同步更新 `apps/desktop/branding/` 与 `apps/nyadesk_ui/assets/`（以及各平台需要 ico/icns 的宿主资源），再重新 `make dist`。

### 包内容（zip 与安装器一致）

| 文件 | 说明 |
|---|---|
| `nyadesk.exe` | 桌面壳：Rust 窗口壳 + 内嵌 Flutter 引擎（根目录，由 `flutter build windows` 安装） |
| `flutter_windows.dll`、`data/` | Flutter Windows 引擎与 AOT 资源（`data/flutter_assets/`） |
| `D3Dcompiler_47.dll`、`dxcompiler.dll`（若存在） | Flutter 引擎的 ANGLE/D3D 依赖 |
| `msvcp140*.dll`、`vcruntime140*.dll`、`concrt140.dll` 等 | 应用本地 VC143 CRT（`dist.sh` 从 VS 可再发行目录复制） |
| `bin/nyadesk-net.exe` | 网络守护进程（Go） |
| `bin/nyadesk-host.exe` | 被控端（Rust） |
| `nyadesk_core.dll` | Rust 核心，与 `nyadesk.exe` 同目录（壳用 `dlopen` 加载） |
| `avcodec-*.dll`、`avutil-*.dll`、`swresample-*.dll`、`swscale-*.dll` | FFmpeg 运行时（硬解回退与软解） |

不再有 `platforms/`、`styles/`、`tls/`、`imageformats/`、`Qt6*.dll` 等 Qt/windeployqt 插件；`make dist` 默认即为 Release，无需再手工 `windeployqt --release`。

安装包和便携 ZIP 均不附带 `使用说明.txt`、`docs/` 或 `README.md`；文档保留在源码仓库。

## 安装与首次运行

安装前请从托盘退出 NyaDesk。只想试用时，可把便携版解压到单独目录。设备身份和配置独立存放在 `%APPDATA%\NyaDesk`。

1. 运行 `NyaDesk-Setup-*.exe`，或把便携 ZIP 解压到有写权限的目录。默认安装到 Program Files 时可能触发 UAC。
2. 首次运行 `nyadesk-net.exe` 时 Windows 防火墙会询问 UDP 入站，需允许。
   若误点拒绝，去“高级安全 Windows Defender 防火墙 → 入站规则”删除阻止规则。
3. 启动 `nyadesk.exe`，界面会自动启动随包的守护进程。

## 运行时布局

- 配置与身份：`%APPDATA%\NyaDesk\`（`device.json`、`settings.json`、`peers.json`）。
- 每个 profile 独立目录与 IPC 端点；多实例测试用不同 `--profile`。
- `nyadesk-net.exe --data-dir <path>` 可覆盖数据目录（测试用）。
- 壳在 `nyadesk.exe` 所在目录或 `NYADESK_BIN_DIR` 指定的目录查找 `nyadesk-net.exe` 与 `nyadesk-host.exe`。

### Windows：让 P2P 优先使用实体网卡

在 **设置 → 网络 → P2P 优先使用实体网卡** 打开选项后自动保存，无需重启；后续建立的会话使用新路径，已连接的会话保留原路径。该选项默认关闭，对应 `settings.json` 的 `"prefer_physical_udp": true`。

开启后，每个地址族的 STUN、UDP 打洞和直连 QUIC 共用绑定到实体网卡的 UDP 套接字，只公布实际绑定的本地地址。没有可用的实体默认路由或绑定失败时，仍走系统路由；信令和中继不绑定网卡。可在日志中查找 `p2p udp bound to physical interface` 或 `p2p physical interface unavailable`。

直连会向 STUN 服务和经信令交换候选的对端暴露真实网络出口。只在允许绕开本机 TUN 的网络上启用；受 VPN 锁网、防火墙、NAT 策略限制时不保证打洞成功。

## Linux 安装包与 macOS 开发构建

Ubuntu 24.04 x64 使用 `apt` 安装 `.deb`。`scripts/dist-linux.sh` 自行构建全部组件：Go 守护进程 `nyadesk-net`、`cargo build --locked --release -p nyadesk-core -p nyadesk-host`、Rust 壳 `shell/`、`flutter build linux --release`；组装到 `/usr/lib/nyadesk/`（`bin/nyadesk-net`、`bin/nyadesk-host`、`libnyadesk_core.so` 与 Flutter bundle 同目录），`/usr/bin/nyadesk` 为软链，图标装到 hicolor。依赖由 `dpkg-shlibdeps` 自动计算，回退列表为 GTK3/GLib 等基础库，`Recommends: pipewire, xdg-desktop-portal`。不再需要 Qt 6。使用同一个 `nyadesk` 包名覆盖更新，用户配置独立保存在当前用户的数据目录。每次发布都将 Linux `.deb` 与同版本的 Windows 安装包和便携 ZIP 上传到 GitHub Release。[Linux 打包方式](../../../README.md#打包-ubuntu-2404-x64-安装版)

macOS 继续提供源码开发预览：`scripts/dist-macos.sh` 用 `cargo build --locked --release`（core/host）、Rust 壳与 `flutter build macos --release` 构建 `NyaDesk.app`，打包为 `dist/NyaDesk-<version>-macos-<arch>.dmg` 与 `.zip`；无签名证书的 dmg 会被脚本拒绝。`scripts/release-all.ps1` 通过 SSH 密钥（不再使用密码）在 Mac 构建机上运行该脚本并回传产物。[跨平台开发与验证](desktop-portability.md)

## 桌面语言与外观

在 **设置 → 常规** 切换简体中文、繁體中文、English 或日本語，以及浅色／深色外观。两项默认跟随系统，切换无需重启；不支持的系统语言回退到 English。界面文案与外观全部在 Flutter 工程内（`apps/nyadesk_ui/lib/strings.dart`、`design.dart`），随 AOT 资源打包，不再有 Qt 翻译 `.qm` 或 Qt 对话框资源。

网络页的有效文本在停止输入或离开输入框后自动写入配置，选项开关即时保存。修改信令服务器会重新连接信令；STUN 和网卡选择用于后续新建的会话。

## 许可注意

- openh264 由 Cisco 提供二进制分发许可，源码编译遵循 BSD-2；分发前确认 AVC 专利义务。
- x264 为 GPL，不进入默认构建。
- Flutter 引擎与 Dart 包遵循各自许可（BSD 等）；Rust crates、Go 模块与 TypeScript 依赖的许可随源码清单保留。
- 不再分发 Qt6 运行库，因此 Qt6 的 LGPLv3 动态链接义务不再适用。
