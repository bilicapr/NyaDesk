# 打包与分发

## 产物

```bash
make dist
```

| 文件 | 说明 |
|---|---|
| `dist/NyaDesk-Setup-<version>.exe` | Windows 离线安装向导（Inno Setup） |
| `dist/NyaDesk-win64-<version>.zip` | 便携版压缩包 |
| `dist/NyaDesk/` | 未压缩的目录树（调试用） |
| `dist/nyadesk_<version>_amd64.deb` | Ubuntu 24.04 x64 安装包 |

### Windows 安装与覆盖更新

用 Inno Setup 6.3 或更高版本的 `ISCC.exe` 编译 `scripts/installer/inno/nyadesk.iss`。若编译器不在
`PATH` 或默认安装位置，可在 Git Bash 设置 `ISCC`：

```bash
ISCC='C:/Program Files (x86)/Inno Setup 6/ISCC.exe' bash scripts/make-installer.sh
```

- 安装包默认装到 `C:\Program Files\NyaDesk`，需要管理员权限，提供开始菜单快捷方式和「已安装的应用」卸载入口。
- 更新时先从托盘退出 NyaDesk，再运行新安装包。不需要先卸载；之前使用自定义目录的旧版，首次迁移时请选择原目录。此后安装包自动沿用已有目录及同一个卸载登记。
- 从 QtIFW 旧版更新时，只有新卸载登记写入成功后，才清理当前用户及系统范围中名称、发布者、安装路径和旧卸载器均匹配的历史登记。不会运行旧卸载器、清空安装目录或修改 `%APPDATA%\NyaDesk`。不要逐个点击重复旧条目的「卸载」，因为它们可能指向同一个目录。

可以通过命令行进行无人值守安装或卸载（默认仍需管理员权限）：

```powershell
.\NyaDesk-Setup-<version>.exe /VERYSILENT /SUPPRESSMSGBOXES /NORESTART
& 'C:\Program Files\NyaDesk\unins000.exe' /VERYSILENT /SUPPRESSMSGBOXES /NORESTART
```

在 Git Bash 传 `/VERYSILENT` 等参数时，使用 `MSYS2_ARG_CONV_EXCL='*'` 避免路径转换。

### 图标

图标源文件是仓库根目录的 `LOGO.png`，生成产物在 `ui/assets/`：

- `nyadesk.ico`（9 个尺寸，16–256）：编译进 `nyadesk.exe`（`ui/app.rc`），
  安装器应用图标
- `nyadesk.png`（512px）：通过 `ui/resources.qrc` 作为 Qt 窗口/对话框图标；
  安装器 Linux 图标
- `nyadesk-128.png`：安装器 Logo 配置位

重新生成（改了仓库根的 LOGO.png 后，在 `apps/desktop/` 下运行）：

```bash
python -c "from PIL import Image; im=Image.open('../../../LOGO.png'); im.save('ui/assets/nyadesk.ico', sizes=[(s,s) for s in (16,20,24,32,40,48,64,128,256)]); im.resize((512,512)).save('ui/assets/nyadesk.png'); im.resize((128,128)).save('ui/assets/nyadesk-128.png')"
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

安装包和便携 ZIP 均不附带 `使用说明.txt`、`docs/` 或 `README.md`；文档保留在源码仓库。

Windows 上 `make dist` 默认出 Debug 包。正式分发使用 Release 构建。[Windows Release 打包流程](../../../README.md#为非开发机打包-release-版)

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

### Windows：让 P2P 优先使用实体网卡

在 **设置 → 网络 → P2P 优先使用实体网卡** 打开选项后自动保存，无需重启；后续建立的会话使用新路径，已连接的会话保留原路径。该选项默认关闭，对应 `settings.json` 的 `"prefer_physical_udp": true`。

开启后，每个地址族的 STUN、UDP 打洞和直连 QUIC 共用绑定到实体网卡的 UDP 套接字，只公布实际绑定的本地地址。没有可用的实体默认路由或绑定失败时，仍走系统路由；信令和中继不绑定网卡。可在日志中查找 `p2p udp bound to physical interface` 或 `p2p physical interface unavailable`。

直连会向 STUN 服务和经信令交换候选的对端暴露真实网络出口。只在允许绕开本机 TUN 的网络上启用；受 VPN 锁网、防火墙、NAT 策略限制时不保证打洞成功。

## Linux 安装包与 macOS 开发构建

Ubuntu 24.04 x64 使用 `apt` 安装 `.deb`。包内包括客户端、Rust 核心、两个辅助进程、字体和应用菜单入口，Qt 和 PipeWire 库由系统包提供。使用同一个 `nyadesk` 包名覆盖更新，用户配置独立保存在当前用户的数据目录。每次发布都将 Linux `.deb` 与同版本的 Windows 安装包和便携 ZIP 上传到 GitHub Release。[Linux 打包方式](../../../README.md#打包-ubuntu-2404-x64-安装版)

macOS 继续提供源码开发预览。Wayland 被控端在用户图形会话内通过 PipeWire 和桌面 portal 请求共享权限。[跨平台开发与验证](desktop-portability.md)

## 桌面语言与外观

在 **设置 → 常规** 切换简体中文、繁體中文、English 或日本語，以及浅色／深色外观。两项默认跟随系统，切换无需重启；不支持的系统语言回退到 English。应用和 Qt 对话框的语言资源随主程序打包。

网络页的有效文本在停止输入或离开输入框后自动写入配置，选项开关即时保存。修改信令服务器会重新连接信令；STUN 和网卡选择用于后续新建的会话。

## 许可注意

- openh264 由 Cisco 提供二进制分发许可，源码编译遵循 BSD-2；分发前确认 AVC 专利义务。
- x264 为 GPL，不进入默认构建。
- Qt6 动态链接，随包分发 Qt 运行库需遵守 LGPLv3 条款（提供替换方式说明）。
