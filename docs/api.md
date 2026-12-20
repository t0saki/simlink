# Simlink 网关接口文档（v1）

- 版本：v1 草案，2026-12-20
- 读者：网关小服务（国内家里那台机器上的 HTTPS 服务）和 Asterisk 拨号计划的实现者
- 参考实现：`mock-gateway/mock_gateway.py`（除 `/admin/*`、`/mock/*` 外行为与本文一致；不一致时以本文为准，并修 mock）
- app 侧实现：`ios/Packages/SimlinkKit/Sources/SimlinkCore`（`HTTPGatewayClient`、`GatewayEventStream`、`Pairing`）

本文定义 iPhone app 与网关之间的全部约定：HTTPS 接口、事件流、推送负载、来电/去电编排、对 Asterisk 配置的要求。

---

## 1. 总则

### 1.1 传输与鉴权

- 生产环境只走 HTTPS（证书要能被 iOS 默认信任）。根地址不写死，由配对链接带给 app，可以带路径前缀（如 `https://gw.example.com:8443/gw`），所有路径都拼在它后面。
- 除 `POST /v1/pair` 外，所有 `/v1/*` 请求都带 `Authorization: Bearer <token>`。token 无效或已撤销一律返回 **401**，app 收到后停止一切重试并引导用户重新配对。
- 请求体和响应体都是 `application/json; charset=utf-8`。成功但无内容返回 **204**（无响应体）。
- app 对普通接口的超时是 15 秒，不自动重试（由上层决定）。服务端每个接口都应在 1 秒内返回，耗时操作（发短信、呼叫）一律异步，结果通过同步流和事件流告知。
- 服务端应忽略请求里不认识的字段；app 也会忽略响应里不认识的字段。新增字段不升版本号，改语义才升 `/v2`。

### 1.2 时间与 ID

- 时间一律是 **Unix 毫秒整数**（JSON number），字段名以 `_ts` 结尾。
- 短信 ID：服务端生成的不透明字符串（mock 用 `m_<16 hex>`），app 不解析。
- 通话 ID：**小写 UUID 字符串**。来电由服务端生成；去电由 app 生成并在 SIP INVITE 里带给服务端（见第 6 节）。接口里的通话 ID 大小写不敏感，服务端按小写存。

### 1.3 号码规范化

**由服务端负责**，app 把规范化后的串当作不透明的会话键（`peer`），只在显示时格式化：

| 来源 | 规范化结果 | 例 |
|---|---|---|
| 中国大陆手机号、固话 | E.164 | `13800138000` → `+8613800138000`；`021-58881234` → `+862158881234`；`010-62345678` → `+861062345678`；`0086 138…` → `+86138…` |
| 服务短号、通道号 | 原样数字，不加国家码 | `10086`、`95588`、`106575001234567`、`1069070069` |
| 字母发件人 | 原样 | `Apple` |
| 隐藏号码 / 无主叫 | 空串 `""` | Asterisk 给的 `anonymous`、`unknown` 等都转成空串 |
| 国际号码 | E.164 | `+6591234567` |
| 国际冠字 `00` + 非 86 国家码 | 改写成 `+`，即 E.164 | `0065 9123 4567` → `+6591234567`；`00852 9123 4567` → `+85291234567` |
| `+86` / `0086` 后面多写了长途冠字 `0` | 去掉这个 `0` | `+86 010 62345678`、`+86 (0)10 6234 5678`、`0086 010 62345678` → `+861062345678`；`+86 0138 0013 8000` → `+8613800138000` |

- 输入里的全角数字、全角 `＋`、全角括号和横线先折成半角（粘贴来的号码常见），再按上表处理。
- 发短信时 app 传的 `to` 可能是用户手输的（`138 0013 8000`、`+86 138…`），服务端规范化后存储，响应和同步事件里的 `peer` 是规范化后的值。**app 以响应里的 `peer` 为准**（乐观插入的本地行靠 `client_id` 对账，见 3.4）。
- 同一个对端必须永远规范化成同一个串，否则会话会被拆成两个。
- 固话规则：`0` 开头（不是 `00`）、总长 10–12 位的数字串视为"长途冠字 0 + 区号 + 号码"，去掉 `0` 补 `+86`。
- 带 `+86` 的号码不会是通道号：`+86 10 6xxx xxxx` 是北京固话，不是 `106` 短信通道。通道号只以不带国家码的原样数字出现。
- app 的 `PeerInput.normalize`（用户手输的号码）和显示分类 `Peer` 与上面这套规则一致：长途冠字 `0`、`0086` 都等同 `+86`；`+` 或 `00` 开头的非 86 号码算国际号码，`00` 开头的改写成 `+`。
- 隐藏号码会话的 `peer` 是空串，所有带 `peer` 的接口（3.7 的标已读、删会话）都必须接受空串。

### 1.4 错误格式

非 2xx 响应体统一为：

```json
{"error": {"code": "modem_offline", "message": "模块不在线"}}
```

`code` 是给程序看的稳定字符串，`message` 是服务端写的说明，**只供日志和兜底**。`error` 里可以带额外字段（如 409 `call_ended` 带 `call`）。

app 的界面有多种语言（简体中文、英文），服务端不知道手机用的是哪种：

- 下表里的 `code` app 都认识，由 app 按界面语言显示自己的文案，**不显示 `message`**（app 侧的对照表是 `GatewayError.message(forCode:)`）。
- 只有不认识的 `code`，app 才回退显示 `message` 原文（服务端写什么语言就显示什么语言）。所以 `message` 要写成人能看懂的一句话，不能含号码、正文等隐私。
- 新增 `code` 时，先在 app 里加上对应文案，否则用户看到的是 `message` 原文。

| HTTP | code | 含义 | app 的处理 |
|---|---|---|---|
| 400 | `bad_request` / `bad_json` | 参数缺失或类型不对、收件号码不合法 | 不重试，记日志 |
| 400 | `bad_code` | 配对码无效或已过期 | 提示重新扫码 |
| 400 | `too_long` | 短信超过 `limits.sms_max_chars`（按 Unicode 码位计数，见 2.5） | 提示用户 |
| 401 | `unauthorized` | token 无效/已撤销 | 停止重试，回到配对页 |
| 403 | `emergency_blocked` | 紧急号码，仅服务端配置为拒绝时（仅去电，见 6.3） | 按呼叫失败显示原因 |
| 404 | `not_found` | 资源不存在 | 视接口而定（见各接口） |
| 409 | `busy` | 模块正在通话中 | 提示"线路忙" |
| 409 | `call_ended` | 对已结束的通话做操作 | 按已结束处理 |
| 409 | `conflict` | 其他状态冲突 | 不重试 |
| 410 | `cursor_expired` | 同步游标失效 | 清空本地库，从 `0` 重新同步 |
| 429 | `rate_limited` | 频率限制（配对、发短信；反代统一限流时任何接口都可能） | 稍后重试 |
| 500 | `internal` | 服务端内部错误 | 可重试 |
| 503 | `modem_offline` | 模块不在线（或 VoLTE 未注册，对通话而言） | 显示模块离线，可重试 |

app 把 401 / 410 / 503 `modem_offline` / 409 `busy` 映射成专门的错误，其余按 `server(status, code, message)` 处理；连不上、超时等算传输层错误。**可重试**的是：传输层错误、503 `modem_offline`、409 `busy`、408（反代超时）、429、其他 5xx。

app 的待办队列（3.7 的标已读、删除，以及 `calls/seen`）按顺序送达，遇到错误时：

| 错误 | 处理 |
|---|---|
| 传输层错误、`modem_offline`、`busy`、408 | 留在队首稍后重试，**不限次数** |
| 5xx、429 | 稍后重试；同一条**连续失败满 8 次**就丢弃，并从 `"0"` 全量重同步（本地乐观更新已和服务端不一致） |
| 404 | 目标已不存在，视为已完成 |
| 其他 4xx（`bad_request`、`conflict` 等） | 服务端明确拒绝，丢弃这条，只记日志（不含号码和正文），**不**全量重同步 |
| 401 | 整个队列停下，引导重新配对 |

---

## 2. 配对与设备

### 2.1 配对链接

服务端生成一次性配对码，做成二维码给用户扫：

```
simlink://pair?u=<base64url(网关根地址)>&c=<配对码>
```

- `u`：根地址的 UTF-8 字节做 base64url（RFC 4648 §5），**不带填充**。根地址必须是 `http://` 或 `https://`，不带查询串和片段，末尾的 `/` 可有可无。
- `c`：配对码。建议 ≥ 128 bit 随机、URL 安全字符、10 分钟有效、用一次即作废。
- app 会对 `http://` 且指向公网地址的根地址显示醒目警告（只允许 localhost、回环、私网、`.local` 用于开发）。

### 2.2 `POST /v1/pair`（无需鉴权）

```json
// 请求
{"code": "mock-pair-code", "device_name": "我的 iPhone"}
// 200
{"device_id": "d_3c04d30a143a", "token": "2jWo0-0Io…", "push_key": "Exxpwtc6RLMF…Lp8="}
```

- `token`：长期有效的不透明 bearer token（≥ 256 bit 随机）。服务端只存哈希。
- `push_key`：32 字节随机数的标准 base64（带填充），用于推送正文加密（见 5.4）。每台设备一把。
- 错误：400 `bad_code`；429 `rate_limited`（建议同一来源每分钟 ≤ 5 次）。

### 2.3 `PUT /v1/device`

