# NyaDesk 信令服务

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

本地端到端联调由 monorepo 的 `apps/desktop/Makefile`（`make e2e`）驱动：
脚本默认使用本目录（`apps/server/`，可用 `NYADESK_SERVER_DIR` 覆盖）。

单独跑 `npm run verify` 时，可以用 `npm run dev -- --var PAIRING_TTL_MS:1000 --persist-to .data/verify`
启动测试实例。这样使用独立测试数据，配对码过期用例也不必等待默认的五分钟。

## 代码结构

- `src/index.ts` 只装配 Worker 和 Durable Object 导出。`src/http/` 统一处理路由、Bearer 格式、
  JSON 与 WebSocket 升级检查，再按设备、配对和连接分发请求。
- `src/device/` 分别负责注册凭据、在线会话、信令校验和在线状态通知；`DeviceDO` 转接存储、RPC 和 WebSocket 事件。
- `src/pairing/` 保存配对码规则和限流策略。验证码按首字符分片，创建与查询共用 `rate` 对象的限额。自动生成的临时码仍为 6 位数字；自定义码支持 6 位 ASCII 英文字母或数字，区分大小写。
- `RelayDO` 只转发一对互相匹配的设备之间的二进制帧。同一设备可重连其角色，不会把另一端断开。

所有 JSON 请求体以 UTF-8 字节数计，最大 64 KiB。未知路径返回 `404`；已知路径使用错误方法
返回 `405`（含 `Allow`）；超限返回 `413`。可选的配对参数 `ttl_ms` 和 `renew` 分别接受有限数字和
布尔值，续期时必须附上六位 `code`。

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

宿主端口用 `SIGNAL_PORT` 覆盖，默认 12827。默认只绑定 `127.0.0.1`：容器自身
不终结 TLS，直接对外暴露 12827 就等于用明文 HTTP/WS 承载设备令牌和信令。
对公网提供服务只在 `127.0.0.1` 上由 TLS 反代（Caddy/Nginx）接管，反代再转发到
这个端口。确实需要直连（内网调试等）时才显式设 `SIGNAL_BIND=0.0.0.0`，并自行
保证那条链路不可被外部访问。

反代必须透传 WebSocket 的 `Upgrade` / `Connection` 头。按来源地址的配额（30 次/分钟）
默认关闭：没有反代覆盖时，客户端可以自带 `CF-Connecting-IP` 之类的头，信任它等于把
限额拱手让出。由反代覆盖该头的部署请显式声明它是自己的入口头，并让反代覆盖真实客户端 IP
（Nginx: `proxy_set_header CF-Connecting-IP $remote_addr;`；Caddy:
`header_up CF-Connecting-IP {remote_host}`）：

```bash
docker compose --env-file .env up -d    # .env 里写 TRUSTED_CLIENT_IP_HEADER=CF-Connecting-IP
```

不设或设为 `none` 时，配对请求只受按设备的限额（10 次/分钟）约束，按来源的桶不参与。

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
