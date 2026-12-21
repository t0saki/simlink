# mock 网关

SIM 网关小服务的替身，给 iOS app 在真实服务端就绪之前对着开发用。

- 单文件，只用 Python 标准库（3.9 及以上），不用装任何依赖。
- 状态全在内存里，带一批种子数据，重启即重置。
- 推送：给了 APNs 密钥就经 APNs 真发（借系统自带的 `curl` 和 `openssl`，见下面"真机 + 推送"），没给就只记录，`GET /admin/pushes` 可查。
  新短信、未接来电的发件人和正文按 `docs/api.md` 5.4 用每台设备的 `push_key` 加密在 `enc` 里（AES-256-GCM，纯 Python 实现，**仅供 mock，不要用于生产**）。
- SIP 一侧用 `/mock/sip/*` 的假信令通道代替，app 不嵌 SIP 栈也能走完通话流程。

**正式的接口文档是 `../docs/api.md`。** 除 `/admin/*` 和 `/mock/*` 之外，这个 mock 的行为就是真实服务端要实现的样子；两者不一致时以 `docs/api.md` 为准，并请修 mock。

## 运行

```sh
python3 mock_gateway.py                      # 监听 0.0.0.0:8787
python3 mock_gateway.py --host 127.0.0.1     # 只给本机模拟器用；有的 Mac 开着防火墙时，监听 0.0.0.0 刚启动的十几秒内连本机会超时
python3 mock_gateway.py --public-url http://192.168.1.20:8787   # 真机访问时填 Mac 的局域网地址
python3 mock_gateway.py --latency-ms 300     # 每个 /v1、/mock 请求加 300ms 延迟，模拟高延迟的链路
python3 mock_gateway.py --block-emergency    # 拒绝经网关拨紧急号码（默认不拒绝）
python3 mock_gateway.py --apns-key … --apns-key-id … --apns-team-id … --apns-topic …   # 真发推送，见"真机 + 推送"
```

启动时会打印配对链接 `simlink://pair?u=<base64url(根地址)>&c=<配对码>`，也可以从 `GET /admin/pair` 取。配对码默认是 `mock-pair-code`，在 mock 里可以反复用（真实服务端是一次性的）。

其他参数：`--port`、`--host`、`--pair-code`、`--sip-host`、`--sip-port`（后两个只影响 `/v1/config` 的返回值，可以指向你自己起的测试 Asterisk）。

## 面向 app 的接口（真实服务端也要有）

除配对外都要带 `Authorization: Bearer <token>`。时间一律是 Unix 毫秒。错误统一为 `{"error":{"code":"…","message":"…"}}`。字段和语义见 `docs/api.md`。

| 方法和路径 | 作用 |
|---|---|
| `POST /v1/pair` | 用配对码换 `device_id`、`token`、`push_key` |
| `PUT /v1/device` | 上报设备名、版本、推送 token 等；按字段合并，没带的字段保持不变（mock 记下来，发推送时用；日志里 token 只打前后各 4 位） |
| `DELETE /v1/device` | 解除配对，token 立即失效 |
| `GET /v1/config` | SIM 号码、SIP 账号、功能开关 |
| `GET /v1/status` | 模块状态 |
| `GET /v1/sync?since=&limit=` | 增量拉取变更事件；首次传 `since=0`，之后原样带回上次的 `next`（不透明字符串；mock 发的是 `<epoch>:<seq>`，Go 网关全量同步的中间页可能带第三段） |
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

# 推送记录（每台设备的发送结果、APNs 返回的 reason）；?settle=1 等正在发的有结果再返回。
# 记录里的 payload 是模板：只有占位文案，不带 enc、thread-id，不含明文号码和正文
curl $B/admin/pushes
# 某条推送实际发给某台设备的完整负载（带这台设备的 thread-id 和 enc），<id> 是上面记录里的 id；
# device_id 缺省取最近配对的那台。可以直接交给 simctl push（见下面"模拟器上看推送"）
curl "$B/admin/pushes/<id>/payload?device_id=d_…"
# 给每台已配对设备各发一条 VoIP 和一条普通测试推送，返回结果（只发一种：-d '{"kinds":["alert"]}'）
curl -X POST $B/admin/push-test

