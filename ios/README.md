# NyaDesk iOS 接入准备

这里是 iOS 的原生网络库构建和验证入口，不是可安装的 iOS 应用。本目录不参与 Android APK 编译，也不包含签名证书或预编译库。

## 首版建议：先做控制端

让 iPhone / iPad 连接现有 NyaDesk 设备：配置同一信令服务，输入 9 位设备 ID 或 6 位配对码，等待对方授权后显示远程画面。设备 ID 可规范为大写；自定义配对码的大小写必须原样保留。最近连接保存解析出的设备 ID，不保存配对码或会话密码。

第一阶段先完成仅观看链路；再加入已授权会话中的触控板、鼠标和键盘输入。输入只发往远端设备，并由会话的 `permission.control` 决定是否可用。后台切换、断线或授权撤销时释放已发送的按键，不将连通状态等同于输入授权。

## 构建网络库

需要 Apple Silicon Mac、完整的 Xcode 和与 NyaDesk `net/go.mod` 匹配的 Go 工具链。默认构建目标为 iOS 16.0（暂定，可用 `IOS_MIN_VERSION` 覆盖），分别生成真机 `arm64` 和 Apple Silicon 模拟器 `arm64` 切片。暂不构建 Intel 模拟器切片。

1. 在本仓库旁放置 [NyaDesk 桌面仓库](https://github.com/bilicapr/NyaDesk)，或用 `GO_NET_DIR` 指向其中的 `net/`。为复现 CI，请让专用的源码副本使用 [`net-revision.txt`](./net-revision.txt) 中记录的提交，不要切换有未提交修改的工作区。
2. 在本仓库根目录运行 `bash scripts/build-ios-net.sh`。输出为 `dist/ios/NyaDeskNet.xcframework`，不需要 Apple 签名。脚本若发现同名构建产物会停止，可先把旧产物移到别处再重建。
3. GitHub Actions 的 **iOS bridge preflight** 使用固定的 Go 引擎提交，分别构建真机和模拟器的静态库，并编译、链接 [`BridgeSmoke.swift`](./smoke/BridgeSmoke.swift)。通过后在[该次 Actions 运行](https://github.com/bilicapr/NyaDesk_Android/actions/workflows/ios-preflight.yml)的 **Artifacts** 下载 XCFramework。它不是 IPA，构建通过不等于在 iPhone 上运行过。
4. 后续在独立的 iOS Xcode 工程中添加 XCFramework，设为 **Do Not Embed**，链接 `CoreFoundation.framework`、`Security.framework` 和 `libresolv.tbd`，然后 `import NyaDeskNet`。XCFramework 使用与 Android JNI 相同的 `nyadesk_net.h`，不复制协议实现。

## iOS 工程接入边界

| 模块 | 接入方式 |
| --- | --- |
| 网络与会话 | 复用 Go 网络层的注册、配对、信令、加密直连与中继。控制端依次处理 `device.info`、`pairing.join`（配对码连接时）、`session.connect`；按 `session.state` 更新导航。不要让 SwiftUI 直接调用 RPC。 |
| 原生桥接 | 启动时明确传 `platform: "ios"`、`friendly_platform: "iOS"` 和沙盒内可写的 `data_dir`（建议用 Application Support）。RPC 和 `nyadesk_stop` 不在主线程执行。RPC 返回字符串由调用方用 `nyadesk_free` 释放。回调来自 Go 线程，缓冲区只在回调内有效；跨线程前复制，视频进有界队列，不能在回调里同步执行 `stop`。`stop` 返回后再释放回调上下文；已排队的 UI 更新按会话标识丢弃。 |
| 显示与画质 | 解码单独封装。按协议解析 30 字节小端帧头，丢弃不属于当前会话的数据；第一阶段使用 H.264，处理 Annex B 到 AVCC 的转换，用 VideoToolbox 解码。遇到丢帧或格式切换时等待配置和关键帧，按需请求 IDR；HEVC 后续加。 |
| UI 与偏好 | 建议用 SwiftUI，连接页、设备记录和设置与远控画面分开；会话状态负责进出远控页，避免重复跳转。保留 `zh-Hans`、`zh-Hant`、英语、日语与系统外观（可本地固定浅色或深色）。 |
| iOS 本机共享 | 单独验证：iOS 27 起评估 ScreenCaptureKit 和系统共享选择器；较旧系统如需支持，再评估 ReplayKit 广播扩展。两条路径都需真机验证用户确认、后台行为和签名能力。只用公开 API，不以 Android 的无障碍输入注入类比或承诺对 iOS 其他 App 做系统级控制。 |

## 下一轮验收（需要 iPhone / iPad）

- 先验证离线启动、`device.info` 和停止后的 RPC 错误，再对接本地信令验证注册、配对（包括错误大小写）以及断线、重连和权限撤销。
- 验证同网段与跨网的直连／中继，配置 `NSLocalNetworkUsageDescription`，并覆盖同意、拒绝、回到前台后的重新连接。使用真实设备测权限；模拟器不能替代这一项。
- 分别用 Windows 与 Android 作为被控端，确认授权后首个 H.264 关键帧可显示。再测触控板、外接键盘和仅观看权限；未授权的输入不能发出。
- 真机开发签名和 TestFlight 另行配置；本次不申请 Apple 权限、不制作 IPA，也不发布 iOS 应用。

参考：[NyaDesk 协议](https://github.com/bilicapr/NyaDesk/blob/main/proto/protocol.md) · [Apple XCFramework](https://developer.apple.com/documentation/xcode/creating-a-multi-platform-binary-framework) · [本地网络权限](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy) · [VideoToolbox](https://developer.apple.com/documentation/videotoolbox) · [iOS ScreenCaptureKit 示例](https://developer.apple.com/documentation/screencapturekit/capturing-screen-content-on-ios) · [ReplayKit](https://developer.apple.com/documentation/replaykit)
