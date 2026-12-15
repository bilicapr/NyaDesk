# NyaDesk Protocol v0.2

Status: **updated for v0.2 (backward-compatible with proto=1)**。三端（Go / Rust / C++）按本文档实现，改动需同步更新本文件与版本号。

## 1. 约定

- 整数一律 **little-endian**（LE）。
- 字符串 UTF-8。
- 字节序、字段偏移以本文件为准；未知字段忽略，未知 type 直接丢弃并计数。
- 协议版本：`1`。`hello` 中携带，不匹配则拒绝并返回 `PROTO_UNSUPPORTED`。
- 时间：Unix 毫秒（`i64`）；视频时间戳用微秒（`u64`）。
- 控制消息最大 **64 KiB**；视频帧最大 **16 MiB**（单帧 H.264 access unit）。
- 身份：设备本地 Ed25519 密钥对。**设备公钥指纹** = SHA-256(32 字节原始公钥) 的小写 hex。
  `device_id` = 对 SHA-256(pubkey) 从最高位起每 5 bit 取一个槽位（共 45 bit），映射到字母表
  `23456789ABCDEFGHJKLMNPQRSTUVWXYZ`，得到 9 字符。**QUIC 证书指纹**是另一个值 =
  SHA-256(证书 SPKI) 的小写 hex，只出现在 offer/answer 的 `cert_fingerprint` 字段。
- 设备 id 推导与 Worker（monorepo `apps/server/src/auth.ts: publicKeyIdentity`）必须逐位一致。

## 2. 本地 IPC

每种 profile 一套端点（profile 默认 `default`）：

- Windows：`\\.\pipe\nyadesk-net-<profile>`（控制）、`\\.\pipe\nyadesk-net-<profile>-media`（媒体）
- Linux / macOS：`$XDG_RUNTIME_DIR/nyadesk/<profile>/net.sock`（控制）、`net-media.sock`（媒体）。`XDG_RUNTIME_DIR` 应是仅含可打印 ASCII 字符、不含 `..` 路径段的绝对路径；如果未配置、不符合规则或完整媒体路径超过 103 字节，两个端点都改用 `/tmp/nyadesk-<euid>/<profile>/`。不使用 `TMPDIR`。守护进程仅在当前有效 UID 拥有的私有应用目录及其 profile 子目录下监听；Windows 命名管道不变。

连接建立后客户端首先发送 `hello`（控制连接），必须收到相同 `id` 的成功响应后才可调用业务方法。每条消息的帧格式：

```
u32 length      # = 1 (type) + payload length
u8  type        # 1 = JSON control, 2 = video frame, 3 = input event JSON, 4 = clipboard (reserved)
u8  payload[length-1]
```

控制连接承载 type 1、3；媒体连接承载 type 2。type 4 预留给剪贴板。

**媒体连接关联**：媒体连接建立后，客户端必须先发一条 type 1 JSON 控制消息：

```json
{"id":"m1","method":"media.hello","params":{"role":"ui"}}
```

服务端回 `{"id":"m1","ok":true}`。随后该连接只承载 type 2 视频帧；控制连接与该媒体连接通过
role（ui/host）关联。

### 2.1 控制消息（type 1，JSON 对象，UTF-8，无换行）

请求：

```json
{"id":"req-1","method":"session.connect","params":{}}
```

响应：

```json
{"id":"req-1","ok":true,"result":{}}
{"id":"req-1","ok":false,"error":{"code":"AUTH_FAILED","message":"..."}}
```

路由层在调用业务代码前校验消息和角色：控制、键鼠输入不超过 64 KiB，仅 UI 控制端可发键鼠，仅 Host 媒体端可发视频。已认证连接上的单条无效请求若有合法 `id`，返回关联的 `INVALID_REQUEST`；非法帧长度或持续的错误流量会断开该客户端。空闲连接保持打开，不完整的帧才会超时。

事件（无 id）：

```json
{"event":"session.state","data":{}}
```

方法：

