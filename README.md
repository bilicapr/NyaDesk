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