# 恢复种子数据
curl -X POST $B/admin/reset
```

## 真机 + 推送

app 在后台或锁屏时要靠推送才能响铃、收到通知。mock 可以经 APNs 真发推送，需要：

1. **APNs 认证密钥**：开发者账号 → Certificates, Identifiers & Profiles → Keys，新建一把勾选 Apple Push Notifications service 的密钥，下载 `AuthKey_<KEYID>.p8`（只能下载一次）。
   **放在仓库外**（比如 `~/.appstoreconnect/private_keys/`），别提交。它和 App Store Connect API 密钥不是一回事。
2. 记下 Key ID（文件名里那段）、Team ID（开发者账号的 Membership 页，或 `ios/Config/Local.xcconfig` 里的 `DEVELOPMENT_TEAM`）、app 的 bundle id。
3. App ID 要开 Push Notifications 能力（Xcode 用自动签名时会顺带处理）。

起 mock（真机要用 Mac 的局域网地址，别加 `--host 127.0.0.1`）：

```sh
python3 mock-gateway/mock_gateway.py --port 8800 \
  --public-url "http://$(ipconfig getifaddr en0):8800" \
  --apns-key ~/.appstoreconnect/private_keys/AuthKey_<KEYID>.p8 \
  --apns-key-id <KEYID> --apns-team-id <TEAMID> --apns-topic <bundle id>
```

启动日志里应有一行 "APNs 已配置"；密钥不对会直接报错退出。四个参数缺任何一个都只记录不发，日志里写"未配置 APNs，推送只打印"。
环境缺省按 app 上报的 `push_env`。app 按包里实际签名用的描述文件填：Xcode 直接装到手机的包（不论 Debug 还是 Release 配置）都是开发描述文件，报 `sandbox`；TestFlight / App Store / Ad Hoc 包报 `production`。要固定就加 `--apns-env`。

验证：

```sh
B=http://127.0.0.1:8800
# 1. app 配对后，日志里应出现两行上报（token 只露前后各 4 位；拿普通推送 token 不需要通知权限）：
#    [device] d_… 上报 {"bundle_id": "…", "push_env": "sandbox", "voip_token": "abcd…wxyz"}
#    [device] d_… 上报 {"apns_token": "abcd…wxyz", "bundle_id": "…", "push_env": "sandbox"}
# 2. 发测试推送，看每台设备的结果：status 为 sent、http 为 200 就是 APNs 收下了
curl -s -X POST $B/admin/push-test | python3 -m json.tool
# 3. 把 app 切到后台或锁屏，来一通电话：手机应响起系统来电界面
curl -X POST $B/admin/call -d '{"from":"+8613800138000","ring_seconds":30}'
# 4. 收一条短信：锁屏上应出现发件人和正文（通知服务扩展解密 enc；解不开时是占位文案，中文系统上是"新短信"）
curl -X POST $B/admin/sms -d '{"from":"95588","body":"测试"}'
```

常见的失败（`/admin/pushes` 里的 `reason`）：

| reason | 原因 |
|---|---|
| `BadDeviceToken` | 环境不对（Debug 包的 token 只在 sandbox 有效），或 token 已失效。mock 会把这个 token 从设备记录里删掉，等 app 下次启动重新上报 |
| `Unregistered`（410） | app 已卸载或关了推送。同样删掉 token |
| `DeviceTokenNotForTopic` / `TopicDisallowed` | bundle id 不对，或这把密钥所属的团队没有这个 App ID |
| `InvalidProviderToken` | Key ID、Team ID 和 `.p8` 对不上 |
| `status: skipped` | 设备没有对应的 token：还没配对、还没装上带推送的版本、上报失败，或 token 刚因 410 / `BadDeviceToken` 被删（app 下次冷启动会重新上报） |
| `sent`、http 200，锁屏上却没有新短信通知 | 通知权限被拒或没问过：到 app 设置页"推送"一组查看、点"去系统设置"打开。来电推送不受通知权限影响 |

VoIP 测试推送会让手机响一下"未知号码"的来电并立刻结束（`call_id` 是假的，app 调 `ready` 得到 404），这是正常的。
别短时间内反复发：iOS 可能因此不再给这个 app 投递来电推送。

不想连 Apple、只看要发出的请求：加 `--apns-dry-run`（四个参数照样要给，可以用临时生成的测试密钥）。
日志里打印请求头和负载（`authorization` 显示为"已隐藏"），`/admin/pushes` 里还有 JWT 的头部、载荷和签名长度。
dry-run 里以 `dead` 结尾的 token 模拟 APNs 回 410，用来测删 token。

```sh
openssl ecparam -name prime256v1 -genkey -noout | openssl pkcs8 -topk8 -nocrypt -out /tmp/AuthKey_TEST000000.p8
python3 mock-gateway/mock_gateway.py --port 8800 --apns-dry-run --apns-key /tmp/AuthKey_TEST000000.p8 \
  --apns-key-id TEST000000 --apns-team-id TEAM000000 --apns-topic com.example.simlink