| method | params | result |
|---|---|---|
| `hello` | `{role:"ui"\|"host", profile:string, proto:1, name?:string}` | `{device_id, name, platform, version, server_connected:bool}` |
| `device.info` | `{}` | `{device_id, name, platform, version, server_url, stun, auto_accept, allow_control, allow_connections, fps, bitrate_kbps, resolution, codec, allow_insecure_http, prefer_physical_udp, enable_relay, relay_url, relay_token_configured, relay_cross_origin, pairing_code, pairing_expires_at, pairing_refresh, pairing_mode, pairing_custom_code_set, server_connected}` |
| `pairing.create` | `{}` | `{code:"123456", expires_at:ms}` |
| `pairing.join` | `{code, password?}` | `{device_id, fingerprint}` |
| `session.connect` | `{device_id, password?, pairing_code?, mode:"view"\|"control"}` | `{session_id}` |
| `session.accept` | `{session_id, allow:{view:bool, control:bool}}` | `{}` |
| `session.reject` | `{session_id, reason}` | `{}` |
| `session.close` | `{session_id}`（仅关闭当前 IPC 角色拥有的会话） | `{}` |
| `session.stop_sharing` | `{session_id}`（仅本机 UI 可结束本机被控会话） | `{}` |
| `session.control` | `{session_id, action, ...}`（画质、切屏、锁屏、剪贴板、`force_idr` 等） | `{}` |
| `settings.update` | `{server_url?, stun?:[], auto_accept?:bool, allow_control?:bool, allow_connections?:bool, fps?:1..240, bitrate_kbps?:1..500000, resolution?:"auto"\|"native"\|"1080p"\|"720p"\|"540p", codec?:"h264"\|"hevc", allow_insecure_http?:bool, prefer_physical_udp?:bool, enable_relay?:bool, relay_url?:string, relay_token?:string, pairing_refresh?:string, pairing_mode?:string, pairing_custom_code?:string}` | `{}` |

> **`device.info` 字段说明**（CLI `cmd/nyadesk-net/rpc.go` 与移动端 `mobile/engine.go` 返回同一组字段，已按源码核对）：
> - `allow_connections`：是否允许其他设备连接本机（默认 `true`，仅在 `settings.update` 显式写入 `false` 后为 `false`）；`prefer_physical_udp`：是否优先物理 UDP 路径。
> - `relay_token_configured`（bool）与 `relay_cross_origin`（bool）：只报告是否配置了 relay token、当前 relay 地址是否与信令服务器跨源；`relay_token` 本身永不回显。
> - `pairing_mode`：`temporary` / `custom` / `both`；`pairing_refresh`：`after_session` / `5m` / `1h` / `12h` / `24h` / `off`；`pairing_code` / `pairing_expires_at` 为当前临时码及其过期时间（无有效临时码时为空串 / 0）。
> - `pairing_custom_code_set`（bool）：是否已配置自定义配对码。**`device.info` 不再返回秘密字符串 `pairing_custom_code`**：自定义码是长期共享秘密，只写不读；是否已设置只看 `pairing_custom_code_set`。当前 CLI 与移动端实现均不返回 `pairing_custom_code`（旧版客户端仍兼容读取该字段，但新服务端只会给出 `pairing_custom_code_set`）。
> - `settings.update` 可写 `allow_connections`、`prefer_physical_udp`、`relay_token` 以及 `pairing_refresh` / `pairing_mode` / `pairing_custom_code`；`relay_token` 与 `pairing_custom_code` 是只写凭据，不会在 `device.info` 或事件中回显。未提供的字段保持原值，显式 `false` / `[]` 会被应用。

Linux / macOS 桌面端需要两阶段授权：本机 UI 发送 `session.accept` 后，网络进程只记录本机同意的权限上限；等待 `host` 获得桌面授权并对同一请求再次发送 `session.accept` 后，才会发送信令 answer。最终控制权限取本机设置、用户选择和系统实际授予权限的交集。`control_revoked` 仅通知主控端禁用键鼠，实际拦截由被控端执行；屏幕共享授权结束时关闭会话。信令服务器协议不变。

事件：