上报设备信息和推送 token。字段都可选，只发有值的；服务端**按字段合并**：请求里没带的字段保持上次的值不变，不是整体替换。204。

```json
{
  "name": "我的 iPhone",
  "apns_token": "9f1c…e07a",     // 普通通知（UIApplication 注册远程通知得到的 device token）
  "voip_token": "4be2…19d3",     // PushKit（PKPushRegistry 的 VoIP token）
  "push_env": "sandbox",         // sandbox | production，决定打 APNs 哪个环境
  "bundle_id": "com.example.simlink",  // 决定 apns-topic（VoIP 用 <bundle_id>.voip）
  "app_version": "1.0 (12)",
  "os_version": "27.1",
  "locale": "zh_CN"
}
```

推送相关字段的格式：

| 字段 | 格式 | 说明 |
|---|---|---|
| `apns_token`、`voip_token` | 系统给的 token 字节逐字节转成**十六进制小写**，不带空格和尖括号（现在是 32 字节 = 64 个字符，但长度不保证，服务端别写死） | 两个是不同的 token，不能混用：VoIP 推送只能发往 `voip_token`，普通通知只能发往 `apns_token` |
| `push_env` | `sandbox` 或 `production` | app 按自己签名里的 `aps-environment` 填：`development` → `sandbox`，`production` → `production`。**取值来源是包里实际签名用的描述文件**（运行时读 `embedded.mobileprovision`），不是构建配置：Xcode 签名时按描述文件改写 `aps-environment`，所以 Xcode 直接装到手机的包不论 Debug 还是 Release 配置都是 `sandbox`；没有描述文件的包（App Store、TestFlight）按 `production`，Ad Hoc 包的描述文件里也是 `production`。token 只在它所属的环境有效，发错环境 APNs 回 400 `BadDeviceToken` |
| `bundle_id` | app 的 bundle id | 普通通知的 `apns-topic` 就是它，VoIP 推送是 `<bundle_id>.voip` |

调用时机：

- app 每次冷启动且已配对时调用一次，只带 `name` 和 `app_version`。失败忽略，下次启动再报。
- 推送相关字段在 app 拿到 token 时上报（每次启动系统都会回调一次 token，变了没变都报），连同 `push_env`、`bundle_id` 一起；因为服务端按字段合并，和上面那次互不覆盖。没上报过对应 token 的设备，服务端跳过这类推送。app 回到前台时，如果距上次成功上报超过 10 分钟，会把两个 token 原样再报一遍（没变也报）：服务端因 410 删掉 token（下一条）之后，不必等 app 重启就能恢复。服务端要能接受重复上报同一个值。
- 服务端发推送时 APNs 说 token 已作废（410，或 400 `BadDeviceToken`），就从设备记录里删掉这个 token（见 5.0），等 app 下次上报新的。

服务端日志里 token 只能打前后各 4 位（`4be2…19d3`）。

### 2.4 `DELETE /v1/device`

解除配对，token 立即失效，删除该设备的推送 token 和 SIP 账号。204。

### 2.5 `GET /v1/config`

```json
{
  "sim": {"number": "+8613700001111", "operator": "中国移动"},
  "sip": {
    "host": "sip.example.com", "port": 12840, "transport": "tls", "domain": "sip.example.com",
    "username": "ios-3c04d30a143a", "password": "<强随机>",
    "srtp": "sdes", "codecs": ["opus", "PCMA", "PCMU"], "register_expires": 120
  },
  "limits": {"sms_max_chars": 1000},
  "features": {"stream": true, "delivery_report": false}
}
```

| 字段 | 类型 | 可空 | 说明 |
|---|---|---|---|
| `sim.number` | string | 是 | 本机号码。很多 SIM 卡没写入（AT+CNUM 为空），读不到给 `null` 或不写，不要编造 |
| `sim.operator` | string | 是 | 运营商名；模块离线等读不到时 `null` |
| `sim` | object | 是 | 整块缺省时 app 当作两个字段都读不到 |
| `sip.*` | — | 否 | 都必填。缺了 app 无法解析配置 |
| `limits.sms_max_chars` | int | 是 | 缺省或 `null` 时 app 按 1000。**按 Unicode 码位（标量）计数**，不是 UTF-16 单元也不是字节：JS 用 `[...s].length`，Go 用 `utf8.RuneCountInString`，Java 用 `s.codePointCount(0, s.length())`，Python 的 `len(s)` 就是码位。app 和服务端必须用同一口径，否则 emoji 多的短信两边算出的长度对不上 |
| `features.stream` / `features.delivery_report` | bool | 是 | 缺省或 `null` 当作 `false` |

- SIP 账号每台设备一个，密码 ≥ 128 bit 随机，配对时生成。`host`/`port` 是公网入口（frp）的地址。
- `features.delivery_report`：模块是否能拿到送达回执，决定 app 是否显示"已送达"。
- app 只缓存去掉密码的配置；SIP 密码不落盘，也不在 Keychain 里（见第 9 节第 6 条）。

### 2.6 `GET /v1/status`

```json
{
  "modem": {"online": true, "operator": "CHINA MOBILE", "rat": "LTE", "signal_bars": 4,
            "ims_registered": true, "in_call": false},
  "sms_storage": {"used": 2, "total": 50},
  "server_ts": 1797741291749,
  "version": "0.1.0"
}
```

| 字段 | 类型 | 可空 | 说明 |
|---|---|---|---|
| `modem.online` | bool | 否 | 模块是否在线 |
| `modem.operator` | string | 是 | 运营商；读不到 `null` 或不写 |
| `modem.rat` | string | 是 | 接入制式，如 `LTE` |
| `modem.signal_bars` | int | 是 | 0–5 格 |
| `modem.ims_registered` | bool | 是 | 为 false 时打不了电话（VoLTE 未注册）。缺省或 `null` app 按 false |
| `modem.in_call` | bool | 是 | 缺省或 `null` app 按 false |
| `sms_storage` | object | 是 | 模块短信存储用量；`used`/`total` 任一读不到时整块当作未知 |
| `server_ts` | int | 否 | 供 app 估算时钟偏差，判断推送、对账来的来电是否已过期（见 6.1 要点 2） |
| `version` | string | 是 | 服务端版本，缺省按空串 |

事件流 `status` 事件里的 `modem` 与此相同。

---

## 3. 同步

### 3.1 模型

服务端维护一条**全局单调递增**的变更流，每条变更有一个整数序号 `seq`。所有会改变 app 可见数据的操作（收到短信、状态变化、已读、删除、通话记录变化……）都追加一条变更。app 拿游标增量拉取，会话列表等由本地库聚合。

服务端还有一个 **epoch**：变更流每次从头开始（首次启动、数据被清空或重置、换了存储）时换一个新的随机值（mock 在启动和 `/admin/reset` 时换）。游标由 epoch 和 seq 组成，见 3.2。

事件流（第 4 节）和推送都只是"该同步了"的提示，**权威数据永远来自 `/v1/sync`**。

### 3.2 `GET /v1/sync?since=<cursor>&limit=<n>`

- `since`：上次响应里的 `next`；首次（或 410 之后）为 `"0"`，表示从头。对 app 是**不透明字符串**：app 原样保存、原样带回，不解析、不比较大小，会做百分号编码。
- `limit`：1–500，默认 200。
- 返回 `seq > since` 的变更，按 `seq` 升序，最多 `limit` 条。

```json
{
  "events": [
    {"seq": 1, "type": "message.upsert", "data": {"id": "m_d515…", "peer": "+8613800138000", "direction": "in",
      "body": "到新加坡那边还习惯吗？", "ts": 1797222890879, "status": "received", "error": null,
      "read": true, "client_id": null}},
    {"seq": 24, "type": "thread.delete", "data": {"peer": "+8613912345678", "up_to_ts": 1797741307982}}
  ],
  "next": "5f3a9c1e:24",
  "has_more": true
}
```

- `next`：`"<epoch>:<seq>"`，seq 是这一页最后一条的 `seq`；空页时 seq 等于请求里的 seq（`since` 为 `"0"` 时为 0）。
- `has_more`：后面还有，app 会立刻接着拉。
- **410 `cursor_expired`**：以下任一情况——`since` 不是 `"0"` 也不是服务端认得的格式；epoch 与服务端当前的不符（服务端重置过）；seq 大于服务端当前最大序号；seq 早于服务端保留的最早变更（做了压缩/清理）。app 收到后清空本地库，从 `"0"` 全量同步。
- **为什么要 epoch**：只用 seq 的话，服务端重置后序号从 0 重新涨，等它涨过 app 手里的旧游标，旧游标就又"合法"了：服务端只返回 seq 更大的部分，重置后的前几条变更被静默漏掉，app 和服务端从此对不上，也没有任何报错。带上 epoch 后，重置之后的第一次同步必然 410，app 全量重来。
- 服务端**可以压缩**历史：同一条消息的多次 upsert 只保留最后一次、被删除的消息只留 delete。所以 `seq` 可以有空洞，app 不假设连续。
- 首次全量同步时服务端应只返回"当前状态"（压缩后），不必回放全部历史。

### 3.3 事件类型

