# NyaDesk

跨平台远程桌面：Windows / Linux（X11 + Wayland），Rust 底层媒体，Go 网络栈，
Qt Widgets 控制端，Cloudflare Worker 信令 + P2P 打洞，IPv6 优先。

## 架构

```
Qt UI (C++) ── C ABI ── Rust core (解码/渲染帧)
     │
     │ 本地 IPC（控制连接 + 媒体连接）
     ▼
Go nyadesk-net (P2P / QUIC / 信令)  ◀──QUIC/UDP──▶ 对端
     │
     ▼
Rust nyadesk-host (被控端：捕获/编码/注入)
```

信令经 Cloudflare Worker + Durable Objects；视频与输入端到端加密，不经服务端。

## 目录

| 目录 | 内容 |
|---|---|
| `core/` | Rust cdylib：屏幕捕获、H.264 编解码、输入注入、C ABI |
| `host/` | Rust 被控端守护进程 |
| `net/` | Go 网络栈：IPC、信令、STUN、打洞、QUIC 会话 |
| `ui/` | Qt6 Widgets 控制端（CMake） |
| `proto/` | IPC / 信令协议契约（三端共享） |
| `docs/` | 架构、版本、安全、Wayland 说明 |
| `scripts/` | 工具链安装与构建脚本 |

信令服务（Cloudflare Worker）是独立仓库
[NyaDesk_SERVER](https://github.com/bilicapr/NyaDesk_SERVER)，默认放在本仓库的同级目录
`../NyaDesk_SERVER`；`make e2e` / `make server-dev` 会自动使用它（可用
`NYADESK_SERVER_DIR` 覆盖）。

## 构建（Windows）

```powershell
# 1. 安装工具链（一次性，约 2GB；只做安装，不参与编译）
.\scripts\setup-toolchain.ps1
```

之后所有编译都走顶层 Makefile（GNU make）：

```bash
make            # cargo + go + cmake 全量构建
make test       # Rust / Go 测试
make deploy     # windeployqt 部署 Qt 运行库
make e2e        # 本机端到端：Worker + 双 net + host + 视频帧验证
make e2e-ui     # 同上，改为启动 Qt UI 并截图核验
make e2e-input  # 端到端输入链路（host 只记录不注入）
make dist       # 打包：dist/NyaDesk-win64.zip + dist/NyaDesk-Setup-<版本>.exe 单文件安装包
make clean
```

CMake 使用 Visual Studio 生成器，无需手工进 vcvars 环境。
依赖：Rust MSVC 工具链、VS2022 C++ 工作负载；脚本安装 Go、Python、CMake、Ninja、Qt6、GNU make。

## 快速开始（本机双实例）

```bash
# 直接双击 nyadesk.exe 即可：它会自动启动 bin 下的守护进程；
# 在被控端打开“允许他人远程协助”，控制端填入对方的设备 ID 或配对码后连接。

# 开发时也可以手动启动服务（例如需要看日志）：
bin/nyadesk-net.exe --profile default
bin/nyadesk-host.exe --profile default
```

`nyadesk` 的“设置 → 连接设置”可修改信令服务器与 STUN 列表，保存后守护进程自动重连。

## 状态

- [x] M0 工具链 + 骨架（make 构建、Qt+Rust FFI 联调通过）
- [x] M1 CF Worker 信令（wrangler dev 全量验证通过）
- [x] M2 Go 网络栈（本机 IPv6 打洞 + QUIC 联调通过）
- [x] M3 Rust 采集/编码/注入（Windows；Linux 采集与输入待实现）
- [x] M4 Qt 控制端（连接、远程画面、键鼠、设置）
- [x] M5 端到端联调（Windows 双实例；公网 P2P 待第二台设备验证）
- [ ] M6 打包与文档（dist 脚本已就绪；Linux 打包待做）

## 许可

待定。
