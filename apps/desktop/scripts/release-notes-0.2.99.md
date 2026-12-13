# NyaDesk 0.2.99

这一版去掉 Windows 11 窗口边缘那一条会随焦点闪动的白线，并把几处双端重复的纯逻辑收进共享层。界面与 0.2.98 完全一致。

## 修复

Windows 11 会给活动窗口画一圈 1 像素的强调色边框，失去焦点时换成一条更暗的。侧栏和页面本来就已经铺到窗口边缘，这条边框看起来就是一条白线，点窗口时出现、失焦后消失。现在在窗口主题里用 \`DWMWA_BORDER_COLOR = DWMWA_COLOR_NONE\` 显式关掉它，Windows 10 会忽略该属性。

## 重构

按「只抽取不影响外观的部分」继续合并两端重复代码：

- 设备号与配对码的形状规则（9 位设备号、6 位配对码，仅字母数字）从桌面收藏夹挪进 \`apps/nyadesk_ui/lib/domain/device_ids.dart\`，桌面侧通过原来的文件继续导出，调用点不变。
- 连接目标、最近记录时间、信令端点、连接错误四个纯逻辑文件从 \`lib/mobile/src/domain/\` 移到共享的 \`lib/domain/\`，两端用同一份实现。
- 相关 import 统一走 \`package:nyadesk_ui/domain/...\`。

页面布局、配色与文案没有改动。

## 验证

- \`flutter test\`：103 项通过；\`flutter analyze\`：无问题。
- 生成两个状态的真实截图（获焦 / 失焦，1500×1020）逐边测量：本轮壳四边「最外 1 像素亮度 − 内侧 4 像素亮度」差值全部为 0.0；0.2.97 的旧壳分别为 +21.0 / +14.3 / +26.3 / +13.3，白线确实来自壳层。
- Debian 13：\`dpkg -i\`、xvfb 下启动（日志含 Impeller 渲染后端）、\`dpkg -r\` 全部成功，目录清空。
- Android 三个 ABI 的 APK 实测 \`versionCode=27\`、\`versionName=0.2.99\`。

## 产物

- \`NyaDesk-Setup-0.2.99.exe\` — Windows x64 安装包
- \`NyaDesk-win64-0.2.99.zip\` — Windows x64 便携包
- \`nyadesk_0.2.99_amd64.deb\` — Debian 13 x64 安装包