| event | data |
|---|---|
| `session.state` | `{session_id, request_id?, state:"connecting"\|"authorizing"\|"connected"\|"closed"\|"failed", transport:"quic"\|"relay", addr?, peer_platform?, error?, recoverable?:bool}`（`peer_platform` 仅出现在控制端 `ui` 角色的 `session.state` 中，取自被控端 `auth_ok.platform`；旧对端可能缺失） |
| `session.permission` | `{session_id, view:bool, control:bool}` |
| `session.incoming` | `{session_id, from_device_id, from_name?, from_platform?, from_public_ip?, fingerprint, auto_accept, requires_approval, has_pairing_code, allow_control, fps, bitrate_kbps, resolution, codec}`（host 与需要审批时的本机 ui 侧收到连接请求） |
| `session.approved` | `{session_id, allow:{view:bool, control:bool}}`（由本机 UI 审批通过时通知 host） |
| `session.waiting_desktop` | `{session_id}`（通知本机 UI 正在准备桌面权限，可取消） |
| `session.stats` | `{session_id, rtt_ms:number, addr?, transport?}`（每秒更新实时 RTT） |
| `session.net_feedback` | `{session_id, rtt_ms:number, write_ms:number, video_queue_len:int, dropped:uint64, congested:bool}`（`nyadesk-net` 定期及拥塞时推给 `host` 控制管驱动 ABR） |
| `session.control` | `{session_id, action, ...}`（对端或本地网络层转发的控制指令，含 `force_idr` 和 `control_revoked`） |
| `pairing.updated` | `{code:"123456", expires_at:ms}` |
| `device.status` | `{online:bool, error?:string}` |
| `device.online` | `{device_id, online:bool}` |
| `network.changed` | `{ok:true}`（本机网卡 IP 变化时触发） |
| `error` | `{code, message}` |

Desktop outbound session events may include `request_id`, the local IPC `session.connect`
request's ID. Events can arrive before the response; use it to associate pre-response
state with the pending request, then use `session_id` to route the session's media
and events. It is never sent to the remote peer.

### 2.2 输入事件（type 3，JSON）

由控制端 `ui` 发往 net，net 转发给对端，再由对端 net 投递给 `host`：

```json
{"session_id":"...","event":{"kind":"key","code":4,"down":true}}
{"session_id":"...","event":{"kind":"mouse_move","x":0.5,"y":0.5,"screen":0}}
{"session_id":"...","event":{"kind":"mouse_button","button":1,"down":true}}
{"session_id":"...","event":{"kind":"wheel","dx":0,"dy":-1}}
{"session_id":"...","event":{"kind":"key_text","text":"你好"}}
```

- `key.code` 为 USB HID Usage Code（Keyboard/Keypad page 0x07）。
- `mouse_move` 坐标归一化到 [0,1]，相对目标屏幕 `screen`；由 host 换算为像素坐标。
- 断线、关闭会话、授权撤销时，双方清空按下的键并请求释放。

### 2.3 视频帧（type 2，二进制）

```
u64 session_id      # net 分配的会话内部 id（host/ui 侧与 session 对应）
u64 seq             # 帧序号，单调递增
u8  flags           # 位定义见下表（100% 向后兼容）
u8  screen          # 屏幕序号
u16 width
u16 height
u64 pts_us
u8  nal[...]        # Annex-B H.264 / HEVC / AV1 access unit
```

`flags`（偏移 16，`u8`）位定义：

- `bit 0 (0x01)`：`FLAG_KEYFRAME` (IDR)
- `bit 1 (0x02)`：`FLAG_CONFIG` (含 SPS/PPS/VPS)
- `bit 2 (0x04)`：`FLAG_SCREEN_CHANGED`
- `bits 3..4 (mask 0x18, shift 3)`：`CODEC_ID`：`0`=legacy/auto, `1`=H.264, `2`=HEVC, `3`=AV1
- `bit 5 (0x20)`：`FLAG_COLOR_BT709`（`0`=BT.601, `1`=BT.709）
- `bit 6 (0x40)`：`FLAG_COLOR_FULL_RANGE`（`0`=Limited, `1`=Full）
- `bit 7 (0x80)`：reserved (0)

### 2.4 音频帧（QUIC 音频流，host → ui，二进制；流序见 §4）

音频是观看向能力：会话有 `view` 权限即可接收，`session.control{action:"audio", enabled:bool}`
由控制端请求开关（默认开启）。host 采集本机系统声音，按 20ms 一块编码为 PCM 后写入音频流；
控制端只读该流。

