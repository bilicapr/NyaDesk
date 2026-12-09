# NyaDesk Phone

<img src="./LOGO.png" width="112" alt="NyaDesk 标志" align="right">

NyaDesk 的 Android 和 iOS 应用共用 Flutter 界面与 Go 网络引擎。Android 支持远程协助和本机屏幕共享。iPhone 与 iPad 端可发起连接，在获授权后观看或控制远端设备。两端均支持简体中文、繁體中文、English、日本語，默认跟随系统语言和外观，也可在设置中固定语言及浅色或深色外观。

[下载 Android 安装包][releases] · [桌面端][desktop] · [信令服务][server] · [iOS 构建说明](./ios/README.md)

## 安装 Android

Android 8.0（API 26）及以上可安装。从对应版本的 **Assets** 下载与你设备匹配的 `NyaDesk-Android-<版本>-<架构>-debug-signed.apk` 和同名 `.sha256` 文件。多数手机用 `arm64-v8a`，32 位 ARM 设备用 `armeabi-v7a`，Intel 或 AMD 设备及对应模拟器用 `x86_64`。已连接 ADB 时可运行 `adb shell getprop ro.product.cpu.abilist` 确认设备支持的架构。 [GitHub Releases][releases]

APK 使用 Flutter AOT 构建，沿用调试证书签名并标为 Pre-release。可以覆盖安装证书相同的旧版本。用 PowerShell 的 `Get-FileHash -Algorithm SHA256 <APK 文件路径>` 计算安装包哈希，并和校验文件中的哈希对比。

## 发起远程协助

1. 在两端的设置中配置同一个可访问的信令服务。手机端的路径是 **我的 → 设置 → 信令与网络**。跨网络使用时可启用中继。 [信令服务部署说明][server]
2. 让被控端准备共享。Android 被控端在 **共享** 页面启用 **允许他人远程协助**，按系统提示授权屏幕采集。若要接受远程触控和键盘输入，还需开启 NyaDesk 的无障碍服务并允许远程控制。
3. 在控制端打开 **协助**，输入对方的 9 位设备 ID 或 6 位配对码。临时码为数字，自定义码可包含英文字母和数字，区分大小写。可选择仅观看，或在对端明确授权后操作。

连接成功后，最近连接保存解析得到的设备 ID。收藏可记录设备 ID 和备注，清空最近连接时会保留收藏。设置开关和选项即时生效，文本输入在短暂停顿后校验并应用。

## 从源码构建

将移动端和桌面端仓库放在同一目录。桌面仓库的 `net/mobile/capi` 提供 Go 网络引擎，移动端构建只需用到其 `net/` 源码。桌面仓库采用 SHA-256 对象格式，请使用支持该格式的新版 Git。

~~~bash
git clone https://github.com/bilicapr/NyaDesk.git
git clone https://github.com/bilicapr/NyaDesk_Phone.git
cd NyaDesk_Phone
~~~

### Android

- Flutter 3.44.4（包含 Dart 3.12.2）、JDK 17，以及与桌面端 `net/go.mod` 匹配的 Go 工具链。将 Flutter 与 Go 放入 `PATH`，并设置 `JAVA_HOME`。
- Android SDK Platform 35 和 36、Build Tools 35.0.0 或更新版、NDK `28.2.13676358`、CMake `3.22.1`。设置 `ANDROID_HOME` 指向 Android SDK。若 Flutter 选用了其他 JDK，可运行 `flutter config --jdk-dir=<JDK 17 的路径>` 为 Flutter 指定 JDK。

Windows PowerShell 在仓库根目录运行以下命令。Flutter 未加入 `PATH` 时，可用 `-FlutterPath` 指定 `flutter.bat` 的路径。

~~~powershell
.\scripts\build-go-net.ps1
.\scripts\package-debug.ps1
~~~

第一个脚本构建三个架构的 Go 网络库。第二个脚本运行 Kotlin 单元测试、Flutter 分析及测试，检查每个架构的 AOT 安装包清单、签名和原生库，将 APK 及 SHA-256 文件写入 `dist/`。覆盖升级需要使用上个版本的 Android 调试签名密钥。Flutter Release 引擎和其他 Gradle、Pub 依赖均已缓存时，可用 `-Offline` 构建。

Linux 或 macOS 上可运行下列命令。三个架构的 APK 位于 `flutter/build/app/outputs/flutter-apk/app-<架构>-release.apk`。

~~~bash
bash scripts/build-go-net.sh
bash gradlew :app:testDebugUnitTest
cd flutter
flutter pub get
flutter analyze --no-pub
flutter test --no-pub
flutter build apk --release --split-per-abi --no-pub
~~~

### iOS

使用 Apple Silicon Mac、完整的 Xcode 和 iOS 16.0 或更新版本的设备。按说明构建 Go XCFramework 后，可从 Flutter 工程生成模拟器应用及未签名的真机构建。iOS 控制端使用 H.264 接收远程画面。真机运行需要自行设置开发签名，当前 GitHub Releases 提供 Android APK。 [iOS 构建与验收](./ios/README.md)

## 目录

| 路径 | 职责 |
| --- | --- |
| `flutter/lib/src/screens/`、`flutter/lib/src/ui/navigation/` | Flutter 页面与会话导航 |
| `flutter/lib/src/domain/`、`flutter/lib/src/native/` | 连接目标、界面状态与平台接口 |
| `flutter/android/`、`app/` | Android 应用宿主与原生模块，负责会话、持久化、共享、输入和解码 |
| `flutter/ios/Runner/` | iOS 原生会话、H.264 显示、授权输入和本地偏好 |
| `ios/`、`scripts/` | Go C 接口验证、原生库构建和 Android 打包 |

信令、权限与媒体报文见 [NyaDesk 协议文档][protocol]。

## 版本发布

Android 产品更新时，将 `app/build.gradle.kts` 中的 `nyadeskVersionName` 和 `nyadeskVersionCode` 各递增一次，并同步 `flutter/pubspec.yaml` 的 `version`，供 Flutter 和 iOS 使用。运行打包脚本后审阅变更，提交并推送源码，以 `v<版本>` 标记该提交，核对发布草稿中的 APK 和 `.sha256` 后发布为预发布版。同一成品版本重建时沿用现有版本与发布记录。 [仓库交付要求](./AGENTS.md)

## 许可证

[Apache License 2.0](./LICENSE)

[releases]: https://github.com/bilicapr/NyaDesk_Phone/releases
[desktop]: https://github.com/bilicapr/NyaDesk
[server]: https://github.com/bilicapr/NyaDesk_SERVER
[protocol]: https://github.com/bilicapr/NyaDesk/blob/main/proto/protocol.md
