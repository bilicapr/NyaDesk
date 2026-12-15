# NyaDesk 0.3.4

这一版是集中修复版：根据终审缺陷清单（F-01..F-44、P3 与候选）修复了桌面/移动端连接、媒体、输入、文件传输、安全边界与构建发布链路中的一批问题，并补齐对应测试。

## 连接与会话
- 桌面端重新走通 control + media 双命名管道：媒体通道完成 role=ui 握手后才接收 video/audio，修复桌面远程画面/音频永远收不到的问题。
- 补回入站协助批准 UI（允许控制 / 仅观看 / 拒绝），并修正 accept 报文 DTO；被控端可结束自己的共享会话。
- 修复移动端关闭/回调释放竞态（UAF 风险）：Go 引擎 Close 可从回调内安全调用，停止路径等待所有在飞回调返回后再释放 JNI 全局引用；JNI 回调线程按需 Attach/Detach。
- Android 控制器为连接与配对加入事务代次，迟到的成功/失败结果会被清理且不覆盖当前状态；iOS 退后台断开后保留重连路径与 Reconnect 提示。

## 媒体与输入
- Rust Windows 捕获、NVENC 输入缓冲锁、宿主捕获线程与音视频采集链路修正生命周期/释放顺序问题。
- Android 编码器修正 H.264 Annex B 起始码判定，避免每帧重复 00 00 00 01 与内联参数集误判；MediaProjection/Display 回调统一到控制执行器，避免主线程阻塞与停止后的释放竞态。
- Android 三指拖拽按手势起点累计质心位移，慢滑可达阈值，不再误发中键点击；移除未接通的 pointer capture 死代码。
- 修复 Windows 命名管道异步写超时后释放仍在使用缓冲区的问题；管道读/写加入背压与正确关闭语义。

## 安全与权限
- 控制类动作（画质、切屏、列屏、剪贴板、锁屏等）在 Go/Rust/Android 三端统一校验有效控制权限（view-only 拒绝）；撤销控制时取消在飞文件传输并释放 busy。
- Unix 配对码自动接受不再被 Rust host 硬拒：仍走 desktop portal 准备流程，portal 失败即拒绝，需人工批准的操作仍等待批准。
- 信令服务新增可信源 IP 解析、滑动窗口限流与失败指数退避（配对、注册）；设备自定义码配额计及已过期未清理的 owner；中继房间数/入房频率/每房端点数受限；未知信令帧直接丢弃不再写 KV；每设备收发信号桶限流。
- 设备信息不再暴露配对自定义码；剪贴板读取按 48KiB 上限截断到可投递帧，写入超限/失败明确告警，仅成功才推进序号/哈希。

## 文件传输与桌面设置
- 文件传输：另一会话的 EOF 不再中断活动传输；临时文件使用随机 .nyadesk-<hex>.part + create_new，发布用同目录 hard_link，拒绝符号链接与覆盖；失败清理；dry-run 释放不再注入按键事件。
- 桌面五个开关改为真实生效的设置，allow_connections 持久化并在信令/连接层执行；Windows 单实例互斥锁避免多开。
- 修复桌面设置页、调试日志页、协助页、统计监听与若干 UI 状态问题；macOS/Windows 窗口壳关闭与全屏恢复更稳健。

## 构建与发布
- 构建/发布脚本清理已移除的 Qt/CMake 依赖，统一为 Go + Rust(core/host/shell) + Flutter 路径；macOS 远程构建改用 SSH 密钥与显式主机指纹校验；toolchain 脚本只安装 Go 1.27.4 与嵌入式 Python。
- `.gitignore` 不再吞掉 apps 下的测试目录；文档同步到现行架构与打包内容。

## 验证
- 独立复核：F-01..F-44 44/44 fixed，P3 6/6，C 级候选全部核实（详见仓库审计记录）。
- 回归：Go 362 pass / 0 fail / 1 skip（需基准 URL），Rust core 35 pass、host 72 pass / 2 ignored（需音频端点或交互桌面）、shell 1 pass，Flutter 38 suites / 209 tests 全通过，Android JVM 26 suites / 127 tests 全通过，信令服务 verify 36 PASS。
- 未验证：无 macOS 工具链，Swift/iOS 未编译；Android 宿主会话管理 F-32/F-33 无独立 JVM 单测；真实双设备端到端未执行。

## 产物
- `NyaDesk-Setup-0.3.4.exe` — Windows x64 安装包
- `NyaDesk-win64-0.3.4.zip` — Windows x64 便携包
- `nyadesk_0.3.4_amd64.deb` — Linux x64 安装包（Debian 13 构建，Ubuntu 24.04+ 适用）
- `NyaDesk-Android-0.3.4-<abi>-debug-signed.apk` — Android 8.0+，arm64-v8a / armeabi-v7a / x86_64，单独发布于 `v0.3.4-android` Pre-release（附 `.sha256`）

## 已知问题
- macOS 仍按源码开发预览提供，本版未生成 macOS 包。
- Android APK 为调试签名（debug-signed），以 Pre-release 提供；安装时需允许未知来源。