```
u32 LE length        # 头 + payload 的总字节数（length - 16 为 PCM 字节数）
u64    seq           # 帧序号，单调递增
u32    sample_rate   # 16000
u16    channels      # 1
u8     format        # 0 = s16le 交错采样
u8     reserved      # 0
s16    pcm[...]
```

- 首版固定 16 kHz 单声道 s16le（32 KB/s ≈ 256 kbps），后续可在同一流内按帧头字段升级。
- host 侧没有音频设备或采集失败时不写流；控制端 `audio` 开关关闭时忽略收到的帧。
- 丢帧策略：控制端 `ReadAudio` 缓冲有界，拥塞时丢弃整帧而不是阻塞视频流。

### 2.5 剪贴板（QUIC 控制流，JSON）

文本剪贴板走既有 `session.control` 消息，双向：

```json
{"session_id":"...","action":"clipboard","text":"..."}
{"session_id":"...","action":"clipboard_sync","enabled":true}
```

- 只有会话具备有效 `control` 权限且 `clipboard_sync` 开启时才参与同步（view-only 不发送、不接收）。
- 文本上限 64 KiB（`MAX_CLIPBOARD_BYTES`）；由于控制帧整体上限 64 KiB，实际发送方应将
  UTF-8 文本截断到 48 KiB，避免 JSON 包装后超限。
- 发送方按内容哈希去重，避免写回环。
- 富文本/图片剪贴板预留为后协商流（见 §4），首版不实现。

### 2.6 文件传输（控制面 JSON + 数据面 QUIC 流，二进制）

控制端（`ui`）向被控端（`host`）发送文件，需要有效 `control` 权限：

```json
{"action":"file_send","transfer_id":"...","name":"报告.pdf","size":123456,"sha256":"..."}
{"action":"file_accept","transfer_id":"..."}
{"action":"file_reject","transfer_id":"...","reason":"..."}
{"action":"file_cancel","transfer_id":"..."}
{"action":"file_done","transfer_id":"...","ok":true,"saved_name":"报告.pdf"}
```

- `file_send`/`file_accept`/`file_reject`/`file_cancel`/`file_done` 均为 `session.control` 消息。
- 数据面：`file_accept` 后由控制端按 §4 的顺序约定打开一条新的双向流作为文件数据流，
  按顺序写入文件字节，写完关闭发送方向；被控端校验 `size` 与 `sha256` 后回复 `file_done`。
- `transfer_id` 为发送端生成的随机标识（≤64 字节），同会话内唯一；同一时间只允许一个进行中的传输。
- `name` 只取基名：被控端清洗路径分隔符与控制字符，重名时追加 ` (n)`；
  拒绝绝对路径、`..`、空名与超过 255 字节的名字。
- 单文件上限 2 GiB；`size` 必须为正整数。被控端保存到用户下载目录下的 `NyaDesk` 子目录。

## 3. 信令（Cloudflare Worker）

### 3.1 HTTP API

所有请求/响应 `Content-Type: application/json`；除注册外需要 `Authorization: Bearer <device_token>`。

| method | path | body | resp |
|---|---|---|---|
| POST | `/v1/devices/begin` | `{device_id, pubkey_b64}` | `{challenge_b64, expires_at}` |
| POST | `/v1/devices/complete` | `{device_id, challenge_b64, signature_b64, name, platform}` | `{device_token, device_id}` |
| POST | `/v1/pairings` | `{}` | `{code, expires_at}` |
| POST | `/v1/pairings/lookup` | `{code}` | `{device_id, fingerprint, online:bool}` |
| POST | `/v1/token/revoke` | `{}` | `{ok:true}` |
| GET | `/v1/ws` | `Authorization: Bearer` | WebSocket upgrade |
| GET | `/v1/relay` | `Authorization: Bearer` + `?session_id=<id>&role=client\|host&peer=<device_id>` | WebSocket binary relay upgrade（对称 NAT 兜底承载端到端加密 QUIC 包，单帧 ≤ 4 KiB） |
| GET | `/v1/health` | - | `{ok:true, version}` |

