# NyaDesk 0.3.0

这一版把桌面设置页的「外观」下拉改成和同页「界面语言」下拉完全一样的样式。界面其余部分与 0.2.99 完全一致。

## 修复

- 设置 → 常规里的「外观」原来是 Material 默认下拉（带下划线、默认大箭头、14 号字），和上面「界面语言」那种紧凑样式并排时明显不齐。现在两个下拉都走同一条渲染路径：无下划线、16px 小箭头、12.5 号字、同样的浮层底色。
- 移动端设置页的外观选择器保持原样（共享包继续提供 `AppearancePicker`），只有桌面端改用 `appearanceOptions()` 取标签、再由本页自己的 `_dropdown` 渲染。

## 测试

- `flutter analyze`：No issues found!
- `flutter test`：104 项通过（含新增的「外观与其它行用同一种下拉」用例，断言无下划线、`isDense`、12.5 号字、16px `keyboard_arrow_down_rounded`、浮层色与语言下拉一致）。

## 产物

- `NyaDesk-Setup-0.3.0.exe` — Windows x64 安装包
- `NyaDesk-win64-0.3.0.zip` — Windows x64 便携包
- `nyadesk_0.3.0_amd64.deb` — Debian 13 x64 安装包
- `NyaDesk-Android-0.3.0-*.apk` — Android 三个 ABI（调试签名，见 0.3.0-android 预发布）

## 版本说明

补丁号统一写成 `0.3.0`：Cargo 不接受补丁位的前导零，`0.3.00` 会让 `cargo` 直接报 `invalid leading zero in patch version number`。
