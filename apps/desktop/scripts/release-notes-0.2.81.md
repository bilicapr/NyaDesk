# NyaDesk 0.2.81

桌面壳第一次把「连上之后能看见、能操作」接起来了。

## 会话视图

- 侧栏新增「远程会话」。一旦有活跃会话自动切过去，会话结束时退回远程协助页。
- 画面：`session_page.dart` 现在按 IPC 协议剥掉 30 字节视频头再把 Annex-B 喂给解码器，关键帧会先 flush。以前是把整包（含头）直接丢进去，解不出来。
- 缩放：按窗口做 letterbox，鼠标坐标反算回归一化值，不再因为黑边而错位。
- 输入：键、鼠标移动、按键、滚轮都通过 `kind 3` 的 JSON 信封发给 host。鼠标离开画面会释放所有按下的键，避免按键卡在远端。
- 键码：新增 `media/hid.dart`，覆盖字母、数字、标点、F1–F12、导航键、小键盘和修饰键；未收录的键不发。

## 验证

- `flutter analyze` 无告警；`flutter test` 11 项通过，其中两项真的加载 `nyadesk_core.dll` 解码一个红色测试帧，断言通道顺序与不透明度——这条链路以前从未被真正跑过。
- Windows 冒烟：装好的壳启动即 `Responding=True`，设备 ID 与验证码正常显示。

## 已知限制

- 会话画面的端到端验证没能在本机完成：这台机器的 DXGI 桌面复制不出帧，host 侧拿不到画面。信令、打洞、QUIC、输入四条链路此前已用 e2e 脚本验证过。
- Linux 包仍是 Qt 壳，界面与 Windows 不一致。
- Android 仍是 0.2.77，本轮没有 Android 改动。

## 包

- `NyaDesk-Setup-0.2.81.exe`
- `NyaDesk-win64-0.2.81.zip`
- `nyadesk_0.2.81_amd64.deb`