签名消息：`NyaDesk-register:<device_id>:<challenge_b64>`，Ed25519，Base64。
`device_id` 必须等于由 `pubkey` 计算的 9 位 Base32；`begin` 的挑战 5 分钟有效、一次性。
`fingerprint` 为设备公钥 SHA-256 hex（Worker 由注册公钥计算并保存）。

临时配对码：6 位数字，默认 TTL 5 分钟，`lookup` 原子消费一次。自定义码是 6 位 ASCII 英文字母或数字，区分大小写，在有效期内可重复查找。两种方式共用设备/来源限流
（MVP：每设备 10 次/分钟，全局每 IP 30 次/分钟）。

### 3.2 WebSocket 消息

客户端 → 服务端：

```json
{"type":"hello","proto":1}
{"type":"signal","to":"<device_id>","payload":{"kind":"offer","session_id":"...","candidates":[],"cert_fingerprint":"...","password_required":false}}
{"type":"signal","to":"<device_id>","payload":{"kind":"answer","session_id":"...","candidates":[],"cert_fingerprint":"..."}}
{"type":"signal","to":"<device_id>","payload":{"kind":"candidate","session_id":"...","candidate":{"addr":"...","family":"ipv4","type":"srflx"}}}
{"type":"signal","to":"<device_id>","payload":{"kind":"relay","session_id":"..."}}
{"type":"signal","to":"<device_id>","payload":{"kind":"reject","session_id":"...","reason":"..."}}
{"type":"ping","t":0}
```

> 注：WebSocket 心跳固定发送字面量 `{"type":"ping","t":0}` 以命中 Cloudflare Durable Object WebSocket Hibernation 自动响应（`{"type":"pong","t":0}`），避免唤醒休眠 DO。配对码 `PairingDO` 按首位数字（`shard-0`..`shard-9`）分片以水平扩展。

服务端 → 客户端：

```json
{"type":"hello_ok","device_id":"...","proto":1}
{"type":"signal","from":"<device_id>","payload":{...}}
{"type":"peer_online","device_id":"...","online":true}
{"type":"error","code":"...","message":"..."}
{"type":"pong","t":0}
```

`candidate` 对象：

```json
{"addr":"[2001:db8::1]:4433","family":"ipv6","type":"srflx|host"}
```

- `offer` 由**控制端**发起，`answer` 由被控端返回；控制端为 QUIC `Dial` 方，被控端 `Listen`。
- **授权前置**：被控端 net 收到 offer 后不得立即回复 answer；先通过 IPC 向 `host` 推送
  `session.incoming`，等 `host` 调用 `session.accept`（或 `session.reject`）后，才发送 answer、
  公告 candidate 并开始打洞。QUIC 建立后仍执行 §4 的 `auth` 授权。
- 双方都向对方 candidate 发 UDP 探针；探针包 = 4 字节魔数 `0E 59 00 00` + 会话 id 的
  `u64 LE`（与视频帧头中的数值相同，不是十进制字符串截断）。首字节 `0x0E` 高两位为 `00`，
  会被 quic-go 分流到 `ReadNonQUICPacket`。
- 身份验证：QUIC 自签证书 SPKI 指纹必须等于 `payload.cert_fingerprint`；不匹配立即断开并报
  `PEER_IDENTITY_MISMATCH`。
- 授权：QUIC 控制流首条消息为 `auth`，见 §4。

## 4. QUIC 会话

一个会话一个 QUIC 连接。双方 `tls.Config.NextProtos = ["nyadesk/1"]`，TLS 1.3，自签证书，
0-RTT 关闭。流分配：

| 顺序（打开顺序决定 stream id） | 用途 |
|---|---|
| 1 | 控制（双向 JSON 行，每行一个对象；客户端首条流，id=0） |
| 2 | 视频（控制端打开并立即发空 FIN 表示只接收；被控端写帧，id=4） |
| 3 | 输入（仅当协商权限含 control 且控制端不是本地 view-only 时创建；控制端写 `{"event":{...}}` JSON 行；被控端读） |
| 4 | 音频（仅当 caps 含 `audio` 时创建；控制端打开并立即发空 FIN；被控端写帧 §2.4） |
| 预留 | 文件（`file_accept` 后控制端打开，单向写文件字节） |
| 预留 | 剪贴板富文本（文本走控制流 §2.5） |