| type | data | 语义 |
|---|---|---|
| `message.upsert` | 完整的消息对象（3.5） | 新消息或消息变化（状态、已读）。按 `id` 覆盖 |
| `message.delete` | `{"id"}` | 删除一条消息。本地没有也忽略 |
| `thread.read` | `{"peer", "up_to_ts"}` | 该会话里 `ts ≤ up_to_ts` 的收到的短信都已读 |
| `thread.delete` | `{"peer", "up_to_ts"}` | 删除该会话里 `ts ≤ up_to_ts` 的消息；之后的消息保留。缺 `up_to_ts` 的 app 当作解不出来的事件跳过（宁可少删） |
| `call.upsert` | 完整的通话记录（3.6） | 新通话或通话变化。按 `id` 覆盖 |

- app 遇到不认识的 `type` 会跳过但游标照常前进；某条 `data` 解不出来也只跳过这一条。所以**新增事件类型是兼容的**。
- `thread.read` 之后服务端不必再为每条消息单独发 `message.upsert`（mock 不发），但发了也没关系。

### 3.4 发短信与乐观更新：`POST /v1/messages`

```json
// 请求
{"to": "10086", "body": "CXYE", "client_id": "8f1c2a8e-…"}
// 201（新建）或 200（client_id 已存在，返回原来那条）
{"id": "m_ba21…", "peer": "10086", "direction": "out", "body": "CXYE", "ts": 1797741307982,
 "status": "queued", "error": null, "read": true, "client_id": "8f1c2a8e-…"}
```

- **`client_id` 是幂等键**（app 生成的 UUID）。同一个 `client_id` 再次提交时，不管 `to`/`body` 是什么，都不再发送，直接返回原来那条消息（200）。服务端至少保留 7 天的 `client_id` 映射。跨境链路上 app 会因为超时重试，这一条是防止重复发出短信的唯一保证。
- 发送是异步的：响应时状态是 `queued`，之后通过 `message.upsert` 依次变为 `sending` → `sent`（→ `delivered`，有回执时）或 `failed`（`error` 填可读原因）。
- 长短信由服务端/模块拆分，app 看到的始终是一条。
- 错误：400 `too_long`、400 `bad_request`（号码不合法）、503 `modem_offline`（模块离线时**不入队**，直接拒绝，让用户知道发不出去）、429 `rate_limited`。
- **合法的收件号码**：`to` 按 1.3 规范化之后，必须是 `+` 加 4–15 位数字（首位非 0，即 E.164：大陆手机、固话、国际号码），或 3–20 位纯数字（服务短号、短信通道号）。空串、字母发件人、含其他字符的一律 400 `bad_request`。app 只拦没有号码可发的（字母发件人、隐藏号码，见 `Peer.hasDialableNumber`），看起来是固话的只提示、照发；服务端只负责挡住明显不是号码的输入。校验在 `client_id` 幂等判断之后：已存在的 `client_id` 照旧返回原消息。
- **乐观更新如何对账**：app 先在本地插一条 `status=queued`、以 `client_id` 为键的消息，然后调用本接口。拿到响应或在同步流里看到带同一 `client_id` 的 `message.upsert` 时，用服务端的 `id` 和 `peer` 替换本地那条。服务端的所有 `message.upsert` 都必须原样带回 `client_id`。

消息状态取值：`queued`、`sending`、`sent`、`delivered`、`failed`、`received`（收到的）。app 把不认识的状态当作 `sent`。

### 3.5 消息对象

| 字段 | 类型 | 说明 |
|---|---|---|
| `id` | string | 服务端 ID |
| `peer` | string | 规范化后的对端（1.3） |
| `direction` | `in` / `out` | |
| `body` | string | 完整正文（长短信已拼接） |
| `ts` | int | 收到时间 / 提交发送时间 |
| `status` | string | 见上 |
| `error` | string? | 失败原因 |
| `read` | bool | 收到的短信是否已读；发出的恒为 true |
| `client_id` | string? | 发出的短信的幂等键；收到的为 null |

### 3.6 通话记录对象

| 字段 | 类型 | 说明 |
|---|---|---|
| `id` | string | 小写 UUID |
| `peer` | string | 对端；隐藏号码为 `""` |
| `direction` | `in` / `out` | |
| `start_ts` | int | 来电开始振铃 / 去电发起 |
| `answer_ts` | int? | 接通时间 |
| `end_ts` | int? | 结束时间 |
| `result` | string? | null = 进行中；`answered`、`missed`（来电无人接）、`rejected`（来电被拒）、`cancelled`（去电在接通前主叫挂断）、`busy`（去电对方忙）、`failed`（其他失败） |
| `seen` | bool | 未接来电是否已被用户看过（角标用）；其他通话恒为 true |

app 把不认识的 `result` 当作 `failed`。

### 3.7 其他写操作（都返回 204）

| 接口 | 请求 | 说明 |
|---|---|---|
| `DELETE /v1/messages/{id}` | — | 删一条。**幂等**：不存在也返回 204。产生 `message.delete` |
| `POST /v1/threads/read` | `{"peer", "up_to_ts"}` | 标已读。产生 `thread.read`。app 用会话里最后一条消息的 `ts`。`peer` 必须是字符串，**允许空串**（隐藏号码会话） |
| `DELETE /v1/threads?peer=<peer>&up_to_ts=<ts>` | — | 删会话里 `ts ≤ up_to_ts` 的消息，产生 `thread.delete`（data 带同样的 `up_to_ts`）。两个参数都必填（缺了或不是整数 → 400 `bad_request`）。`peer` 在查询串里，`+` 编码为 `%2B`；**允许空串**（隐藏号码会话，写作 `peer=&up_to_ts=…`），服务端要区分"参数为空"和"缺参数"。app 用本地见过的最后一条服务端消息的 `ts`。为什么带界限：app 离线时删了会话、接着又给同一个人发了新消息，删除请求可能比新消息晚到服务端，不带界限就会把新消息一起删掉 |
| `POST /v1/calls/seen` | `{"up_to_ts"}` | 把 `start_ts ≤ up_to_ts` 的未接来电标为已看，每条产生 `call.upsert` |

### 3.8 通话查询与控制

| 接口 | 响应 | 说明 |
|---|---|---|
| `GET /v1/calls/{id}` | 通话记录 | 404 `not_found` |
| `POST /v1/calls/{id}/ready` | `{"state":"ringing"}` 或 `{"state":"ended","result":"missed"}` | 见 6.1。404 时 app 按"已结束"处理 |
| `POST /v1/calls/{id}/reject` | 204 | SIP 通话建立前拒接。**幂等**：已结束的通话也返回 204 |
| `POST /v1/calls/{id}/hangup` | 204 | 让网关结束这通，**不管处在哪个阶段**（振铃、已接通、去电未接通）。**幂等**：不存在或已结束也返回 204。见下 |

`hangup` 是 **app 找不到自己的 SIP 会话时的兜底**，正常挂断仍走 SIP（BYE / CANCEL / 拒接走 `reject`）。用在这些地方：

- 去电的 INVITE（mock 里是 `/mock/sip/dial`）超时或报错，但请求可能已经到了服务端：app 本地按失败结束后补调一次，免得电话照常拨出、对方接起来是一路静音、模块一直占线。
- 接听超时或报错：服务端可能已经接通，app 按失败结束后补调一次。CallKit 等接听动作超时（系统已替 app 失败了这次接听）也一样：用户点的是接听，用 `hangup` 而不是 `reject`，服务端按未接记录。
- CallKit 因勿扰、专注模式等把来电静默过滤（用户根本没看到）：不能记成拒接，app 调 `hangup`，服务端记 `missed`、照常发未接来电通知。屏蔽名单等明确的拒绝仍走 `reject`。
- 对账（6.2 最后一行）：app 被杀、崩溃、重启或事件流断线后，本地库里还有 `result=null` 的去电、已接通的通话或早已过了振铃窗口的来电，而本地没有对应的通话。

服务端收到后让 Asterisk 挂掉这通对应的通道（模块那一路和设备那一路都挂），记录结果：**未接通的去电记 `cancelled`，已接通的记 `answered`，未接的来电记 `missed`**（照常发未接来电通知），追加 `call.upsert`、发 `call` 事件。设备那一路如果还在，Asterisk 会给它发 BYE/CANCEL（mock 里是 `mock.sip` 的 `ended`）。

- **403 `not_owner`**：这通已被另一台仍处于配对状态的设备持有（是它拨出的，或是它接听的）。app 只记日志，不重试：一台设备的对账不能挂掉另一台正在打的电话。没人接听的来电不属于任何设备，谁都可以挂；持有它的设备已解除配对时也可以挂。
- app 对这个接口的任何失败都只记日志，不提示用户。

---

## 4. 事件流：`GET /v1/stream`

Server-Sent Events（`Content-Type: text/event-stream`），一台设备通常只有一条连接。

```
: connected

event: sync
data: {"seq": 57}

event: status
data: {"modem": {"online": false, "operator": "CHINA MOBILE", "rat": "LTE", "signal_bars": 4, "ims_registered": true, "in_call": false}}

event: call
data: {"id": "c26e…", "peer": "+8613800138000", "direction": "in", "start_ts": 1797741308023, "answer_ts": null, "end_ts": null, "result": null, "seen": false}

: keepalive
```

| 事件 | data | 何时发 |
|---|---|---|
| `sync` | `{"seq": N}`，N 为当前最大序号 | 每追加一条变更（可以合并：100ms 内多条只发一次最后的 seq）。只是"该同步了"的提示，app 不拿它和游标比较 |
| `status` | `{"modem": {…}}`（同 `/v1/status` 的 `modem`） | 模块状态变化 |
| `call` | 完整通话记录 | **进行中的通话**状态变化：来电产生、接通、结束；去电发起、接通、结束。`seen` 的变化不发 |
| `mock.sip` | 见第 8 节 | 仅 mock |

