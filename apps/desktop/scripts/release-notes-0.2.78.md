# 0.2.78

## 崩溃不再无迹可查

上一版控制端在会话中会瞬间消失，日志停在半句、没有异常记录、没有 dump。这一版补上黑匣子：

- **心跳**：后台线程每 2 秒把 pid、版本、工作集、句柄数、每条会话的采集/编码/解码指标和最后 120 行日志写进 `%APPDATA%\NyaDesk\logs\heartbeat.txt`。先写临时文件再原子替换，写到一半崩掉也不会留下截断文件。
- **异常退出上报**：下次启动发现心跳还在，就把上一次的现场归档为 `previous-session-<时间>.txt`，并在日志里写一条 `上次运行没有正常结束`，同时回显上次最后几行。
- **崩溃报告**：未处理异常会生成可读的 `crash-<时间>.txt`（异常码、模块+偏移、48 帧调用栈、心跳快照），并保留原有的 `.dmp`。
- **`std::terminate`** 也走同一套报告，覆盖未捕获异常、析构 joinable 线程这类不产生异常记录的退出。

下次崩溃后，先看 `previous-session-*.txt` 里 `updated` 停在哪一刻，最后一行日志就是死前最后一个动作。

## 状态栏归位

延迟/帧率胶囊、计时、信号格从标题栏左侧移到右侧，排在「控制中心」和窗口按钮之前。左侧只留对端名称和屏幕标签，不再挤压。

## 修复

- Go 测试 `TestProbeSeesPeerProbeSentBeforeRoundStarted` 在整包运行时会对 nil map 条目解引用而 panic（单跑不复现），已加空值保护。

## 产物

- Windows：`NyaDesk-Setup-0.2.78.exe`、`NyaDesk-win64-0.2.78.zip`
- Ubuntu 24.04：`nyadesk_0.2.78_amd64.deb`
- Android：沿用 0.2.77（本版未改动移动端）

包内 `nyadesk-net` / `nyadesk-host` / `nyadesk.exe` 的版本串均为 0.2.78，`nyadesk-host --version` 输出 `0.2.78`。
