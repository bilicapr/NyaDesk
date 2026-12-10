# NyaDesk iOS 构建与联调

NyaDesk iOS 使用 `flutter/` 中的共用界面。当前接入控制端，可用设备 ID 或配对码连接现有 NyaDesk 设备，显示 H.264 画面。对端允许控制后，支持直接触控、外接键盘、文本和快捷键。仅观看会话不会发送输入。iOS 本机屏幕共享仍待开发，当前没有 TestFlight 或 App Store 安装包。

## 环境

- Apple Silicon Mac，完整的 Xcode 及对应的 iOS 模拟器运行时。应用最低系统版本为 iOS 16.0。
- Flutter 3.44.4 和与桌面端 `net/go.mod` 对应的 Go 工具链。
- 支持 SHA-256 对象格式的新版 Git。使用独立的桌面源码副本按 `ios/net-revision.txt` 固定 Go 引擎版本。

## 构建

在移动端仓库根目录运行。示例将固定版本检出到独立目录。已有专用副本时，可将 `engine_source` 设为该目录的绝对路径。

~~~bash
engine_source="$(cd .. && pwd)/NyaDesk-ios-engine"
git clone https://github.com/bilicapr/NyaDesk.git "$engine_source"
git -C "$engine_source" checkout --detach "$(cat ios/net-revision.txt)"
GO_NET_DIR="$engine_source/net" bash scripts/build-ios-net.sh
cd flutter
flutter pub get --enforce-lockfile
flutter analyze --no-pub
flutter test --no-pub
flutter build ios --simulator --debug --no-pub
flutter build ios --debug --no-codesign --no-pub
~~~

构建脚本用 `BridgeSmoke.swift` 验证 Swift 到 Go 的链接，并生成 `dist/ios/NyaDeskNet.xcframework`。该目录含真机和 Apple Silicon 模拟器各一个 arm64 切片，Runner 从此路径链接静态库。已有同名产物时，先移走旧目录再重建。 [固定引擎提交](./net-revision.txt) · [Swift 链接探针](./smoke/BridgeSmoke.swift)

模拟器产物位于 `flutter/build/ios/iphonesimulator/Runner.app`，未签名的真机产物位于 `flutter/build/ios/iphoneos/Runner.app`。在 Mac 上打开 `flutter/ios/Runner.xcworkspace`，可运行 Runner 的 XCTest。真机运行前，在 Runner 中选择自己的开发团队和可用的 Bundle ID。GitHub Actions 构建两种产物，并在模拟器上运行 XCTest。 [iOS GitHub Actions 构建][actions]

## 原生实现

Swift 桥接层在串行队列处理 Go 会话，在主线程推送 Flutter 状态和显示视频。Go 回调中的帧先按会话匹配，再进入有界队列。显示端解析 Annex B 数据并交给 `AVSampleBufferDisplayLayer`，在丢包或格式变化后请求关键帧。最近连接、收藏和外观偏好存于本地。 [Runner 源码](../flutter/ios/Runner/) · [通信协议][protocol]

## 真机验收

- 用同一信令服务注册 iPhone 或 iPad 与 Windows、Android 被控端。分别检查错误大小写的配对码、正确配对码、仅观看授权和控制授权。
- 验证同网段本地网络权限允许和拒绝两种情况，再验证跨网直连或中继。对端断开或手机进入后台后，检查会话退出和重新连接。
- 对两个平台的被控端验证 H.264 首帧、触控、键盘和权限撤回。Apple Silicon 模拟器构建只验证目标可编译、可链接，实际配对、画面、网络权限与输入仍需在真机验证。

[actions]: https://github.com/bilicapr/NyaDesk_Phone/actions/workflows/ios-preflight.yml
[protocol]: https://github.com/bilicapr/NyaDesk/blob/main/proto/protocol.md