约定：

- 建立连接后立即发一行注释（如 `: connected`）并 flush，让 app 尽快确认连上。
- **每 15 秒发一次 `: keepalive` 注释。** app 45 秒收不到任何字节就判定为死连接并重连。
- 必须逐条 flush，链路上（frp、反代）不能缓冲：nginx 一类要关 `proxy_buffering`，响应带 `Cache-Control: no-cache` 和 `X-Accel-Buffering: no`。
- 401 时 app 停止重连。其他失败 app 按指数退避重连（1s 起，翻倍，上限 30s，±20% 抖动）。连接收到过至少一条注释或事件、或者持续了 10 秒以上，才算真正连上过，断开后退避重置；只返回 200 就立刻断开的连接不重置退避（防止反代异常时每秒重连一次）。
- 事件流不补发断线期间的事件：app 每次连上都会先调一次 `/v1/sync`。
- app 在前台时靠 `call` 事件发现来电（不依赖 VoIP 推送先到），见 6.1。

---

## 5. 推送

服务端用 APNs token 认证（`.p8`）直接发推送，按设备上报的 `push_env` 选 sandbox / production 环境。所有负载都带 `"v": 1`。mock 已经能真发（见 8.4）。

### 5.0 发送规则（服务端必须遵守）

**连接**

- HTTP/2（APNs 不接受 HTTP/1.1），`POST https://<主机>/3/device/<token>`，请求体是 JSON 负载。
- 主机按环境选：`sandbox` → `api.sandbox.push.apple.com`，`production` → `api.push.apple.com`。环境取设备上报的 `push_env`；没报时按 `sandbox`（开发阶段装的都是 Debug 包）。
- 保持长连接复用，不要每条推送重新握手（APNs 会把频繁建连当成滥用）。

**认证（provider token）**

- 用开发者账号里建的 APNs 认证密钥（`AuthKey_<KEYID>.p8`，P-256 私钥）签 JWT，放在 `authorization: bearer <JWT>` 头里。
- JWT 头部 `{"alg": "ES256", "kid": "<Key ID>"}`，载荷 `{"iss": "<Team ID>", "iat": <签发时刻，Unix 秒>}`；签名是 ES256 的原始 `r‖s`（64 字节），不是 openssl 默认输出的 DER。三段都用不带填充的 base64url。
- **复用**：同一个 JWT 至少用 20 分钟、最多 60 分钟。换得太勤 APNs 回 429 `TooManyProviderTokenUpdates`，超过 1 小时回 403 `ExpiredProviderToken`。mock 每 50 分钟换一次；收到 `ExpiredProviderToken` 且已用满 20 分钟时提前换。
- `.p8`、Key ID、Team ID 放在服务端配置里，不进代码仓库；JWT 和密钥都不打日志。

**请求头**

| 推送 | 发往 | `apns-push-type` | `apns-topic` | `apns-priority` | `apns-expiration` | `apns-collapse-id` |
|---|---|---|---|---|---|---|
| VoIP 来电（5.1） | `voip_token` | `voip` | `<bundle_id>.voip` | `10` | **`0`**（不排队） | `call_id` |
| 新短信（5.2）、未接来电（5.3） | `apns_token` | `alert` | `<bundle_id>` | `10` | 现在 + 1 天（手机离线时留着） | 不带 |

- VoIP 推送 `apns-expiration: 0`：APNs 只尝试立刻投递一次，投不到就丢，不排队。来电过了就没意义，晚到的推送反而会让 iOS 闪一下来电界面（5.1）。
- 设备没上报对应的 token 就跳过这台设备，不算错误。

**响应处理**

| APNs 返回 | 处理 |
|---|---|
| 200 | 成功。响应头 `apns-id`（以及 sandbox 的 `apns-unique-id`）可记日志，在开发者后台的推送日志里能查到这条 |
| 410（`Unregistered`）、400 `BadDeviceToken` | token 已作废或不属于这个环境：**从设备记录里删掉这个 token**，不再往它发，等 app 下次上报 |
| 400 `DeviceTokenNotForTopic`、`TopicDisallowed` | topic 不对：`bundle_id` 和 token 不是同一个 app，或者密钥所属的团队没有这个 App ID。配置问题，记日志 |
| 403 `ExpiredProviderToken` / `InvalidProviderToken` | JWT 过期 / 密钥、Key ID、Team ID 对不上。前者重签，后者是配置问题 |
| 429、5xx、网络错误 | 普通通知可以退避后重试；**VoIP 推送不重试**（同一通来电对同一台设备最多发一次，见 5.1） |

日志里记 HTTP 状态和 `reason`，token 只打前后各 4 位，不打负载里的号码和正文。

### 5.1 VoIP 来电推送（PushKit）

```
apns-push-type: voip
apns-topic: <bundle_id>.voip
apns-priority: 10
apns-expiration: 0
apns-collapse-id: <call_id>
```

```json
{"v": 1, "type": "call", "call_id": "c26eaee3-2404-4c2c-be39-a44bc0f511a8", "from": "+8613800138000", "ts": 1797741308023}
```

**约束（违反会导致 iOS 杀掉 app，甚至不再给它投递 VoIP 推送）：**

- 系统给每个 VoIP 推送附带 `PKVoIPPushMetadata.mustReport`（iOS 26.4 起，回调 `pushRegistry(_:didReceiveIncomingVoIPPushWith:metadata:withCompletionHandler:)`；本工程最低 iOS 27.1，一定可用）。为 YES 时 app **必须立刻**向 CallKit（或 LiveCommunicationKit）报告一通来电，否则被系统终止；为 NO 时不必报告（系统列出的情形：app 在前台、已有通话、推送因网络原因很晚才到）。出处见第 10 节。所以服务端仍然**只能在真的有来电时发**，不能用来同步数据、通知挂断、"取消来电"：服务端无法预知某次推送到达时 `mustReport` 是什么。
- **去重**：每通来电对每台设备最多发一次 VoIP 推送。服务端重试、重启后恢复都不能补发同一个 `call_id`。`apns-collapse-id` 设为 `call_id` 作为第二道保险。
- **不排队**（`apns-expiration: 0`）：手机此刻收不到就丢掉，不等它回到网络再补投，补投到的时候来电多半已经结束。晚到的推送如果 `mustReport` 为 NO，app 直接忽略；为 YES 时 app 只能补报一通再立刻结束（来电界面会闪一下），体验很差。app 判断"晚到"时用按 `server_ts` 校正过的时钟（见 6.1 要点 2）。代价是推送那一刻手机正好断网就收不到这通的 VoIP 推送，靠来电结束时的未接来电通知（5.3）兜底。
- 挂断不用推送：对方在 app 接听前挂了，app 通过 `ready` 的返回、SIP CANCEL 或事件流得知。
- 短时间内大量来电报告会让 CallKit 屏蔽这个 app 的来电，调试时注意别刷。
- `from` 是明文号码，会经过 Apple。这是 CallKit 立刻显示来电方所必需的，接受这个取舍。

### 5.2 新短信通知

```
apns-push-type: alert
apns-topic: <bundle_id>
apns-priority: 10
```

```json
{
  "aps": {
    "alert": {"title-loc-key": "PUSH_SMS_TITLE", "loc-key": "PUSH_SMS_BODY"},
    "mutable-content": 1,
    "sound": "default",
    "badge": 3,
    "thread-id": "5f0c9e1b7a2d4c3e"
  },
  "v": 1, "type": "sms", "id": "m_27ad30b935f857ee",
  "enc": "<base64(nonce ‖ ciphertext ‖ tag)>"
}
```

- `aps.alert` 里**只放占位文案**，真实的发件人和正文在 `enc` 里，由通知服务扩展解密后替换（同时把验证码提到显眼的位置、把号码换成联系人名）。扩展解密失败时用户看到的就是占位文案。
- 占位文案不写死某种语言：只给 `title-loc-key` / `loc-key`（不带 `title` / `body`），由手机按系统语言（以及系统设置里给 app 单独选的语言）在 app 主 bundle 的 `Localizable` 里查；app 不支持的语言显示英文。键名固定如下，不带参数（不用 `loc-args`）：

  | 键 | 用在 | 简体中文 | English |
  |---|---|---|---|
  | `PUSH_SMS_TITLE` | 5.2 `title-loc-key` | 新短信 | New Text Message |
  | `PUSH_SMS_BODY` | 5.2 `loc-key` | 新短信 | You received a new text message. |
  | `PUSH_MISSED_CALL_TITLE` | 5.3 `title-loc-key` | 未接来电 | Missed Call |
  | `PUSH_MISSED_CALL_BODY` | 5.3 `loc-key` | 未接来电 | You missed a call. |

  文案在 `ios/Simlink/Resources/Localizable.xcstrings`。改键名要和 app 同步发版：旧版 app 里查不到的键会原样显示出来。
- 不带 `category`：通知上的操作按钮（回复、复制验证码、回拨）由通知服务扩展解密后按内容设置 `categoryIdentifier`（对端有没有可回的号码、正文里有没有验证码，解密前都不知道）。解不开的占位通知因此没有按钮。
- `thread-id`：通知分组键，不能放明文号码。用 `HMAC-SHA256(push_key, peer)` 的前 16 个十六进制字符；扩展解密后按同一算法设置分组（未接来电也是），同一个对端的通知分在一组。
- `badge`：未读短信数 + 未看过的未接来电数。推送只在来消息时设角标；用户在 app 里读掉之后由 **app** 按本地同样口径的计数改角标（全读完时顺带清掉通知中心里的旧通知），服务端不用为"已读"发推送。
- 明文（加密前的 JSON）：

