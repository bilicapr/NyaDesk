# NyaDesk_SERVER

NyaDesk 的信令服务：Cloudflare Worker + SQLite-backed Durable Objects。
负责设备注册（Ed25519 签名挑战）、一次性配对码、在线状态与 offer/answer/candidate 转发。
视频与键鼠流量不经过这里（P2P QUIC 直连）。

## 开发

```bash
npm install
npm run dev        # wrangler dev，默认端口 8787
npm test           # tsc --noEmit
npm run verify     # 端到端验证（需先 npm run dev）
```

本地端到端联调由主仓库 NyaDesk 的 `make e2e` 驱动：脚本默认找同级的
`../NyaDesk_SERVER`（可用 `NYADESK_SERVER_DIR` 覆盖）。

## Docker 自托管

```bash
docker compose up -d --build
docker compose ps
curl http://127.0.0.1:12827/v1/health
```

容器内用 `wrangler dev` 的本地 workerd 模式运行，不需要 Cloudflare 账号。
Local Explorer / Observability 已在镜像里关闭（`X_LOCAL_EXPLORER=false`、
`X_LOCAL_OBSERVABILITY=false`）；这两个是免鉴权的本地管理接口，别打开再暴露端口。

设备注册、令牌和 Durable Objects 的 SQLite 状态都在宿主目录 `./data`（实际状态根是
`./data/v3`，容器内 `/data`）。`docker compose down` 不会删它，手动删除 `./data`
才会清空。备份或迁移前先 `docker compose stop signal`，再连同 `-wal`/`-shm` 整个
目录一起拷；运行中直接拷是 WAL 活动库，可能拿到不一致的快照。

宿主端口用 `SIGNAL_PORT` 覆盖，默认 12827。默认监听 `0.0.0.0`；如果前面有 TLS 反代，
建议 `SIGNAL_BIND=127.0.0.1` 只让本机反代访问，或在防火墙上关掉 12827。

对公网提供服务时请在容器前放 TLS 反代（Caddy/Nginx），并确保 WebSocket 的
`Upgrade` / `Connection` 头透传。反代必须覆盖 `CF-Connecting-IP` 为真实客户端 IP
（Nginx: `proxy_set_header CF-Connecting-IP $remote_addr;`；Caddy:
`header_up CF-Connecting-IP {remote_host}`），否则客户端可以自带这个头绕过按 IP 的
配对限流（30 次/分钟）。Miniflare 在缺头时会注入对端 IP，但该头本身不可信。

健康检查只探 `/v1/health`（进程存活），不校验 DO 存储；存储只读或损坏时它仍可能
报 healthy，排查时请直接打一次注册/配对接口。

## 与主仓库的契约

- 协议文档：`NyaDesk/proto/protocol.md`（HTTP 路由、WS 消息、字段与错误码）。
- `src/auth.ts` 的 `publicKeyIdentity` 推导 device_id 的算法必须与
  `NyaDesk/net/internal/device` 逐位一致（45 bit、5 bit/字符、Base32 字母表）。
- 信令 payload 校验（`cert_fingerprint` 等字段）以协议文档为准。

## 部署

```bash
npx wrangler login
npx wrangler deploy
```

免费额度注意：DO 请求按条计费，持续视频中继不适用此服务；只做信令。
