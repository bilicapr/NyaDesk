# NyaDesk 0.3.2

这一版补上了系统托盘：关闭窗口后程序留在通知区域，图标可以恢复窗口或真正退出。

## 系统托盘

- 之前仓库里没有任何托盘实现——设置页的「关闭窗口时隐藏至系统托盘」只是一个存下来的偏好，没有任何代码读取它，所以关窗即退出、通知区域里也找不到 NyaDesk。现在托盘由原生壳 `apps/desktop/shell/src/win.rs` 用 `Shell_NotifyIconW` 注册。
- 启动即在通知区域放置图标（`LoadImageW` 从 exe 内资源 id 1 取图标，与 `build.rs` 嵌入的 `app_icon.ico` 一致），不依赖窗口是否已经显示过。
- 左键单击或双击图标恢复窗口：窗口最小化过就先 `SW_SHOWNORMAL` 还原，再 `SetForegroundWindow` 提到前台。
- 右键弹出菜单，按系统 UI 语言显示「显示主窗口 / 退出」或「Show main window / Quit」。弹出前先 `SetForegroundWindow`，菜单失焦即消失。
- 「退出」会先删除托盘图标，再用 `WM_CLOSE` 带非零 `wParam` 关窗，因此即使设置为「关闭到托盘」也一定退得掉。
- Explorer 重启后靠 `TaskbarCreated` 注册消息把图标重新放回去；进程退出时 `NIM_DELETE` 并 `DestroyIcon`，不留残影。

## 关闭与最小化

- 设置里的「关闭窗口时」重新生效：选「隐藏至系统托盘」时，关闭按钮把窗口藏进托盘而不是退出；选「退出程序」时行为与以前一致。
- 有会话进行中时仍然直接关闭（并释放守护进程管道）：把正在远控的窗口藏起来会连带掐断会话。
- 标题栏的最小化按钮在「隐藏至系统托盘」模式下也改为隐藏到托盘，不再只留在任务栏。
- 隐藏与恢复都通过窗口消息交给原生消息循环执行，不在 Dart 线程直接 `ShowWindow`，避免引擎往不可见的表面继续绘制。

## 测试

- `flutter analyze --no-pub`：No issues found!
- `flutter test`：110 项全部通过。
- `cargo build --release`（Windows x86_64-pc-windows-msvc）：编译通过。
- 托盘端到端（对着打包出来的 `dist/NyaDesk/nyadesk.exe` 实测）：`Shell_NotifyIconGetRect` 返回 `S_OK`；点击关闭按钮后窗口不可见而进程存活；左键图标后窗口重新可见；托盘菜单「退出」后进程结束、`NIM_DELETE` 与 `DestroyIcon` 都执行。重启 `explorer.exe` 后进程存活且图标矩形重新有效，`TaskbarCreated` 重注册生效。

## 依赖

- `pubspec.lock` 里 7 个传递依赖（clock、intl、matcher、meta、stack_trace、test_api、vector_math）退回 Flutter SDK 固定的版本。当前 SDK 把这几个包写成了精确版本，`pub get` 必然重解析；不提交这份 lock 就无法在干净环境里复现构建。

## 产物

- `NyaDesk-Setup-0.3.2.exe` — Windows x64 安装包
- `NyaDesk-win64-0.3.2.zip` — Windows x64 便携包
- `nyadesk_0.3.2_amd64.deb` — Debian 13 x64 安装包

这一版只改桌面外壳，Android 没有产品变更，因此不重新发布 APK。