```json
{"title": "95588", "body": "【工商银行】验证码 482913，您正在登录手机银行，5分钟内有效。", "peer": "95588", "id": "m_27ad30b935f857ee", "ts": 1797741312987}
```

  `title` 是服务端建议的标题（通常就是 `peer`），扩展会替换成联系人名。整个推送负载不能超过 4 KB：正文过长时截断 `body` 并加 `"truncated": true`，用户点开后 app 会同步到全文。

### 5.3 未接来电通知

来电以 `missed` 结束时发，给 VoIP 推送没送达的情况兜底。

```json
{
  "aps": {
    "alert": {"title-loc-key": "PUSH_MISSED_CALL_TITLE", "loc-key": "PUSH_MISSED_CALL_BODY"},
    "mutable-content": 1, "sound": "default", "badge": 4
  },
  "v": 1, "type": "call_missed", "call_id": "dc8ea890-9f25-46c2-bb8c-ee4b9e75f833",
  "enc": "<base64(nonce ‖ ciphertext ‖ tag)>"
}
```

明文：`{"title": "未接来电", "body": "+862158881234", "peer": "+862158881234", "id": "<call_id>", "ts": <start_ts>}`。明文里的 `title` 只是协议里的数据，扩展不用它（标题由 app 按界面语言给出）。

### 5.4 正文加密方案

- 算法：**AES-256-GCM**。
- 密钥：配对时下发的 `push_key` 做 base64 解码得到的 32 字节。
- nonce：每条推送随机 12 字节，绝不复用。
- AAD：无。
- 输出：`enc = base64( nonce(12) ‖ ciphertext ‖ tag(16) )`，标准 base64、带填充。
- 明文：UTF-8 编码的 JSON 对象，字段见 5.2 / 5.3。

参考（Python `cryptography`）：

```python
nonce = os.urandom(12)
enc = base64.b64encode(nonce + AESGCM(key).encrypt(nonce, json.dumps(plain, ensure_ascii=False).encode(), None)).decode()
```

固定测试向量（mock 的 `test_mock_gateway.py` 和 app 的 `PushNotificationContentTests` 都断言它，实现服务端时可以拿来核对）：

```
push_key = AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=        （字节 0x00…0x1f）
nonce    = cafebabefacedbaddecaf888                            （十六进制，测试专用；正式发送必须随机）
明文     = {"title": "95588", "body": "【工商银行】验证码 482913，5分钟内有效。", "peer": "95588", "id": "m_27ad30b935f857ee", "ts": 1797741312987}
enc      = yv66vvrO263eyviI8YHUT94WKjl8K3/kTiixBy8M4HO9dg4NbOUkU10J9Roa9STTRz3a1M76pIuyEsnP1bwG0EQqCfAXqkMFj9dY/u23u/rJrc9AtVyj+DSXFq6QU4b9eAnhLdrIEQI2o7zI+EL+xbWfhNsoB2ougogrrIWYKGz++ainGSF8XARy1vAIDjc1h0JKn+MQLnqpcL6ChvgUJbQsjBQ9ZvdpQDWbpxUMRGTXjekL
```

明文是 `json.dumps(…, ensure_ascii=False)` 的 UTF-8 字节（默认分隔符 `", "`、`": "`）。app 只解析 JSON，不在乎分隔符和字段顺序，但核对向量时字节要一致。

**app 侧（通知服务扩展 `SimlinkNotificationService`）：**

- 新短信：标题是联系人姓名（按号码单条查通讯录，沿用 app 的通讯录授权），查不到用格式化后的号码，字母发件人原样，隐藏号码显示"未知号码"；正文原样（`truncated` 时末尾加"…"）；识别出验证码 / 取件码时副标题是"验证码 482913"这样的写法。
- 未接来电：标题"未接来电"，正文是联系人姓名或格式化后的号码。
- 上面这些固定文案（"未知号码""验证码""取件码""未接来电"）跟着扩展进程的系统语言走，英文是 Unknown Number、Code、Pickup Code、Missed Call；号码的分组写法（`138 0013 8000`）是国内号码的书写习惯，不随语言变；正文、号码、联系人姓名是数据，不翻译。
- 通知类别（按钮）：短信对端有号码可回时带"回复"，识别出验证码 / 取件码时带"复制验证码"（码和种类写进本机通知的 userInfo，不出设备）；未接来电有号码时带"回拨"。都没有就不设类别。"回复"在后台经网关发出，不打开 app。
- `thread-id` 改成 app 按同一算法（`HMAC-SHA256(push_key, peer)` 前 16 位）算出的值，同一个对端的短信和未接来电分在一组；把明文里的 `peer` 写回通知的 userInfo，用户点开时直接打开那个会话（未接来电按 `call_id` 打开通话详情）。
- 明文里的 `id` 必须和外层的 `id`（短信）/ `call_id`（未接来电）一致，否则当作解不开：没有 AAD 时密文不绑定是哪条推送，这样防止把别的推送的 `enc` 挪过来。
- `v` 不是 1、`type` 不认识、缺 `enc`、解密失败、明文字段缺失时保留服务端的占位文案。
- 密钥放在 app 和扩展共享的 Keychain 访问组里（只放 `push_key`，bearer token 不在里面），可访问性"首次解锁后、仅本机"，锁屏时也能解密。app 每次启动恢复会话、配对成功时写入，解除配对时删除；扩展上线前就已配对的设备升级后第一次启动 app 即补上，不用重新配对（在那之前收到的通知仍是占位文案）。

**mock**：已实现（纯 Python 的 AES-256-GCM，只给 mock 用），新短信、未接来电通知按 5.2 / 5.3 带 `enc`，每台设备用自己的 `push_key` 加密；超过 4 KB 时截断 `body` 并加 `"truncated": true`。`/admin/pushes` 里记录的是不带 `enc`、`thread-id` 的模板，不含明文。

### 5.5 静默推送（可选）

`{"aps": {"content-available": 1}, "v": 1, "type": "sync", "seq": 57}`，`apns-push-type: background`、`apns-priority: 5`。iOS 会节流，不保证送达，只当锦上添花；不要依赖它。

---

## 6. 通话编排

### 6.1 来电时序

```
 运营商        EC20/Asterisk         网关小服务                APNs            iPhone app
   │ 来电 ──────▶ │                      │                       │                  │
   │              │ ── 新来电(号码) ───▶ │ 建通话记录 id=U        │                  │
   │              │   (AGI/ARI/HTTP)     │ call.upsert + SSE call │                  │
   │              │                      │ ── VoIP 推送(U) ─────▶ │ ───────────────▶ │ ① 立刻向 CallKit 报告来电(UUID=U)
   │              │                      │                       │                  │ ② 启动 SIP 栈、REGISTER
   │              │ ◀──────────────────────────── SIP REGISTER ──────────────────── │
   │              │                      │ ◀─── POST /v1/calls/U/ready ─────────── │ ③ 注册成功后
   │              │                      │ ── {"state":"ringing"} ───────────────▶ │
   │              │ ◀─ 呼叫该设备(带U) ─ │                       │                  │
   │              │ ── INVITE  X-Simlink-Call-ID: U ──────────────────────────────▶ │ ④ 按 U 对上 CallKit 那通
   │              │                      │                       │                  │ ⑤ 用户接听 → 200 OK
   │ ◀─ 接通 ──── │ ◀──────────────────────────────── 200 OK ─────────────────────── │
   │              │ ── 已接通 ─────────▶ │ answer_ts、SSE call   │                  │
   │   … 通话 …   │                      │                       │                  │
   │ 挂断 ──────▶ │ ── BYE ──────────────────────────────────────────────────────▶ │
   │              │ ── 已结束 ─────────▶ │ end_ts/result、SSE call│                 │
```

要点：

1. **模块振铃**：拨号计划把来电交给小服务（建议 ARI 或 AGI），**不立即呼叫任何设备**。小服务生成 `id`（小写 UUID），建通话记录（`result=null`），追加 `call.upsert`、发事件流 `call`，并给每台有 `voip_token` 的设备发**一次** VoIP 推送。
2. **app 被唤醒**：在 PushKit 回调里立刻报告 CallKit（UUID 就用 `call_id`），同时启动 SIP 栈注册。app 在前台时也可能先从事件流的 `call` 事件得知来电，走同样的流程，之后到达的同 `call_id` 推送由 app 去重（`CallManager` 按 `call_id` 去重，已实现）。
   - **CallKit 适配器（已实现，真机）**：`SimlinkCalls` 把小写 `call_id` 原样交给 `SystemCallUI`，适配器（app 的 `CallKitCallUI`）用 `UUID(uuidString:)` 作为 CallKit 的 UUID。模拟器上没有 CallKit，仍用 app 内来电界面。
   - **PushKit 适配器（已实现）**：用带 `metadata` 的新回调。`mustReport` 为 YES 时，不论负载能否解析、是否已配对、凭据是否读得出（重启后未解锁）、是否重复、是否已有通话，都在回调里**同步**向 CallKit 报告一通（"预报告"），再交给 `CallManager.reportIncoming(…, mustReport:)`，由它经 `SystemCallUI` 认领；返回 `duplicate` / `rejectedBusy` 时认领不了的预报告立刻结束；事件流先到、正在核对本地通话时推送才到的，核对完转成忙线时由 `CallManager` 经 `SystemCallUI.releaseIncoming` 收掉预报告。处理不了的（未配对、负载坏）报告后立刻结束；凭据读不出时按未接报告，"最近通话"里能看到来电号码。为 NO 时按 `CallManager` 的判断决定报不报。决策是 `SimlinkCalls` 里不依赖系统框架的 `VoIPPushTriage`，有单元测试。
   - **是否晚到（已实现）**：事件流的 `call` 事件不补发旧事件，到了就是当前的，app **不判断过期**。推送和对账（6.2 最后一行）来的来电才判断：`start_ts` 距"服务端现在"超过 60 秒算过期。"服务端现在" = 本机时间 + 时钟偏差，偏差由 app 在启动、回前台、事件流重连时调 `GET /v1/status`，按 `server_ts −（发请求时刻与收到响应时刻的中点）` 估算。还没估算出偏差时，对账用放宽的 5 分钟窗口（宁可多响一下再由 `ready` 发现已结束，也不能把真来电清掉）。网关仍应开 NTP。
