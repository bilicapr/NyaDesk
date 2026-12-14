# NyaDesk 0.3.1

这一版把两端仍然各写一份的纯逻辑收进共享包，界面外观与 0.3.0 完全一致。

## 共享逻辑

- 语言选项表：桌面设置页与移动端设置页此前各自内联一份「跟随系统 / 简体中文 / 繁體中文 / English / 日本語」。现在统一由 `domain/language_choice.dart` 的 `languageOptions()` 提供。
- 语言偏好归一：桌面用一份 switch、移动端用另一份 switch，把存下来的偏好映射成语言标签。现在统一由 `languageTag()` 处理，并额外容忍旧值 `zh`。
- 时钟与时长文本：设备列表的 `HH:MM:SS`、最近连接的 `HH:MM`、会话时长的 `HH:MM:SS`、日志文件名的 `YYYYMMDD` 此前在四处各自手写补零。现在统一由 `domain/clock_text.dart` 的 `clockText()` / `elapsedText()` / `dayStamp()` 提供。

页面布局、下拉样式、配色与文案都没有改动；Kotlin 原生侧的语言表（Android 13+ `LocaleManager` 用）仍保留在 `AppLanguage.kt`。

## 测试

- `flutter analyze`：No issues found!
- `flutter test`：110 项通过（新增 6 项域测试，覆盖语言标签归一、四种 locale 下的选项顺序与母语名、时钟/时长/日期补零）。

## 产物

- `NyaDesk-Setup-0.3.1.exe` — Windows x64 安装包
- `NyaDesk-win64-0.3.1.zip` — Windows x64 便携包
- `nyadesk_0.3.1_amd64.deb` — Debian 13 x64 安装包
- `NyaDesk-Android-0.3.1-*.apk` — Android 三个 ABI（调试签名，见 0.3.1-android 预发布）
