### NyaDesk 0.2.76

**跨网络直连修复。** 两台机器都拿到了可用的公网 IPv6，却仍然连不上，原因是本机把对方的打洞包全丢了。

#### 修复
- **打洞窗口错位时不再丢包。** 双方都在各自的 4 秒窗口里等对方的探测包，但这一次信令通道把 answer 拖了 9.9 秒：被控端在 `22:11:28`–`22:11:32` 探测，控制端要到 `22:11:37` 才开始，两边都在替对方"提前"发包，而 punch 层认不出窗口外的包，逐条记成 `probe packet for unknown transaction` 丢弃，最后各自 `PROBE_TIMEOUT`。现在提前到站的探测包按会话 ID 记最多 20 秒、每条会话 6 个源地址，窗口一开就回放，直连不需要两边时钟对齐。
- **被控端的会话期望延长到 25 秒。** 原来是写死的 12 秒，短于"等 answer + 4 秒探测 + 走中继"的最坏耗时，被控端先放弃，控制端随后发出的中继请求打到一个已经结束的会话上。
- **中继的 QUIC 握手单独给 10 秒**（直连仍是 3 秒）。中继要过两跳 WebSocket，对端可能几秒后才开始应答，3 秒的空闲超时会把健康的中继连接判死（现场日志：`relay quic dial failed ... elapsed_ms=3001`）。中继拨号与中继握手的总预算也相应放宽到 18 秒。
- 新增回归测试 `TestProbeSeesPeerProbeSentBeforeRoundStarted`：先让对端发包，再开窗口，必须立刻命中。

#### 打包
- 新增一条命令打全平台：`apps/desktop/scripts/release-all.ps1`（Windows 本机 + WSL 的 deb + Mac 构建机的 macOS 包 + Android APK），连不上的构建机自动跳过并说明原因；`scripts/publish-release.ps1` 负责"草稿 → 上传 → 校验 → 发布"。

#### 包

| 平台 | 文件 |
| --- | --- |
| Windows x64 安装版 | `NyaDesk-Setup-0.2.76.exe` |
| Windows x64 便携版 | `NyaDesk-win64-0.2.76.zip` |
| Ubuntu 24.04 x64 | `nyadesk_0.2.76_amd64.deb` |
| macOS x86_64 | `NyaDesk-0.2.76-macos-x86_64.dmg` / `.zip` |
| Android | `NyaDesk-Android-0.2.76-{arm64-v8a,armeabi-v7a,x86_64}-debug-signed.apk` |

APK 为调试签名，macOS 包为 ad-hoc 签名（无 Developer ID），首次打开需要右键 → 打开。