3. **`POST /v1/calls/{id}/ready`**：app 注册成功后调用。这是服务端呼叫设备的**唯一触发条件**，不要靠轮询注册状态（看不出注册是刚上来的还是 app 挂起前留下的）。
   - 通话还在振铃：返回 `{"state":"ringing"}`，并让 Asterisk 向该设备发 INVITE。同一设备对同一通电话**重复 ready 只返回 ringing，不重复呼叫**；例外是上一次对它的 INVITE 已经失败（设备那一路断了、480/408、设备已不在注册），这时重新呼叫一次：app 被杀后重启、对账时让还在振铃的来电重新振铃（6.2 最后一行）就是这种情况，它会先重新注册再调 ready，不重新呼叫的话用户点接听也接不起来。
   - 通话已结束：返回 `{"state":"ended","result":"missed"}`（或其他结果），app 结束 CallKit 那通。
   - `call_id` 不存在（服务端重启丢了）：404，app 按已结束（未接）处理，不重试。409 `call_ended` 同样处理。
   - 返回 ringing 后 app 最多等 INVITE 15 秒，期间每 3 秒查一次 `GET /v1/calls/{id}` 兜底（事件流可能断了）：查到已结束就按结果结束，查到 404 按未接结束，超时按失败结束。
   - 接听（SIP 200，mock 里是 `/mock/sip/calls/{id}/answer`）得到 409 `call_ended` 或 404：对方在用户点接听的同时挂了，app 按未接结束，不显示"接听失败"。其他错误（含超时）按失败结束，并补调 `POST /v1/calls/{id}/hangup`（3.8），免得服务端其实已接通、对方听到一路静音。
4. **INVITE** 必须带头 `X-Simlink-Call-ID: <id>`，app 靠它把 SIP 通话和 CallKit 来电对上。没带这个头的 INVITE，app 会拒绝（603）——**SIP 适配器需实现**（`CallManager` 只接收带 `call_id` 的 INVITE 事件；已结束或已拒接的 `call_id` 再来 INVITE 回 603、通话中来别的 INVITE 回 486，这两条已实现）。
5. **接听**：app 回 200，Asterisk 把模块那一路接起来并桥接。小服务记 `answer_ts`，发 `call` 事件。
6. **结束**：任何一方挂断，小服务记 `end_ts` 和 `result`，追加 `call.upsert`、发 `call` 事件。以 `missed` 结束时额外发未接来电通知（5.3）。

### 6.2 竞态与服务端的处理

| 情形 | 服务端应该 |
|---|---|
| **ready 时对方已挂断** | 返回 `{"state":"ended","result":"missed"}`，不发 INVITE |
| **INVITE 已发出、app 未接听时对方挂断** | Asterisk 对 app 发 CANCEL；记 `result=missed`，发 `call` 事件和未接来电通知 |
| **ready 一直不来**（推送没送达、app 被杀、注册失败） | 不呼叫任何设备，让模块继续振铃；ready 等待上限 = 运营商振铃时长（约 30–60 秒，到时运营商自己挂断）。结束时记 `missed`、发未接来电通知。**不要**在超时后"试着呼一下"已有的注册，那很可能是死连接 |
| **reject 先于 INVITE**（用户在 CallKit 点了拒接，SIP 还没建立） | `POST /reject` 到达时：通话还在振铃就挂断模块那一路（对方听到忙音/挂断），记 `rejected`，不再 INVITE；如果 INVITE 已经在路上，同时让 Asterisk CANCEL。已结束的通话幂等返回 204 |
| **接听先于 INVITE**（用户点了接听，SIP 还没建立） | 服务端无需特殊处理。app 记下接听、界面显示"正在接通"，INVITE 一到立刻自动回 200（`CallManager` 已实现；CallKit 的接听动作在真正接通后才 fulfill，没接通就结束则 fail；系统判定接听动作超时时，app 向 CallKit 补报失败、按失败结束并调 `hangup`，不按拒接处理，已实现）。app 最多等 15 秒，所以 ready 后 INVITE 要尽快发（目标 < 1 秒） |
| **同一通电话重复推送/重复 ready** | 推送每通每设备最多一次（见 5.1）；ready 幂等，只 INVITE 一次。上一次 INVITE 已失败（设备掉线、app 被杀后重启）时，设备重新注册后的 ready 再 INVITE 一次（6.1 要点 3） |
| **推送晚到**（来电早已结束） | 服务端无需处理。app 按校正后的时钟判断已过期时不振铃、不调 ready；`mustReport` 为 YES 时补报 CallKit 再立刻结束，为 NO 时忽略。没判出过期的，调 ready 得到 `ended` 后立即结束 |
| **app 在前台，INVITE 比推送先到** | 不会发生：INVITE 只在 ready 之后发，而 ready 只由 app 发起 |
| **通话中又来一通** | 模块不支持呼叫等待，由运营商处理（对方听忙音/转语音信箱）。服务端可选记一条 `missed` 记录，但**不发 VoIP 推送**。app 侧：本地通话超过 5 秒没有任何动静时，先 `GET /v1/calls/{id}` 核对本地那通，服务端已结束就结束本地的、正常接这通新来电；确实还在通话（或查不到）才调 `reject` |
| **ready 之后 SIP 呼叫失败**（app 掉线、480/408） | 服务端不自己重试呼叫；让模块继续振铃直到对方挂断或超时，记 `missed`。期间设备重新注册并再次 ready 的，再呼叫一次（6.1 要点 3） |
| **app 被杀、崩溃、重启，或事件流断线期间通话结束/来电**（残留通话） | 服务端无需特殊处理，提供 `GET /v1/calls/{id}` 和 `POST /v1/calls/{id}/hangup`（3.8）即可。app 在启动后首次同步、回前台同步、事件流每次重连同步之后**对账**（`CallManager.reconcile`）：本地有通话就查它，服务端已结束或 404 就按服务端结果结束本地；本地没有通话时，看本地库里 `result=null` 的记录：没接通、还在振铃窗口内（见 6.1 要点 2）的来电重新振铃（ready 幂等），其余（去电、已接通、过期的来电、本机处理过的）调 `hangup` 清掉，不弹界面。`hangup` 对另一台设备持有的通话返回 403，所以多台设备时不会互相挂断 |

### 6.3 去电

1. app 生成小写 UUID 作为通话 ID，向 Asterisk 发 `INVITE sip:<号码>@<domain>`，带头 `X-Simlink-Call-ID: <id>`。号码是用户输入，服务端负责规范化（规则同 1.3）。
2. 拨号计划读取该头，交给小服务建通话记录（`id` 用这个值的小写形式，`direction=out`，`result=null`），追加 `call.upsert`、发事件流 `call`，然后让模块拨出。没有这个头的 INVITE 也要能打通，服务端自己生成 id。
3. 拒绝的情况，用 SIP 响应码告诉 app，**并且不建通话记录**（不追加 `call.upsert`、不发 `call` 事件）：

| 情况 | SIP 响应 |
|---|---|
| 紧急号码（判定规则见下），**仅当服务端配置为拒绝时** | `403 Forbidden`，`Reason`/文本里写 `emergency_blocked`（mock 默认不拒绝，`--block-emergency` 时 HTTP 假通道返回 403 `emergency_blocked`） |
| 模块离线或 VoLTE 未注册 | `503 Service Unavailable` |
| 模块正在通话 | `486 Busy Here` |
| 认证失败 | `401/403`，并计入 fail2ban |

**紧急号码**：是否拒绝由服务端配置决定（默认不拒绝），app 不依赖它。app 侧拨号前用同一套判定给出说明，**只提示、不硬拦**：

- 国内紧急号码（下表"中国大陆"一行及其带区号的写法）：说明这通电话会从家里的模块拨出、接到家所在城市的紧急服务，跨境线路可能不稳；按钮"经网关拨打""用系统电话拨打""取消"。
- 国外 / 国际紧急号码：说明这张卡在国内，经网关多半打不通或接到国内的服务，在当地求助请用系统电话；按钮同上。
- "用系统电话拨打"只带裸号码（`+86 120`、`021-110` → `tel:120`、`tel:110`），否则在海外拨不到当地急救中心，系统也不会按紧急呼叫处理。
- 用户选"经网关拨打"后照常 INVITE。服务端配置为拒绝时 app 收到 403，按呼叫失败显示原因。

