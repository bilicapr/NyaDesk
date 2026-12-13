# NyaDesk 0.2.97

这一版把界面收成一份工程，并把外观退回到 0.2.94/0.2.95 的样子。0.2.96 引入共享包时顺手换了外壳与导航，那时共享改动动到了不该动的界面；这一版先用旧提交做基准还原，再谈共享。

## 界面回到原来的样子

桌面还是 208px 深色侧栏：`NyaDesk` 品牌字（21px / 700 / 字距 -0.4）、`远程协助` 分组标题、38dp 行高与 6dp 圆角的条目、选中态 `#293D5E`、底部信令状态行，条目顺序和图标与 0.2.94 一致。移动端还是底部四个页签（设备 / 发送 / 协助 / 我的），设置作为推入页面。设置页恢复四个页签（常规 / 安全 / 画质 / 网络）的布局，协助页、收藏页、设备页与会话页的间距、字号、卡片与按钮高度都按旧版还原。主题层还补回了三处被改动的取值：按钮最小高度 34、文本选中色 `0x554F8CFF`，以及移动端自己那套 `ColorScheme.fromSeed(0xFF4757E8)` 主题——共享组件不得把桌面配色套到手机上。

## 一份 Flutter 工程

`apps/nyadesk_ui` 现在是唯一的 Flutter 工程，原来的 `apps/desktop/flutter`、`apps/android/flutter` 与 `packages/nyadesk_ui` 都已并入并删除：

| 目录 | 内容 |
| --- | --- |
| `lib/` 根 | 与平台无关的共享代码：`navigation.dart`（侧栏与页签外壳）、`design.dart`（主题与基础组件）、`strings.dart`（四语文案）、`session.dart`（会话框架） |
| `lib/desktop/` | 桌面入口、IPC、媒体管线、窗口层适配与桌面页面 |
| `lib/mobile/` | 移动入口、MethodChannel 适配、原生控制器与移动页面 |
| `windows/` `linux/` `macos/` `android/` `ios/` | 各自的平台宿主 |

两端入口保持 `lib/desktop/main.dart` 与 `lib/mobile/main.dart`，`lib/main.dart` 按平台分发，所以 `flutter build windows` 与 `flutter build apk` 用的是同一个工程、同一份 `pubspec.yaml`。

共享导航不再自带「显示信息」这类会被自动追加的条目：外壳渲染的每一项都由宿主传入，新增共享页面不会自己出现在导航里。

## 界面共享的范围

真正共用的部分收敛为四块，跨端继续分叉的实现被视为平台差异：

- 导航外壳：`SharedHome(style: NavigationStyle.sidebar | tabs)`，208dp 侧栏与底部页签都只有一份实现。
- 设计系统：颜色、字号、`Panel`/`GradientButton`/`GhostButton`/`StatusChip`/`DesktopPalette` 与移动端的 `NyaCard`/`PageFrame`/`StatusPill`。
- 四语文案：`NyaStrings` 的 `pick(en, hans, hant, ja)` 与 `localeFor`/`resolveLocales`。
- 会话框架与设置文案：`session.dart` 的布局与状态栏、`settings.dart` 的 `settingsText` 扩展。

页面本身仍按平台分写，因为两端的控制器模型不同（桌面走守护进程 IPC，移动走 MethodChannel 快照）。

## 验证

- `flutter analyze`：`apps/nyadesk_ui` 无问题。
- `flutter test`：95 项通过（含桌面解码用例，需 `NYADESK_CORE_DLL`）。
- 导航回归用例覆盖：桌面栏恰好四个条目且不出现额外入口、会话行随会话出现与消失、移动端四页签、页签保活。
- 版本 0.2.97：`apps/desktop/VERSION`、`shell/Cargo.toml` 与 `Cargo.lock`、`core/Cargo.toml` 与 `Cargo.lock`、`apps/nyadesk_ui/pubspec.yaml`（0.2.97+25）、`apps/android/app/build.gradle.kts`（0.2.97 / 25）、`apps/network` 两处 Go 版本常量、`windows/CMakeLists.txt`。
