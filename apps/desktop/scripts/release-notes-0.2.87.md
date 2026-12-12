# NyaDesk 0.2.87

修拖动，补日志。

## 自绘标题栏不再抽搐

0.2.86 引入自绘标题栏后，拖窗口时窗口会在光标下抖。原因是从 Flutter 侧把指针增量逐帧翻译成 `SetWindowPosition`：窗口一旦真的开始移动，嵌入层回报的指针位置就带上了窗口位移，下一帧的增量把这份位移再加一遍，形成正反馈。

现在 `title_bar.dart` 只做一件事——按下时把 `WM_NCLBUTTONDOWN` / `HTCAPTION` 交给系统移动循环，坐标由 Windows 自己跟，Flutter 侧不再参与。`onDoubleTap` 仍然走 `toggleMaximize()`。

实测：以 20 步、每步 +8/+5 像素拖标题栏，窗口矩形从 `400,240` 单调走到 `552,335`，逐帧比对没有一次回退。最小化/最大化/关闭三个按钮的命中与响应都正常。

## 日志：恢复输出 + 轮转

- release 构建下日志之前是空的。`debugLog` 通过 stderr 转发，没有控制台时同步写 stderr 会阻塞，窗口起来就没响应；这条路已移除。
- 新增 `lib/app/log_file.dart`：日志落到 `%APPDATA%\NyaDesk\logs\nyadesk-YYYYMMDD.log`（非 Windows 为 `$HOME/.local/share/nyadesk/logs`），逐行 append + flush，写失败静默吞掉，不影响主流程。
- 轮转规则按需求：只保留 3 天窗口内的文件，且最多 10 个，超出按时间从旧到新删。启动时选 3 天内最近的一个文件续写，否则建当天的。
- 启动阶段就落两条：`shell start <os> <version>` 与 `window <type> valid=<bool>`，之后再出问题不用猜窗口有没有连上。

## 版本

0.2.86 → 0.2.87，`VERSION` / `pubspec.yaml` / `flutter/windows/CMakeLists.txt` / `shell/Cargo.toml` / `nyadesk-net` / `mobile/engine.go` 全部对齐。