stream id 由 quic-go 按打开顺序分配（客户端发起的双向流为 0,4,8,...），双方必须按上表顺序
打开/接受；接收方校验 id 为偶数且严格递增，不硬编码具体数值。

视频流上的帧格式：`u32 LE length` + **30 字节帧头** + H.264 NAL；帧头字段与 §2.3 完全一致
（8+8+1+1+2+2+8 = 30）。整个 payload 与本地媒体连接 type 2 的 payload 相同（不含 IPC 的
`length+type` 包装）。会话 id 在二进制帧头与 IPC 中是 `u64`；在控制流/输入流 JSON 中是
无前导零的十进制字符串（避免 JSON number 精度问题），表示同一个数值。

控制流首条消息：

```json
{"type":"auth","session_id":"...","password":"...","caps":["bin_input","deflate_ctrl","audio"]}
```

被控端回复：

```json
{"type":"auth_ok","permission":{"view":true,"control":true},"caps":["bin_input","deflate_ctrl","audio"],"platform":"Android"}
{"type":"auth_fail","reason":"..."}
```

`platform` 是被控端的友好平台名（`Windows` / `Linux` / `macOS` / `Android` 等，与 `session.incoming.from_platform` 同风格），控制端据此识别对端类型（例如安卓被控端显示导航键）；旧版被控端不回该字段，控制端须按缺失处理。控制端角色在 `session.state` 中以 `peer_platform` 转出该值。

`permission.control=false` 时仅传输视频。请求端的 local view-only 状态作为内部提示字段
`view_only:true` 出现在 `auth` 中（不出现在 `auth_ok`），供被控端判断是否需要等待输入流；
第三方实现可忽略，但协商 `audio` 且本端 view-only 时建议发送，避免流顺序歧义。

- **能力协商（`caps`）**：
  - `bin_input`：流 8 上支持紧凑二进制输入帧（`0x01` mouse_move 6B、`0x02` mouse_button 3B、`0x03` key 4B、`0x04` wheel 5B），复杂/浮点/文本事件自动回退 JSON 行。
  - `deflate_ctrl`：流 0 上 ≥ 512 字节的控制消息可用 raw deflate + base64 封装为 `{"type":"control_z","z":"..."}`（解压上限 1 MiB）。
  - `audio`：会话期间额外创建音频流（§2.4）；不协商则不打开/不接受该流。
- **音频开关**：控制端可用 `session.control{action:"audio","enabled":bool}` 请求暂停/恢复被控端采集；
  被控端未实现该开关时应持续发送，控制端本地忽略即可。
- **流 0 心跳与 RTT 回传**：客户端每秒发送 `{"type":"ping","t":<ms>,"rtt_ms":<last_rtt_ms>}`，服务端回 `{"type":"pong","t":<ms>}` 并同步获取实时 `rtt_ms` 用于驱动 `session.net_feedback` ABR。
- **对称 NAT Relay 兜底**：直连 UDP 打洞或拨号失败时，控制端发送 `kind:"relay"` 信令，双方连接 `/v1/relay` 建立二进制 WebSocket 隧道并作为 `net.PacketConn` 运行完全相同的端到端 TLS 1.3 + SPKI 钉扎 QUIC 会话（`transport:"relay"`）。

## 5. 错误码

- 信令/授权：`AUTH_FAILED`, `PAIR_CODE_INVALID`, `PAIR_CODE_EXPIRED`, `DEVICE_OFFLINE`,
  `SIGNAL_REJECTED`, `RATE_LIMITED`, `PROTO_UNSUPPORTED`, `TOKEN_INVALID`
- 网络：`CANDIDATES_EMPTY`, `PROBE_TIMEOUT`, `QUIC_HANDSHAKE_FAILED`,
  `PEER_IDENTITY_MISMATCH`, `RELAY_UNAVAILABLE`, `QUIC_WRITE_TIMEOUT`, `NETWORK_LOST`
- 媒体/输入：`CAPTURE_FAILED`, `ENCODE_FAILED`, `DECODE_FAILED`, `PERMISSION_DENIED`,
  `NOT_SUPPORTED`