判定规则（app 的 `SimlinkCore.EmergencyNumbers`、mock 的 `is_emergency` 与此一致，改动时三处同步）。先把全角数字和 `＋` 折成半角，去掉空白、`-`、`()`、`.`，再去掉开头的 `+86` / `0086`，然后满足任一条即为紧急号码：

- (a) 整串在下表里；
- (b) 以单个长途冠字 `0` 开头，去掉它之后恰好是"区号 + `110`/`119`/`120`/`122`"（`021110`、`010-110`、`0755 120`）；
- (c) 去掉的是 `+86`/`0086`，剩下的恰好是"区号 + `110`/`119`/`120`/`122`"（`+86 21 119`、`+86 10 110`）。

区号按大陆编号规则：两位的是 `10`、`2x`，三位的以 `3`–`9` 开头。国内手机这样拨会接到对应城市的紧急中心，所以也算。号码中间含这几位的普通号码不受影响：`0755 1101234`、`13800110120` 都不是紧急号码；不带国家码也不带 `0` 的 `21110` 也不算。

紧急号码表：

| 分类 | 号码 |
|---|---|
| 国内（中国大陆） | `110`、`119`、`120`、`122`、`12110`、`12395`、`12119` |
| 国外 / 国际 | `999`、`995`（新加坡等）、`112`（GSM 通用）、`911` |

4. 对端振铃 → 给 app 发 `180 Ringing`；对端接听 → `200 OK`，记 `answer_ts`。
5. 结果映射：对方接听后任一方挂断 → `answered`；app 在接通前 CANCEL → `cancelled`；对方忙 → `busy`（给 app `486`）；无人接、不可达、其他失败 → `failed`（给 app `480`/`408`/`503`）。

DTMF 全程走 RFC 4733，由 Asterisk 转给模块。

---

## 7. 对 Asterisk 的要求

以 PJSIP 为准，给出要求和原因，不规定具体写法。

**传输与安全**

- **只开 SIP over TLS**（TLS 1.2+，证书匹配 `sip.domain`，iOS 会校验），不开 UDP/TCP 明文传输。公网入口只有一个 TCP 端口给它。
- 每台设备一个 endpoint，用户名/密码来自 `/v1/config`（强随机）。`max_contacts=1`、`remove_existing=yes`。
- 设备 endpoint 的 context 只能拨出到模块，不能拨到其他地方；关闭匿名呼入（`allow_anonymous`/guest）；开 fail2ban（看 security 日志）。SIP 暴露在公网上一定会被扫描和尝试盗打，花的是用户实名卡的话费。

**媒体**

- **SDES-SRTP 强制**：`media_encryption=sdes`，不接受明文 RTP（`media_encryption_optimistic=no`）。
- 编解码：`opus` 优先，`alaw`/`ulaw`（G.711）兜底。模块侧只有 8 kHz 窄带，Opus 建议 `maxplaybackrate=8000`、`sprop-maxcapturerate=8000`、`ptime=20`，省带宽也避免无意义的宽带编码；Opus 需要额外编进 Asterisk。
- DTMF：`dtmf_mode=rfc4733`。
- **对称 RTP**（必须）：`rtp_symmetric=yes`、`force_rport=yes`、`rewrite_contact=yes`、`direct_media=no`、`ice_support=no`。经过 frp 后 Asterisk 看到的来源都是隧道本地地址，看不到 iPhone 的真实地址，只能按收到的包回送。
- `external_media_address` / `external_signaling_address` 设为新加坡公网入口的地址，`local_net` 写隧道和内网段，让 SDP 里给出的是公网入口。
- RTP 端口范围（`rtp.conf` 的 `rtpstart`/`rtpend`）必须落在公网入口转发的那 8 个 UDP 端口里。
- `rtp_timeout=30`：媒体断流 30 秒挂断，避免死通话一直占着模块。
- 朝模块一侧开抖动缓冲（`JITTERBUFFER(adaptive)`）：frp 的 UDP 承载在 TCP 上，丢包表现为一阵卡顿后突发。

**注册**

- 注册有效期按 `/v1/config` 的 `register_expires`（建议 120 秒）。
- **app 进后台且没有通话时会主动注销**（REGISTER Expires: 0），来电时由 VoIP 推送唤醒后重新注册。服务端看到的注册状态因此比较可信，但呼叫与否仍只看 `ready`。
- 不需要 RFC 8599（Asterisk 也不支持）；推送由小服务发。

**信令头**

- 呼叫设备时加 `X-Simlink-Call-ID: <id>`（如 `PJSIP_HEADER(add,X-Simlink-Call-ID)`）。
- 读取设备 INVITE 里的 `X-Simlink-Call-ID`，交给小服务作为去电通话记录的 id。

**由小服务主动挂断**

- 小服务要能按 `call_id` 找到对应的通道并挂断（ARI `DELETE /channels/{id}` 或 AMI `Hangup`），模块那一路和设备那一路都要挂：`reject`、`hangup`（3.8）、ready 等待超时都靠它。还要记下每通由哪个设备 endpoint 持有（去电的发起方、来电的接听方），`hangup` 据此返回 403 `not_owner`。
- `rtp_timeout` 只是最后一道保险：设备那一路死掉后它要 30 秒才收尾，期间模块一直占线、去电和来电都会遇到 busy。app 对账时会用 `hangup` 主动清掉。

---

## 8. 仅 mock 的接口

这些接口**真实服务端没有**，只存在于 `mock-gateway/` 里，方便在没有真实硬件和 SIP 的情况下开发。

### 8.1 假 SIP 通道 `/mock/sip/*`（需要 Bearer 鉴权）

代表 SIP 一侧：app 在没有 SIP 栈时，用它们代替 INVITE / 200 / BYE / CANCEL / RFC 4733，网关一侧的 SIP 信令则通过事件流的 `mock.sip` 事件下发。app 里对应 `MockSIPSignaling` 协议，由 `SimulatedCallTransport` 使用。

| 接口 | 相当于 | 说明 |
|---|---|---|
| `POST /mock/sip/dial` `{"to","call_id"}` | app 发 INVITE | 建去电记录（id 为小写 `call_id`）。503 `modem_offline`（离线或 VoLTE 未注册）、409 `busy`、403 `emergency_blocked`（仅 `--block-emergency` 时）。同一 `call_id` 重复提交返回原记录（200） |
| `POST /mock/sip/calls/{id}/answer` | 对来电回 200 | 已结束 → 409 `call_ended` |
| `POST /mock/sip/calls/{id}/hangup` | BYE / CANCEL / 486 | 去电未接通 → `cancelled`；来电未接通 → `rejected`；已接通 → `answered`；已结束幂等 204 |
| `POST /mock/sip/calls/{id}/dtmf` `{"digits"}` | RFC 4733 | 只打日志 |

`mock.sip` 事件：`{"type": "invite|ringing|answered|ended", "call_id": "…", "result": null|"busy"|…}`

- `invite`：来电 `ready` 返回 ringing 后约 0.5 秒，只发给调 ready 的那台设备的事件流连接，每通每设备一次；那条连接断了（app 被杀后重启）之后再 ready 会重发，相当于 6.1 要点 3 的例外。设备 ready 时没有事件流连接的，等它连上再发。
- `ringing` / `answered`：去电 1.5 秒后振铃，4 秒后接通。被叫以 `0000` 结尾 → 2 秒后 `ended`/`busy`；以 `0001` 结尾 → 不接，45 秒后 `ended`/`failed`。
- `ended`：只在**对方/网络一侧**结束时发（`/admin/calls/{id}/end`、来电振铃超时、去电忙/失败）。app 自己挂断不会收到。

### 8.2 管理接口 `/admin/*`（无需鉴权）

制造事件用：`GET /admin/pair`、`POST /admin/sms`、`POST /admin/call`、`POST /admin/calls/{id}/answer`、`POST /admin/calls/{id}/end`、`POST /admin/modem`、`GET /admin/pushes`、`GET /admin/pushes/<id>/payload`、`POST /admin/push-test`、`POST /admin/reset`。用法见 `mock-gateway/README.md`。

推送相关的两个（见 8.4）：

- `GET /admin/pushes`：最近 200 条推送记录 `{"apns": "off|dry-run|live", "pushes": [...]}`。每条有 `kind`（`voip` / `alert`）、`payload`（发给 Apple 的负载；`alert` 的 `thread-id` 每台设备不同，不在这里）和 `deliveries`：每台已配对设备一项，含 `device_id`、`token`（前后各 4 位）、`env`、`topic`、`status`（`skipped` 没上报 token、`off` 没配 APNs 只记录、`pending` 正在发、`sent`、`rejected`、`error` 网络或 curl 出错、`dry-run`）、`http`、`reason`（APNs 返回的，如 `BadDeviceToken`）、`token_removed`（因 410 / `BadDeviceToken` 删掉了 token）。dry-run 时还有 `request`（URL、请求头、负载；`authorization` 已隐藏）和 `jwt`（头部、载荷、签名字节数，不含签名）。加 `?settle=1` 时等正在发的都有了结果（最多 15 秒）再返回。
- `POST /admin/push-test` `{"kinds": ["voip", "alert"]}`（缺省两种都发）：给每台已配对设备各发一条测试推送，等结果出来一起返回，格式同上。VoIP 那条用一个不存在的 `call_id`、空号码：手机会响一下"未知号码"的来电，app 调 `ready` 得到 404 后立刻结束，这是正常的；别连着发（5.1 最后两条）。alert 那条标题"Simlink 推送测试"，`type` 为 `test`。

