<img src="./LOGO.png" width="112" alt="NyaDesk 标志" align="right">

# NyaDesk Phone

NyaDesk 的移动端仓库。**Android 已提供安装包；iOS 正在准备网络库和接入。** Android 版既能用手机或平板远程协助其他设备，也能将本机屏幕共享给对方。连接优先尝试 P2P 直连，无法直连时可回退到加密中继。

[下载安装包][releases] · [桌面端][desktop] · [信令服务][server]

## Android 下载安装

打开 [GitHub Releases][releases]，在对应版本的 **Assets** 中下载 `NyaDesk-Android-<版本>-debug.apk`，不要下载 `Source code` 压缩包。

- **系统要求：** Android 8.0（API 26）及以上，支持 `arm64-v8a`、`armeabi-v7a` 和 `x86_64`。
- **版本说明：** 使用调试签名的 APK 会标为预发布版（Pre-release）。同一发布页的 `.sha256` 文件可用于校验下载内容。

## 快速开始

1. **配置信令。** 两端使用同一个可访问的 NyaDesk 信令服务。Android 端在 **我的 → 设置 → 信令与网络 → 信令服务器 URL** 填写服务地址，例如 `https://signal.example.com`。对外使用建议配置 HTTPS；`127.0.0.1` 指当前设备，不能用来连接另一台电脑上的信令服务。部署方式见 [NyaDesk_SERVER][server]。
2. **在被控端开启共享。** 如果被控端是 Android，进入 **共享**，打开 **允许他人远程协助**，按系统提示授权屏幕采集，然后把设备 ID 或有效配对码发给对方；点眼睛图标可显示配对码。仅共享画面不需要无障碍权限；如需让对方操作触控或键盘，再按需启用 NyaDesk 的无障碍服务。
3. **在控制端发起连接。** 如果控制端是 Android，进入 **协助**，输入对方的 **9 位设备 ID** 或 **6 位配对码**。 临时码为数字；自定义码可包含英文字母或数字，区分大小写。如需仅查看画面，可在 **连接选项** 中选 **仅观看**。若被控端弹出连接请求，核实对方身份后再授权；临时配对码不要公开分享。

Android 端也可以在 **我的 → 设置 → 被控端安全设置** 选用自定义配对码。自定义码可重复使用，请只告诉可信的人；连接记录只保存解析后的设备 ID，不保存新的配对码。已有的旧版配对码记录可在「最近连接」清除。

## 主要功能

| 功能 | 说明 |
| --- | --- |
| 远程操作 | 支持直接触控、触控板、双指缩放、外接键鼠和软键盘输入。连接后点顶部状态栏展开工具栏，再点「更多」调整画质或打开快捷键栏。 |
| 屏幕共享 | 支持 H.264 / H.265（HEVC）和自适应码率，实际可用的编解码能力取决于设备。 |
| 最近连接与收藏 | 可在 **协助 → 收藏设备 → 添加** 保存设备 ID 和备注，也可在设备 ID 旁点星标。清空最近连接不会删除收藏；临时配对码不能收藏，会话密码不会存入收藏。 |
| 语言与外观 | 在 **我的 → 设置** 选择简体中文、繁體中文、English、日本語，可跟随系统。外观默认跟随系统，也可固定为浅色或深色。 |
| 设置自动生效 | 无需手动保存。开关和选项即时应用，网络地址等文本输入在短暂停顿后校验并提交；引擎拒绝修改时会提示并保留原设置。 |

## Android 源码构建

### 环境准备

- JDK 17 或 21，设置 `JAVA_HOME`。
- Android SDK Platform 35、Build Tools 35.0.0、Android NDK `28.2.13676358` 和 CMake `3.22.1`。可通过 Android Studio 的 SDK 管理器安装，并使用 `ANDROID_HOME` 或本地 `local.properties` 指定 SDK 路径。
- Go 工具链版本以桌面端的 [`net/go.mod`](https://github.com/bilicapr/NyaDesk/blob/main/net/go.mod) 为准。

将桌面端和 Android 端放在同一级目录。Android 端通过 JNI 复用桌面仓库 `net/mobile/capi` 提供的 Go 网络库，不需要先编译桌面界面。

```bash
git clone https://github.com/bilicapr/NyaDesk.git
git clone https://github.com/bilicapr/NyaDesk_Phone.git
cd NyaDesk_Phone
```

### Windows（PowerShell）

```powershell
.\scripts\build-go-net.ps1
.\scripts\package-debug.ps1
```

第一个脚本生成各架构的 `libnyadesk_net.so`；第二个脚本运行单元测试、构建调试 APK，并将带版本号的安装包和 SHA-256 校验文件放在 `dist/`。仅运行单元测试可执行 `.\gradlew.bat :app:testDebugUnitTest`。

### Linux / macOS（Bash）

设置 `ANDROID_HOME` 指向 Android SDK；如果安装了多个 NDK 版本，可用 `ANDROID_NDK_HOME` 明确指定构建所用的版本。

```bash
bash ./scripts/build-go-net.sh
bash ./gradlew :app:testDebugUnitTest :app:assembleDebug
```

Gradle 生成的调试 APK 位于 `app/build/outputs/apk/debug/`。构建可用的 APK 前需先编译 Go 网络库；只跑 JVM 单元测试时可跳过这一步。

## 项目结构

| 路径 | 职责 |
| --- | --- |
| `app/src/main/java/com/nyadesk/android/ui/` | Jetpack Compose 界面、导航和会话操作 |
| `app/src/main/java/com/nyadesk/android/domain/`、`data/` | 设备校验、收藏规则、外观偏好与本地存储 |
| `app/src/main/java/com/nyadesk/android/core/`、`net/` | 协议模型、会话接口及 Go 网络库桥接 |
| `app/src/main/java/com/nyadesk/android/controller/`、`host/` | 控制端解码与输入、被控端屏幕采集与授权 |
| `app/src/main/cpp/`、`app/src/main/res/` | JNI 封装，以及图标、主题和多语言资源 |
| `scripts/` | 原生库构建与调试包打包脚本 |

通信协议见 [NyaDesk 协议文档][protocol]（v0.2）。

## iOS 开发准备

[查看 iOS 接入说明](./ios/README.md)：复用 Go 网络层的 XCFramework 构建、Swift 桥接验证和首版联调清单。本仓库暂不提供 iOS 应用安装包。

## 版本发布

应用发版时同步递增 `app/build.gradle.kts` 中的 `versionName` 和 `versionCode`。测试、打包并核对 APK 版本后，提交并推送源码，为实际构建的提交打上 `v<版本>` 标签，再到 [GitHub Releases][releases] 发布更新说明、APK 和 `.sha256` 校验文件。详细要求见 [AGENTS.md](./AGENTS.md)。APK 不提交到 Git；仅修改文档或补打未变更的版本时，不另发新版。

## 许可证

本项目采用 [Apache License 2.0](./LICENSE)。

[releases]: https://github.com/bilicapr/NyaDesk_Phone/releases
[desktop]: https://github.com/bilicapr/NyaDesk
[server]: https://github.com/bilicapr/NyaDesk_SERVER
[protocol]: https://github.com/bilicapr/NyaDesk/blob/main/proto/protocol.md
