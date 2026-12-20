# mock 网关

SIM 网关小服务的替身，给 iOS app 在真实服务端就绪之前对着开发用。

- 单文件，只用 Python 标准库（3.9 及以上），不用装任何依赖。
- 状态全在内存里，带一批种子数据，重启即重置。
- 不会真的发 APNs 推送（本该发的推送打印出来，并记在 `GET /admin/pushes` 里）。
- SIP 一侧用 `/mock/sip/*` 的假信令通道代替，app 不嵌 SIP 栈也能走完通话流程。

**正式的接口文档是 `../docs/api.md`。** 除 `/admin/*` 和 `/mock/*` 之外，这个 mock 的行为就是真实服务端要实现的样子；两者不一致时以 `docs/api.md` 为准，并请修 mock。

## 运行

```sh
python3 mock_gateway.py                      # 监听 0.0.0.0:8787
python3 mock_gateway.py --host 127.0.0.1     # 只给本机模拟器用；有的 Mac 开着防火墙时，监听 0.0.0.0 刚启动的十几秒内连本机会超时
python3 mock_gateway.py --public-url http://192.168.1.20:8787   # 真机访问时填 Mac 的局域网地址
python3 mock_gateway.py --latency-ms 300     # 每个 /v1、/mock 请求加 300ms 延迟，模拟跨境链路
python3 mock_gateway.py --block-emergency    # 拒绝经网关拨紧急号码（默认不拒绝）
```

启动时会打印配对链接 `simlink://pair?u=<base64url(根地址)>&c=<配对码>`，也可以从 `GET /admin/pair` 取。配对码默认是 `mock-pair-code`，在 mock 里可以反复用（真实服务端是一次性的）。

其他参数：`--port`、`--host`、`--pair-code`、`--sip-host`、`--sip-port`（后两个只影响 `/v1/config` 的返回值，可以指向你自己起的测试 Asterisk）。

## 面向 app 的接口（真实服务端也要有）

除配对外都要带 `Authorization: Bearer <token>`。时间一律是 Unix 毫秒。错误统一为 `{"error":{"code":"…","message":"…"}}`。字段和语义见 `docs/api.md`。

| 方法和路径 | 作用 |
|---|---|
| `POST /v1/pair` | 用配对码换 `device_id`、`token`、`push_key` |
| `PUT /v1/device` | 上报设备名、版本、推送 token 等；按字段合并，没带的字段保持不变（mock 只记录并打印） |
| `DELETE /v1/device` | 解除配对，token 立即失效 |
| `GET /v1/config` | SIM 号码、SIP 账号、功能开关 |
| `GET /v1/status` | 模块状态 |
| `GET /v1/sync?since=&limit=` | 增量拉取变更事件；首次传 `since=0`，之后原样带回上次的 `next`（形如 `<epoch>:<seq>`） |
| `POST /v1/messages` | 发短信，`client_id` 作幂等键 |
| `DELETE /v1/messages/{id}` | 删一条（幂等，不存在也返回 204） |
| `POST /v1/threads/read` | 把某个会话标为已读（`peer` 可以是空串：隐藏号码会话） |
| `DELETE /v1/threads?peer=&up_to_ts=` | 删会话里 `ts ≤ up_to_ts` 的消息（`+` 要编码成 `%2B`，隐藏号码会话写 `peer=`）；之后的新消息保留 |
| `POST /v1/calls/seen` | 把未接来电标为已看 |
| `GET /v1/calls/{id}` | 查一通电话的当前状态 |
| `POST /v1/calls/{id}/ready` | 来电唤醒后告诉服务端"我准备好了"，返回 `ringing` 或 `ended` |
| `POST /v1/calls/{id}/reject` | 在 SIP 通话建立之前拒接（幂等） |
| `POST /v1/calls/{id}/hangup` | 兜底挂断（任何阶段，幂等 204）：去电未接通 → `cancelled`；已接通 → `answered`；来电未接 → `missed`。通话由另一台仍配对的设备持有时 403 `not_owner` |
| `GET /v1/stream` | Server-Sent Events：`sync`、`status`、`call`（以及仅 mock 的 `mock.sip`） |

## 假 SIP 通道（仅 mock）

> **真实服务端没有这些接口。** 它们代表 SIP 一侧：真实环境里 app 通过 SIP（INVITE / 200 / BYE / CANCEL / RFC 4733）和 Asterisk 交互，这里换成了 HTTP + 事件流，好让 app 在没有 SIP 栈时也能把通话界面和状态机跑通。都需要 Bearer 认证。

| 方法和路径 | 相当于 | 说明 |
|---|---|---|
| `POST /mock/sip/dial` `{"to","call_id"}` | app 发 INVITE 去电 | 建一条 `direction=out` 的通话记录，id 用客户端给的 `call_id`（转小写）。模块离线或 VoLTE 未注册 → 503 `modem_offline`；模块占线 → 409 `busy`；开了 `--block-emergency` 时紧急号码 → 403 `emergency_blocked`（默认照常拨出）。同一个 `call_id` 重复提交返回同一条（200）。 |
| `POST /mock/sip/calls/{id}/answer` | app 对来电回 200 | 记录接通时间 |
| `POST /mock/sip/calls/{id}/hangup` | app 发 BYE / CANCEL / 486 | 去电未接通 → `cancelled`；来电未接通 → `rejected`；已接通 → `answered`。已结束的通话幂等返回 204 |
| `POST /mock/sip/calls/{id}/dtmf` `{"digits"}` | RFC 4733 | 只打日志 |

