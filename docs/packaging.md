# 打包与分发

## 产物

```bash
make dist
```

| 文件 | 说明 |
|---|---|
| `dist/NyaDesk-Setup-<version>.exe` | **安装向导**（Qt Installer Framework，约 60MB） |
| `dist/NyaDesk-win64.zip` | 便携版压缩包 |
| `dist/NyaDesk/` | 未压缩的目录树（调试用） |

### 安装向导（Qt Installer Framework）

双击 `NyaDesk-Setup-0.1.0.exe` 进入标准向导：欢迎页 → 安装文件夹（默认
`C:\Program Files\NyaDesk`，可改）→ 安装进度 → 完成（可勾选运行 NyaDesk）。
需要管理员权限（UAC），与常见桌面软件一致。
目录结构与常见安装包一致：主程序 `nyadesk.exe`、Qt 运行库与维护工具在根目录，
`bin\` 下放 `nyadesk-net.exe` / `nyadesk-host.exe`；程序启动时自动拉起 bin 下的服务。

安装后提供：

- 开始菜单与桌面快捷方式 `NyaDesk.lnk` → `nyadesk.exe`（主控端）
- 开始菜单 `卸载 NyaDesk.lnk` → `NyaDeskMaintenance.exe`（卸载/更新维护工具）
- 「应用和功能」中的 NyaDesk 卸载项

- 中文界面依赖 QtIFW **4.8.1+**（4.7 不带 zh_CN 翻译）。`scripts/make-installer.sh`
  会按版本号选最新的 QtIFW；缺失时回退到 aqt 安装 4.7（此时界面为英文）。
- 跨平台：同一套 `scripts/installer/qifw/` 配置在 Linux 上用该平台的
  `binarycreator` 运行，即产出 Linux 安装器（输出 `NyaDesk-Setup-<version>.run`）。

命令行（无人值守）：

```
NyaDesk-Setup-0.1.0.exe --root C:/path --accept-licenses --confirm-command --default-answer install
C:/path/NyaDeskMaintenance.exe --confirm-command purge
```

注意：在 Git Bash 传参时加 `MSYS2_ARG_CONV_EXCL='*'`，避免 `/S` 一类参数被转成路径。

安装器配置在 `scripts/installer/qifw/`：`config/config.xml`（产品名、版本、图标、
翻译）、`packages/org.nyadesk.app/meta/`（包描述与安装脚本：快捷方式、Linux 可执行权限）。

### 图标

图标源文件是仓库根目录的 `LOGO.png`，生成产物在 `ui/assets/`：

- `nyadesk.ico`（9 个尺寸，16–256）：编译进 `nyadesk.exe`（`ui/app.rc`），
  安装器应用图标（`config/nyadesk.ico`）
- `nyadesk.png`（512px）：通过 `ui/resources.qrc` 作为 Qt 窗口/对话框图标；
  安装器 Linux 图标
- `nyadesk-128.png`：安装器 Logo 配置位

重新生成（改了 LOGO.png 后）：

```bash
python -c "from PIL import Image; im=Image.open('LOGO.png'); im.save('ui/assets/nyadesk.ico', sizes=[(s,s) for s in (16,20,24,32,40,48,64,128,256)]); im.resize((512,512)).save('ui/assets/nyadesk.png'); im.resize((128,128)).save('ui/assets/nyadesk-128.png')"
make ui dist
```

### 包内容（zip 与安装器一致）

| 文件 | 说明 |
|---|---|
| `nyadesk.exe` | 主控端（Qt6，根目录） |
| `bin/nyadesk-net.exe` | 网络守护进程（Go） |
| `bin/nyadesk-host.exe` | 被控端（Rust） |
| `nyadesk_core.dll` | Rust 核心（捕获/编解码/注入） |
| `platforms/`、`styles/`、`tls/`、`imageformats/` 等 | windeployqt 部署的 Qt 插件 |
| `Qt6*.dll`、`vc_redist` 相关 DLL | Qt 运行库 |
| `docs/`、`使用说明.txt` | 文档 |

`make dist` 依赖 `make deploy`（windeployqt）。当前 dist 使用 Debug 配置（体积较大）；
后续若切换 Release，需要同步调整 CMake 的 cargo 产物路径（见根 `CMakeLists.txt` 注释）。

## 安装与首次运行

**0.2.5 版本说明**：本构建是包含最新客户端改造的 0.2.5 安装包，版本号低于 0.2.14；离线安装器不再强制结束现有进程或递归清理旧安装目录。若已装 0.2.14，请从托盘退出，先使用旧版卸载程序，再运行 0.2.5 安装包；只想试用可将便携包解压到新目录。设备身份与配置位于安装目录之外（`%APPDATA%\NyaDesk`）。

1. 运行 `NyaDesk-Setup-*.exe`，或解压 zip 到任意目录（都不需要管理员权限）。
2. 首次运行 `nyadesk-net.exe` 时 Windows 防火墙会询问 UDP 入站，需允许。
   若误点拒绝，去“高级安全 Windows Defender 防火墙 → 入站规则”删除阻止规则。
3. 被控端与主控端都需要先运行 `nyadesk-net.exe`（`--profile` 默认 `default`）。

## 运行时布局

- 配置与身份：`%APPDATA%\NyaDesk\`（`device.json`、`settings.json`、`peers.json`）。
- 每个 profile 独立目录与 IPC 端点；多实例测试用不同 `--profile`。
- `nyadesk-net.exe --data-dir <path>` 可覆盖数据目录（测试用）。

### Windows：让 P2P 优先使用实体网卡

在 **设置 → 网络 → P2P 优先使用实体网卡** 打开选项后自动保存，无需重启；后续建立的会话使用新路径，已连接的会话保留原路径。该选项默认关闭，对应 `settings.json` 的 `"prefer_physical_udp": true`。

开启后，每个地址族的 STUN、UDP 打洞和直连 QUIC 共用绑定到实体网卡的 UDP 套接字，只公布实际绑定的本地地址。没有可用的实体默认路由或绑定失败时，仍走系统路由；信令和中继不绑定网卡。可在日志中查找 `p2p udp bound to physical interface` 或 `p2p physical interface unavailable`。

直连会向 STUN 服务和经信令交换候选的对端暴露真实网络出口。只在允许绕开本机 TUN 的网络上启用；受 VPN 锁网、防火墙、NAT 策略限制时不保证打洞成功。

## Linux（草稿，未实机验证）

- 需要系统提供 `libpipewire-0.3-dev`、`pkg-config`、SPA 头文件；X11 需要 `libxcb` 开发包。
- 控制端 Qt 构建方式与 Windows 相同（CMake），运行时需要 PipeWire/portal 的桌面会话。
- 安装器：在 Linux 上安装 QtIFW（`binarycreator`），把 Linux 产物放进
  `dist/NyaDesk/` 后运行 `scripts/make-installer.sh`，产出 `.run` 安装器；
  `installscript.qs` 已处理 Linux 可执行权限与 `.desktop` 快捷方式。
- 未验证前不要把 Linux 包标为可用。

## 桌面语言与外观

在 **设置 → 常规** 切换简体中文、繁體中文、English 或日本語，以及浅色／深色外观。两项默认跟随系统，切换无需重启；不支持的系统语言回退到 English。应用和 Qt 对话框的语言资源随主程序打包。

网络页的有效文本在停止输入或离开输入框后自动写入配置，选项开关即时保存。修改信令服务器会重新连接信令；STUN 和网卡选择用于后续新建的会话。

## 许可注意

- openh264 由 Cisco 提供二进制分发许可，源码编译遵循 BSD-2；分发前确认 AVC 专利义务。
- x264 为 GPL，不进入默认构建。
- Qt6 动态链接，随包分发 Qt 运行库需遵守 LGPLv3 条款（提供替换方式说明）。
