# NyaDesk 0.2.96

一套界面，两端共用。

## 界面收进 packages/nyadesk_ui

桌面与 Android 之前各有一份页面：同一个设置项、同一条提示语都要改两次，改漏一边很常见。这一版把界面本身搬进共享包 `packages/nyadesk_ui`，两端只保留入口与平台适配：

| 文件 | 内容 |
| --- | --- |
| `navigation.dart` | `SharedHome` 外壳、页面注册表 `sharedTools`、850dp 断点（宽屏侧栏 / 窄屏底部导航）、`IndexedStack` 保活 |
| `design.dart` | 主题与基础组件：`NyaTheme`、`NyaColors`、`NyaCard`、`PageFrame`、`GradientButton`、`StatusPill`、`context.nya` |
| `strings.dart` | 中（简/繁）英日四语文案，`language` 归一为 `zh-Hans`/`zh-Hant`/`ja`/`en` |
| `settings.dart` | `SharedSettingsPage`（内嵌页签 / 推入两种模式）、`Preference<T>` 与 `HostSettings` |
| `devices.dart` | `DeviceList`、`AssistHome`、`DeviceIdentity`，星标去重与长按确认删除 |
| `session.dart` | `SessionLayout`（docked / overlay）、`SessionToolbar`、`SessionStatusBar` 与连接阶段 |

两端入口因此变成薄壳：`apps/desktop/flutter/lib/app/shell.dart` 与 `apps/android/flutter/lib/src/screens/home_shell.dart` 各自把工厂函数交给 `SharedHome`，宽窄布局、设置页、设备列表、会话框架都不再分叉。分享、通知、窗口控制这类平台能力通过构造参数注入，不复制页面。

以后加一个通用页面只需在共享包里写一次。实测：只在共享包注册表里加一条 `nav-display`，两端的壳都能直接打开——桌面用 1280×900、移动用 375×800 的用例分别断言了页面内容。

## 桌面补齐四语

桌面此前只有中文，Android 已是四语。现在桌面全部文案走 `NyaStrings.pick(en, hans, hant, ja)`：

- 设置页、协助页、收藏页、设备页、会话页、调试日志页的状态、按钮、对话框与 SnackBar 全部四语。
- 调试日志的来源筛选从「中文常量」改成稳定的 `_filterIds`，显示名由 `_filterLabel` 决定，切换语言不会丢筛选状态。
- 顺带修掉两处英文撑破布局：协助页「配对方式」一行改 `Wrap`（410dp 下英文标签溢出），侧栏信令状态加省略号（152dp 下 `Signalling connected` 溢出 102px）。

## 验证

- `packages/nyadesk_ui`：`flutter analyze` 无问题，26 项测试通过。
- `apps/desktop/flutter`：`flutter analyze` 无问题，46 项测试通过（含解码用例，需 `NYADESK_CORE_DLL`）。
- `apps/android/flutter`：`flutter analyze` 无问题，30 项测试通过。

## 版本

0.2.94/0.2.95 → 0.2.96，`apps/desktop/VERSION`、`shell/Cargo.toml`、`apps/core/Cargo.toml`、两端 `pubspec.yaml`、`apps/android/app/build.gradle.kts`（versionCode 24）全部对齐。