`POST /admin/modem` 除了改 `online`、`ims_registered`、`signal_bars`、`operator`、`rat`，还接受 `{"unreadable": true}`：把 2.5 / 2.6 里标为可空的模块字段（`sim.number`、`sim.operator`、`operator`、`rat`、`signal_bars`、`sms_storage.used/total`）都变成 `null`，用来测 app 的容错；`false` 恢复默认值。

### 8.3 `--latency-ms`

mock 启动参数，给每个 `/v1`、`/mock` 请求加固定延迟，模拟跨境链路。

### 8.4 mock 发 APNs

`--apns-key <.p8 路径> --apns-key-id <Key ID> --apns-team-id <Team ID> --apns-topic <bundle id>` 四个都给了才真发，按 5.0 的规则；缺任何一个就只记录（启动日志里写"未配置 APNs，推送只打印"）。可选 `--apns-env sandbox|production` 固定环境（缺省按设备上报的 `push_env`），`--apns-dry-run` 只打印将要发出的请求、不连 Apple（JWT 照样签，用临时生成的测试密钥就行）。

- Python 标准库没有 HTTP/2 客户端，每条推送起一个系统 `curl --http2` 子进程发（JWT 和请求头经 stdin 交给 curl，不出现在进程参数里）；JWT 用系统 `openssl` 签。所以 mock **不复用连接**，这一点和 5.0 的要求不同，真实服务端别照抄。
- 发送在后台线程里，不阻塞 mock 的请求线程；结果记进 `/admin/pushes`，日志里打 HTTP 状态和 `reason`。
- 设备上报的 `bundle_id` 优先于 `--apns-topic`（2.3）；token 不是小写十六进制的跳过。
- dry-run 里以 `dead` 结尾的 token 模拟 APNs 回 410 `Unregistered`，用来测删 token 的逻辑。
- 新短信、未接来电通知带 `enc`（5.4），加密是纯 Python 实现的 AES-256-GCM，只给 mock 用。
- `GET /admin/pushes/<推送 id>/payload[?device_id=<设备>]`（仅 mock）：某条推送实际发给某台设备的完整负载（带它的 `thread-id` 和 `enc`，只有密文），缺省取最近配对的设备。用来交给 `xcrun simctl push` 或核对加密。

---

## 9. 没有验证过的假设

以下几点写进了上面的设计，但还没在真实环境里验证过，服务端和 app 联调时要优先确认：

1. **APNs 从国内直发的可达性和延迟**：推送从国内家里的服务器直连 `api.push.apple.com`。是否稳定、延迟多少没测过。不行的话要改成从新加坡云主机发（小服务把推送请求经隧道交给云主机）。
2. **NAT64 下的 IPv4 SDP**：新加坡蜂窝网络可能是纯 IPv6（NAT64）。Asterisk 的 SDP 给的是 IPv4 地址，iOS 的 SIP 栈能否通过 NAT64 合成地址正常收发 RTP 没验证。不行的话公网入口要有 IPv6，或者 SDP 里给域名/IPv6。
3. **linphone 与自管 PushKit 是否冲突**：linphone-sdk 内置面向 Flexisip 的推送机制，这里 PushKit 由 app 自己管。两者同时开时会不会抢 PushKit 注册、CallKit 集成模式下音频会话由谁配置，需要实测。
4. **iOS 26.4+ 的 `mustReport` PushKit 回调**：已核实，见第 10 节。
5. **frp 承载的 SRTP 音质**：UDP over TCP 的突发卡顿对 Opus/G.711 的实际影响、需要多大的抖动缓冲，要等 Asterisk 搭起来实测。
6. **从推送到 INVITE 的总时延**：推送送达 + SIP 注册（TLS 握手过跨境链路）+ ready + INVITE，估计 2–5 秒。期间用户可能已经点了接听（app 会挂起等 INVITE），但如果超过运营商振铃时长就会漏接。另外，app 目前**不在本地保存 SIP 密码**（缓存的配置里密码被置空，Keychain 里也没有），所以被推送冷启动后，REGISTER 之前还要先跨境 `GET /v1/config` 取一次 SIP 账号，多一个 HTTPS 往返；这时 HTTPS 入口拉不到配置，这通来电就接不了。接入 SIP 栈时再决定是否把 SIP 账号存进 Keychain 省掉这一步。
7. **模块能否拿到送达回执**：决定 `features.delivery_report` 和 `delivered` 状态是否有意义。
8. **运营商对 VoLTE 去电主叫号码显示、紧急号码的处理**：经模块拨紧急号码时运营商/模块层面怎么接（会不会拒、接到哪个中心）没测。

---

## 10. 已核实 / 已推翻的事实

对着本机 Xcode 27.3 自带的 SDK 和模拟器核实。下面的 SDK 路径都相对于 `Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS27.3.sdk/System/Library/Frameworks/`。只写亲眼看到的；看不到出处的写"仍未验证"。

**PushKit / CallKit**

1. **`mustReport` 存在，语义已核实。** `PKVoIPPushMetadata`（iOS 26.4 起）只有一个属性 `mustReport`；新回调 `pushRegistry:didReceiveIncomingVoIPPushWithPayload:metadata:withCompletionHandler:`（iOS 26.4 起，Swift 名 `pushRegistry(_:didReceiveIncomingVoIPPushWith:metadata:withCompletionHandler:)`，已用 `swiftc -typecheck` 对 iOS 27.1 模拟器 SDK 编译确认）。头文件原意：为 YES 时必须向 CallKit/LiveCommunicationKit 报告，不报告会被终止，反复不报告可能不再收到 VoIP 推送；为 NO 时不必报告，列出的情形是 app 在前台、已有通话、推送因网络原因很晚才到；并建议 VoIP app 优先用这个新回调。出处：`PushKit.framework/Headers/PKVoIPPushMetadata.h`、`PushKit.framework/Headers/PKPushRegistry.h`（新回调上方的注释）。据此**修正**了原来"每个 VoIP 推送都必须报告"的说法：5.1、6.1、6.2 改成按 `mustReport` 决定，`CallManager.reportIncoming` 增加了 `mustReport` 参数，过期且为 NO 时不报告。
2. **"不报告会被终止"不是 iOS 26 SDK 才有的规则。** 旧回调的注释写的是 iOS 13.0 起就如此（同上 `PKPushRegistry.h`）。结论不变：VoIP 推送只能在真的有来电时发。
3. **"短时间内频繁报告来电会被 CallKit 屏蔽"：仍未验证。** 头文件里只有"反复**不**报告可能不再送达 VoIP 推送"，没有关于频繁报告的说明。
4. **LiveCommunicationKit 存在。** `ConversationManager` 标注 iOS 17.4 起可用，PushKit 新回调的注释也把它和 CallKit 并列为报告来电的方式。出处：`LiveCommunicationKit.framework/Modules/LiveCommunicationKit.swiftmodule/arm64e-apple-ios.swiftinterface`。国区限制、上架政策这类非 API 的说法仍未验证。
5. **"iOS 18.2 起可以设为默认通话 app"：仍未验证。** `CallKit.framework`、`LiveCommunicationKit.framework` 的头文件和 swiftinterface 里搜不到相关 API；它多半是权限（entitlement）而不是 API，要查开发者文档或在真机上试。

**SIP 栈**

6. **linphone-sdk 支持 SPM、开 CallKit 模式后音频会话由 app 配置、内置推送与自管 PushKit 是否冲突：都仍未验证。** 本机没有 linphone-sdk，这一轮也没有接 SIP 栈。

**iPhone Duo（折叠屏）**

7. **SDK 里有专门的折叠屏布局 API。** SwiftUI 的 `ArrangementView` 和 `ReservedRegion`（含 `.occlusion`、`.division` 两种）、视图上的 `reservedRegions(kind:options:layoutDirectionBehavior:)`，都是 iOS 27.1 起（出处：`SwiftUICore.framework/Modules/SwiftUICore.swiftmodule/arm64e-apple-ios.swiftinterface`）。UIKit 对应的是 `UIArrangementViewController`、`UISplitArrangement`、`UIOverlayArrangement`、`UIView` 的 reserved region（`UIKit.framework/Headers/UIArrangementViewController.h`、`UIViewReservedRegion.h`）。
8. **不要用铰链状态做布局。** `UIHinge` / `UIHingeInteraction`（iOS 27.1 起）的头文件明确写着：铰链更新只用于把铰链当输入（动画、游戏、显示角度），布局要适配折痕请用 `UIArrangementViewController` 或 `UIView` 的 reserved region。出处：`UIKit.framework/Headers/UIHinge.h`。调研里"用标准 SwiftUI 容器加 size class 自适应"的建议成立，但不完整：跨折痕的内容还应避开 `division` 区域。
9. **模拟器里切不到展开态。** 模拟器设备类型 "iPhone Duo"（`/Library/Developer/CoreSimulator/Profiles/DeviceTypes/iPhone Duo.simdevicetype`，`iPhone19,4`，最低 iOS 27.1）有两块屏：外屏 466×678 pt、内屏 669×951 pt（用 `xcrun simctl io <设备> screenshot --display=1/3` 截图后按 3 倍换算）。`xcrun simctl help` 里没有折叠/铰链相关的子命令，设备的 `profile.plist` 里也没有，所以展开↔折叠的切换只能在真机上验证。
10. **屏幕英寸数、只支持 eSIM：仍未验证。** 模拟器不提供这些信息。