```

## 模拟器上看推送

```sh
B=http://127.0.0.1:8787
curl -s -X POST $B/admin/sms -d '{"from":"95588","body":"【工商银行】验证码 482913，5分钟内有效。"}' > /dev/null
ID=$(curl -s $B/admin/pushes | python3 -c 'import json,sys;print(json.load(sys.stdin)["pushes"][-1]["id"])')
curl -s "$B/admin/pushes/$ID/payload" > /tmp/push.json
xcrun simctl push booted <bundle id> /tmp/push.json
```

注意：在 Xcode 27.3 的模拟器上，`simctl push` 是当作本地通知直接加进通知中心的，**不经过通知服务扩展**，
所以看到的是占位文案（负载里只有 `title-loc-key` / `loc-key`，系统按模拟器的语言在 app 里查，中文是"新短信"，英文是 "New Text Message"）。扩展的解密只能在真机上经 APNs 看到；它的逻辑由 app 的单元测试覆盖（`NotificationServiceTests`）。

## 测试

```sh
# mock 发 APNs 那部分（JWT 签名、请求头、结果处理、删 token、dry-run）、推送正文加密（NIST 的 AES / GCM 向量、
# 和 app 共用的固定向量、按设备加密、4 KB 截断、导出负载的调试接口），不连 Apple；在仓库根目录执行
python3 -m unittest mock-gateway/test_mock_gateway.py
# app 侧对着 mock 的集成测试见根目录 README；mock 用上面的 dry-run 方式起时，推送用例会验请求细节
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
- 同步游标 `next` 对 app 是不透明字符串。mock 发的是 `<epoch>:<seq>`（mock 保留全部删除事件、从不清理，全量同步也只用这种两段形式；Go 网关全量同步的中间页可能带第三段，见 `docs/api.md` 3.2）。epoch 在 mock 启动和 `POST /admin/reset` 时随机换新。
  `since` 不是 `0`、格式认不出、epoch 对不上（mock 重启或重置过）、或 seq 比当前序号还大时返回 410，app 应清空本地数据从 `0` 重新同步。
  没有 epoch 的话，重置后序号重新涨过 app 的旧游标时，旧游标会被当成有效的，重置后的前几条事件就被静默漏掉了。
- 事件流每 15 秒发一次 `: keepalive` 注释。

## 没做的

- **APNs 连接复用**：每条推送起一个 `curl` 子进程，用完就断。mock 的推送量很小没关系，真实服务端要保持长连接（`docs/api.md` 5.0）。
- **静默推送**（`docs/api.md` 5.5）：mock 不发。
- **频率限制**：真实服务端应对配对、发短信返回 429 `rate_limited`，mock 不限。
- **真实 SIP**：`ready` 之后真实服务端会让 Asterisk 发 INVITE；mock 只用 `mock.sip` 事件模拟。音频要另起一个 Asterisk 来测。