网关一侧的 SIP 信令通过事件流的 `mock.sip` 事件下发：`{"type":"invite|ringing|answered|ended","call_id":"…","result":…}`。

- **来电**：`POST /v1/calls/{id}/ready` 返回 `ringing` 后约 0.5 秒，给这台设备的事件流连接发 `invite`（每通每设备一次；送它的那条连接断了以后再 ready 会重发，模拟 app 被杀后重启再接起振铃中的来电）。
- **去电**：1.5 秒后 `ringing`，4 秒后 `answered`（同时把记录标为接通）。
  被叫以 `0000` 结尾 → 2 秒后 `ended`/`busy`；以 `0001` 结尾 → 一直振铃不接，45 秒后 `ended`/`failed`。
- **对方挂断**（`/admin/calls/{id}/end`、来电振铃超时、去电忙/失败）：除了 `call` 事件，再发一条 `ended`。app 自己挂断不会收到 `ended`。

## 制造事件（管理接口，不需要认证，真实服务端没有）

```sh
B=http://127.0.0.1:8787

# 收到一条短信
curl -X POST $B/admin/sms -d '{"from":"95588","body":"【工商银行】验证码 482913，5分钟内有效。"}'

# 来一通电话，响 30 秒没人接就变成未接
curl -X POST $B/admin/call -d '{"from":"+8613800138000","ring_seconds":30}'

# 接通、对方挂断（把上一步返回的 id 填进去）
curl -X POST $B/admin/calls/<id>/answer
curl -X POST $B/admin/calls/<id>/end

# 模块掉线、恢复（事件流会收到 status 事件）
curl -X POST $B/admin/modem -d '{"online":false}'
curl -X POST $B/admin/modem -d '{"online":true,"signal_bars":2}'

# 模拟模块读不到的字段：/v1/config 的 sim.number、sim.operator，/v1/status 的 operator、rat、
# signal_bars、sms_storage.used/total 都变成 null；false 恢复默认值
curl -X POST $B/admin/modem -d '{"unreadable":true}'
curl -X POST $B/admin/modem -d '{"unreadable":false}'

# 看本该发出的推送；恢复种子数据
curl $B/admin/pushes
curl -X POST $B/admin/reset
```

## 用 curl 走一遍来电

```sh
B=http://127.0.0.1:8787
T=$(curl -s -X POST $B/v1/pair -d '{"code":"mock-pair-code","device_name":"curl"}' | python3 -c 'import json,sys;print(json.load(sys.stdin)["token"])')
curl -sN -H "Authorization: Bearer $T" $B/v1/stream &          # 另开一个终端看事件更直观

ID=$(curl -s -X POST $B/admin/call -d '{"from":"+8613800138000"}' | python3 -c 'import json,sys;print(json.load(sys.stdin)["id"])')
curl -s -H "Authorization: Bearer $T" -X POST $B/v1/calls/$ID/ready      # {"state":"ringing"}，0.5 秒后事件流里出现 mock.sip invite
curl -s -H "Authorization: Bearer $T" -X POST $B/mock/sip/calls/$ID/answer
curl -s -H "Authorization: Bearer $T" -X POST $B/mock/sip/calls/$ID/hangup
```

## 模拟出来的行为

- 号码按 `docs/api.md` 1.3 规范化：`138 0013 8000` → `+8613800138000`，`0065 9123 4567` → `+6591234567`，
  `+86 (0)10 6234 5678` → `+861062345678`，全角数字折成半角，短号、字母发件人原样，`anonymous` → 空串。
- 发短信：1 秒后变 `sending`，3 秒后变 `sent`。收件号码不合法（空、字母发件人、乱码，规则见 `docs/api.md` 3.4）返回 400 `bad_request`；
  超过 1000 字（按 Unicode 码位计数）返回 400 `too_long`。
- 紧急号码按 `docs/api.md` 6.3 判定（`021-110`、`+86 21 119` 这类带区号的写法也算），默认照常拨出；
  `--block-emergency` 时去电返回 403 `emergency_blocked`，不建通话记录。app 不依赖这个拒绝，自己会先提示用户。
- 发送失败：收件号码以 `0000` 结尾，或正文里含 `#fail`。
- 发给 `10086`：5 秒后会收到一条回复。
- 模块掉线时发短信返回 503。
- 来电或去电期间模块处于"通话中"，这期间再来一通会返回 409。
- 同步游标 `next` 形如 `<epoch>:<seq>`。epoch 在 mock 启动和 `POST /admin/reset` 时随机换新。
  `since` 不是 `0`、格式认不出、epoch 对不上（mock 重启或重置过）、或 seq 比当前序号还大时返回 410，app 应清空本地数据从 `0` 重新同步。
  没有 epoch 的话，重置后序号重新涨过 app 的旧游标时，旧游标会被当成有效的，重置后的前几条事件就被静默漏掉了。
- 事件流每 15 秒发一次 `: keepalive` 注释。

## 没做的

- **真实推送**：本该发的推送只打印到终端，并记在 `GET /admin/pushes` 里。普通通知的负载可以存成文件后用 `xcrun simctl push` 喂给模拟器；VoIP 推送只能在真机上测，需要另外写个小脚本用 `.p8` 直接调 APNs。
- **推送正文加密**：`docs/api.md` 规定了用 `push_key` 做 AES-256-GCM 加密，mock 还没实现，短信推送里的正文目前是明文。
- **频率限制**：真实服务端应对配对、发短信返回 429 `rate_limited`，mock 不限。
- **真实 SIP**：`ready` 之后真实服务端会让 Asterisk 发 INVITE；mock 只用 `mock.sip` 事件模拟。音频要另起一个 Asterisk 来测。
