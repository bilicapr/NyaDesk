# NyaDesk

NyaDesk 是一款远程桌面与远程协助工具：P2P QUIC 直连优先、可回退加密中继，覆盖 Windows/Linux 桌面端与 Android 端。

## 仓库结构

```
apps/
├── desktop/   Windows/Linux 桌面客户端：Rust core/host + Go net 守护进程 + Qt6 UI
├── server/    Cloudflare Worker 信令与中继服务（SQLite Durable Objects）
└── android/   Android 客户端：Flutter 壳 + Kotlin + JNI + 嵌入式 Go 引擎
```

三个子项目由原独立仓库经 git subtree 合并，提交历史保留。

## 构建入口

| 目标 | 位置 | 命令 |
| --- | --- | --- |
| 桌面客户端 | `apps/desktop/` | `make`（详见 [apps/desktop/README.md](apps/desktop/README.md)） |
| 信令服务 | `apps/server/` | `npm ci && npm run dev` |
| 端到端联调 | `apps/desktop/` | `make e2e`（自动使用 `apps/server/`） |
| Android | `apps/android/` | `scripts/package-debug.ps1`（需 JDK 21，详见 [apps/android/README.md](apps/android/README.md)） |

## 文档

- 桌面端说明：[apps/desktop/README.md](apps/desktop/README.md)
- 架构与协议：[apps/desktop/docs/architecture.md](apps/desktop/docs/architecture.md)、[apps/desktop/proto/protocol.md](apps/desktop/proto/protocol.md)
- 信令服务：[apps/server/README.md](apps/server/README.md)
- Android：[apps/android/README.md](apps/android/README.md)

## License

GPL-3.0，见 [LICENSE](LICENSE)。
