# Simlink

让 iPhone 远程使用一张插在 4G 模块（Quectel EC20）上的 SIM 卡：收发这张卡的短信、接打这张卡的电话。
模块接在一台常开的机器上，由网关独占；手机不需要和它在同一个网络里，能连到中转就行。

```
手机（Simlink app）
   │  HTTPS：短信、同步、事件流、配对
   │  WebSocket：通话（控制消息 + G.711 语音，一通电话一条）
   │  密封模式下全部是手机与网关之间的 Noise 端到端密文（docs/transport.md）
   ▼
中转（simlink-edge，有公网地址的主机）：只转发密文，没有任何密钥
   ▲
   │  网关主动拨出的长连接，网关这一侧不需要入站端口
   │
网关（simlink-gateway，Go）：短信库、通话记录、APNs 推送、通话编排
   │  AT 口：短信、拨号 / 接听 / 挂断、状态
   │  PCM 口：通话语音（8 kHz）
   ▼
4G 模块（插着 SIM 卡）
```

没有 SIP、也没有 Asterisk：网关直接用 AT 命令驱动模块，用模块的 USB PCM 口收发通话语音，
再经通话通道（docs/transport.md 第 6 节）和手机交换 μ-law 帧。开发时网关也可以在局域网上直接提供明文接口，不经中转。

app 只给一个人、一张卡用。界面照着系统自带的"信息"和"电话"做，支持折叠屏 iPhone 的分栏布局。

![折叠屏展开时的短信界面：左边会话列表，右边对话](docs/images/messages-split.png)

<p>
  <img src="docs/images/incoming-call.png" width="32%" alt="锁屏时的系统来电界面">
  <img src="docs/images/in-call.png" width="32%" alt="app 里通话中的界面">
  <img src="docs/images/settings.png" width="32%" alt="设置页里的模块状态">
</p>

截图里的短信、号码和运营商名都是 mock 网关的种子数据。

## 仓库结构

```
docs/
  api.md                  app 与网关之间的业务接口（HTTPS、同步、事件流、推送负载、通话编排）
  transport.md            线路协议：中转、多路复用、Noise 密封、通话通道、配对链接
  modem-notes.md          EC20 模块的实测行为（驱动照它写）
  release.md              发版：容器镜像的标签、未签名的 IPA 怎么来、怎么重签
  images/                 README 里的截图
gateway/                  Go 服务端，模块 simlink/gateway（构建、配置、部署见 gateway/README.md）
  cmd/simlink-gateway     网关：独占模块，提供 docs/api.md 的接口，跑通话，发推送；带模拟模块用于开发
  cmd/simlink-edge        中转
  cmd/modemtool           直接操作模块的排障工具
  internal/               模块驱动（ec20）与模拟模块（sim）、PDU 编解码、存储、业务核心、HTTP 接口、通话、Noise、多路复用、推送
  e2e/                    端到端测试：真起中转和网关两个进程，用模拟模块跑完整流程
  deploy/                 systemd、udev、Docker（compose）、Podman（Quadlet）、nginx 的样例
mock-gateway/             网关的替身：单个 Python 文件，无依赖，带种子数据和造数据的管理接口（没有通话音频）
scripts/
  check_l10n.py           检查 app 界面文案是不是都有英文（见"多语言"）
  interop.sh              Swift 客户端对着真的 Go 网关和中转联调（模拟模块）
  build-ipa.sh            构建未签名的 IPA（CI 发版用，本地也能跑）
  resign-ipa.sh           用自己的签名身份和描述文件重签那个 IPA，可顺带装到手机
.github/workflows/
  images.yml              跑 Go 测试，构建 simlink-gateway、simlink-edge 镜像并发布到 GHCR
  release.yml             打版本标签时构建未签名的 IPA，附到 GitHub Release
ios/
  project.yml             XcodeGen 工程描述（.xcodeproj 不入库）
  Config/                 Base.xcconfig、Info.plist、entitlements；个人签名放 Local.xcconfig（不入库）
  Simlink/                app 界面代码
    App/                  启动（AppDelegate）、配对状态、会话（Session）、导航状态、草稿、分栏容器、调试深链
    Platform/             CallKit 适配器、PushKit 入口、推送 token 上报、通知权限与点按跳转、通话音频会话与录音、
                          通话选路（通话通道 / mock 假信令）
    DesignSystem/         共用组件和格式：头像、验证码胶囊、状态行、时间格式、触感、剪贴板
    Features/             Pairing / Messages / Calls / Settings
  SimlinkNotificationService/  通知服务扩展：解密新短信、未接来电推送的正文，显示联系人姓名、突出验证码（只依赖 SimlinkCore）
  SimlinkTests/           app 层的单元测试（配对状态机、调试深链开关、横幅判定、CallKit 适配器、token 上报、录音状态机与写入、通话选路、
                          通知服务扩展的入口类、通知上的操作与后台回复、Keychain 访问组）
  SimlinkUITests/         跨功能的界面测试（真实点按）
  Packages/SimlinkKit/    业务逻辑（Swift 包，带单元测试）
    SimlinkCore           模型、号码分类与格式、网关客户端、配对、事件流、Noise 密封通道、Keychain、验证码识别、推送正文解密与排版
    SimlinkStore          本地库（GRDB）、同步引擎、发短信与各种写操作
    SimlinkCalls          通话状态机（CallManager）、接传输层 / CallKit 的接缝、VoIP 推送的处理决策
    SimlinkCallTransport  通话通道（GatewayCallTransport）：一通电话一条 WebSocket，断线接回，接音频引擎
    SimlinkMedia          通话的实时音频：μ-law、抖动缓冲、语音处理音频单元、录音混音与写入
```

## 跑起来（模拟器 + mock）

需要：Xcode 27（iOS 27.1 SDK 及以上）、[XcodeGen](https://github.com/yonaskolb/XcodeGen)、Python 3.9+。

以下命令都在仓库根目录执行，可以按顺序整段粘贴（mock 那一步要另开一个终端）。

```sh
# 1. 装 XcodeGen
brew install xcodegen

# 2. 起 mock 网关（另开一个终端，日志里能看到每个请求）。只给本机模拟器用时监听回环地址就够了；
#    监听 0.0.0.0 时，有的 Mac（开着防火墙）在 mock 刚启动的十几秒内连本机也会超时
python3 mock-gateway/mock_gateway.py --host 127.0.0.1 --port 8800

# 3. 生成工程并构建到模拟器（产物在 ios/build，已被 gitignore）
(cd ios && xcodegen generate)
xcodebuild -project ios/Simlink.xcodeproj -scheme Simlink \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' -derivedDataPath ios/build build

# 4. 启动模拟器、安装并自动配对（-pairLink 只在 DEBUG 构建、未配对时生效）
xcrun simctl boot "iPhone 18 Pro" 2>/dev/null; open -a Simulator || true   # 只是打开模拟器窗口，打不开不影响后面
APP=ios/build/Build/Products/Debug-iphonesimulator/Simlink.app
xcrun simctl install "iPhone 18 Pro" "$APP"
xcrun simctl launch "iPhone 18 Pro" "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$APP/Info.plist")" \
  -pairLink "$(curl -s http://127.0.0.1:8800/admin/pair | python3 -c 'import json,sys;print(json.load(sys.stdin)["link"])')"
```

模拟器里已经配对过别的网关（比如换过端口）时 `-pairLink` 会被忽略：先解除配对（设置页，或 `xcrun simctl openurl "iPhone 18 Pro" simlink://debug/unpair`）再启动一次。

也可以直接用 Xcode 打开 `ios/Simlink.xcodeproj` 运行，然后在配对页粘贴 mock 启动时打印的 `simlink://pair?...` 链接。

造数据（更多见 `mock-gateway/README.md`）：

```sh
curl -X POST http://127.0.0.1:8800/admin/sms  -d '{"from":"95588","body":"【工商银行】验证码 482913，5分钟内有效。"}'
curl -X POST http://127.0.0.1:8800/admin/call -d '{"from":"+8613800138000","ring_seconds":30}'
curl -X POST http://127.0.0.1:8800/admin/modem -d '{"online":false}'
```

## 跑起来（模拟器 + Go 网关，模拟模块）

mock 没有通话音频，也没有密封模式。要在模拟器上走真实的通话通道，用 Go 网关加模拟模块（`modem.kind: "sim"`）：
需要 Go（版本见 `gateway/go.mod`），配置文件和启动命令照 [gateway/README.md](gateway/README.md) 的"用模拟模块开发"一节，
里面的样例让网关在 `127.0.0.1:8080` 上提供明文接口，`-dev-admin` 把模拟模块的控制接口也挂上去，形状和 mock 的 `/admin/*` 基本一致。
开着 `"echo": true` 时，接通后网关把上行音频延迟 1 秒原样送回，模拟器上能听到自己的声音。

网关跑起来以后，构建、安装同上面第 3、4 步，只是配对链接从网关取：

```sh
xcrun simctl launch "iPhone 18 Pro" "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$APP/Info.plist")" \
  -pairLink "$(curl -s http://127.0.0.1:8080/admin/pair | python3 -c 'import json,sys;print(json.load(sys.stdin)["link"])')"
```

之前配对过 mock 的，先按上面的说明解除配对。模拟模块的去电按号码尾数走（`…0000` 忙、`…0001` 不接、其余振铃后接通），
造短信、来电、模块离线的命令也在 gateway/README.md 里。经中转的密封模式要另起 `simlink-edge`，配置见 `gateway/deploy/edge/`。

## 部署和发版

不想自己编译的话，服务端两个程序都有现成的容器镜像，app 有现成的包：

- **镜像**：`ghcr.io/<仓库所属账号>/simlink-gateway` 和 `simlink-edge`，`linux/amd64`、`linux/arm64`。打版本标签时出
  `X.Y.Z`、`X.Y` 和 `latest`，推到默认分支出 `main`。跟着 `latest` 自动升级的主机只在发版时更新。
- **怎么跑**：`gateway/deploy/` 里三种方式任选，配置文件相同：直接跑二进制的 systemd 单元（`install.sh`）、
  docker compose（自动升级配 watchtower 一类的更新器）、Podman Quadlet（镜像跑成 systemd 服务，`podman auto-update`
  定时升级；单元里打开 `Notify=true` 后，新镜像在启动阶段失败会自动退回）。模块所在的机器装 udev 规则得到 `/dev/ec20/at`、`/dev/ec20/pcm`。
  步骤见 [gateway/README.md](gateway/README.md) 的"部署"和 [gateway/deploy/edge/README.md](gateway/deploy/edge/README.md)。
- **app**：每个版本的 Release 里有一个**未签名**的 IPA。iOS 只装签过名的包，所以要用自己的 Apple 开发者身份重签：
  `scripts/resign-ipa.sh --ipa … --identity … --app-profile … --ext-profile … [--install <设备>]`。
  描述文件带 Push Notifications 时，重签的包和 Xcode 直接装的一样：后台和锁屏来电响铃（VoIP 推送 + CallKit）、通知都正常；
  同一个团队、同一个 bundle id 覆盖安装，数据和配对保留。细节和限制（免费账号没有推送）见 [docs/release.md](docs/release.md)。
- **发一个版本**：`git tag vX.Y.Z && git push origin vX.Y.Z`，两个 workflow 分别出镜像和 IPA。

## 测试

在仓库根目录执行：

```sh
# 业务逻辑
(cd ios/Packages/SimlinkKit && swift test)
# Go 网关和中转（含 e2e/：真起两个进程，用模拟模块跑配对、短信、去电来电音频；加 -race 见 gateway/README.md）
(cd gateway && go test ./...)
# 对着 mock 跑的集成测试（默认跳过；会重置 mock 的数据）。mock 用 --apns-dry-run 起时，推送用例会验发往 APNs 的请求。
# 别对着配了 APNs、连着真机的 mock 跑：来电用例会给已配对的手机真发 VoIP 推送
(cd ios/Packages/SimlinkKit && SIMLINK_MOCK_URL=http://127.0.0.1:8800 swift test --filter MockGatewayIntegration)
# mock 发 APNs 的那部分（不连 Apple）
python3 -m unittest mock-gateway/test_mock_gateway.py
# Swift 客户端对着真的 Go 网关和中转联调（模拟模块；脚本自己在空闲端口上起进程，跑完关掉）。
# 密封和明文两种模式都跑：配对、同步、收发短信、去电、来电、断线接回
scripts/interop.sh
# app 单元测试 + 界面测试。界面测试需要 mock 在 8800 端口运行；
# 别的端口：在命令前加 TEST_RUNNER_SIMLINK_MOCK_URL=http://127.0.0.1:<端口>
xcodebuild test -project ios/Simlink.xcodeproj -scheme Simlink \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' -derivedDataPath ios/build
```

### 多语言

界面有简体中文和英文。文案的源语言是简体中文：String Catalog（`Localizable.xcstrings`）的 key 就是中文原文，只填英文；
系统语言都不支持时用英文。app、扩展和包取文案都经 `AppLanguage`（`SimlinkCore`），单元测试用 `AppLanguage.pin` 固定语言。
构建不自动抽取 key（`SWIFT_EMIT_LOC_STRINGS: NO`），加改文案时自己改 catalog，再跑一遍检查：

```sh
# app 里会显示给用户的中文字面量都要在 ios/Simlink/Resources/Localizable.xcstrings 里有英文，catalog 里不能有没人用的 key；
# 也查 Info.plist 用途说明的中英文。排除规则（日志、注释、verbatim、#if DEBUG、#Preview）写在脚本开头。--list 列出每一处
python3 scripts/check_l10n.py
# 包里的同类检查在单元测试里（LocalizationTests）；模拟宿主语言
(cd ios/Packages/SimlinkKit && SIMLINK_PREFERRED_LANGUAGES=en swift test)
# app 单元测试换成英文宿主跑一遍
xcodebuild test -project ios/Simlink.xcodeproj -scheme Simlink -only-testing:SimlinkTests -testLanguage en \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' -derivedDataPath ios/build
```

界面测试按中文标签找控件，启动参数里固定了 `-AppleLanguages (zh-Hans)`；`EnglishSmokeUITests` 用英文启动走一遍主要界面，
检查界面元素里没有中文。在模拟器上看英文界面：`xcrun simctl launch <设备> <bundle id> -AppleLanguages "(en)"`。

### 真机

在 `ios/Config/Local.xcconfig`（已被 gitignore）里填自己的签名信息，然后重新 `xcodegen generate`：

```
DEVELOPMENT_TEAM = ABCDE12345
SIMLINK_BUNDLE_ID = com.example.simlink
```

app 里嵌着通知服务扩展，bundle id 是 `$(SIMLINK_BUNDLE_ID).NotificationService`，自动签名时会一起建 App ID 和描述文件。
两者的 entitlements 里有 `keychain-access-groups`（`$(AppIdentifierPrefix)` 开头，Team 前缀在签名时展开），不需要在开发者账号里另开能力。

真机访问 mock 时，去掉 `--host 127.0.0.1`，用 `--public-url http://<电脑的局域网地址>:8800` 启动 mock，让配对链接里带上手机能访问到的地址。正式环境的网关地址只来自配对二维码，app 里不写死任何域名。

#### 真机 + 推送（后台、锁屏时来电响铃）

app 不在前台时，来电靠 VoIP 推送唤醒、新短信靠普通推送，都要 mock 真的经 APNs 发出去：

1. 在开发者账号里建一把 APNs 认证密钥，下载 `AuthKey_<KEYID>.p8`，**放在仓库外**（如 `~/.appstoreconnect/private_keys/`）。App ID 要开 Push Notifications 能力。
2. 带上密钥起 mock（`<…>` 换成自己的；Team ID 就是 `Local.xcconfig` 里的 `DEVELOPMENT_TEAM`）：

   ```sh
   python3 mock-gateway/mock_gateway.py --port 8800 --public-url "http://$(ipconfig getifaddr en0):8800" \
     --apns-key ~/.appstoreconnect/private_keys/AuthKey_<KEYID>.p8 \
     --apns-key-id <KEYID> --apns-team-id <TEAMID> --apns-topic <bundle id>
   ```

3. 手机上装 app、配对，**允许通知**。mock 日志里先后出现带 `voip_token`、带 `apns_token` 的两行 `[device] … 上报`，说明 token 报上来了。
4. `curl -s -X POST http://127.0.0.1:8800/admin/push-test` 给每台设备各发一条测试推送，返回里 `status: sent`、`http: 200` 就是 APNs 收下了；
   再把 app 切到后台或锁屏，`POST /admin/call` 来一通电话，手机应响起系统来电界面。

Xcode 直接装到手机的包（不论 Debug 还是 Release 配置）用的都是开发描述文件，走 APNs 的 sandbox 环境；app 运行时读包里的
`embedded.mobileprovision` 决定上报的 `push_env`，mock 按它自动选。失败原因（`BadDeviceToken`、`TopicDisallowed` 等）和不连 Apple 的 `--apns-dry-run` 见 `mock-gateway/README.md` 的"真机 + 推送"。

自己日常用的包建议用 Release 配置安装：Xcode 里 Product → Scheme → Edit Scheme → Run → Build Configuration 选 Release。
Release 包里没有调试深链和 `-pairLink`。Debug 包装到真机上时这些入口也默认关闭（任何网页、app 都能打开 `simlink://` 链接，
而调试深链不经确认就能发短信、拨号、解除配对）；确实要在真机上调试时，在 scheme 的启动参数里加 `-enableDebugLinks YES`。

## 调试深链（仅 DEBUG 构建，默认只在模拟器上生效）

用 `xcrun simctl openurl booted "<链接>"` 触发。号码参数按手输规则规范化，`+` 要写成 `%2B`。
真机上的 Debug 包默认不理这些链接，要带启动参数 `-enableDebugLinks YES` 才开（`-pairLink` 也受这个开关管）。

| 链接 | 作用 |
|---|---|
| `simlink://debug/tab/<messages\|calls\|settings>` | 切换 tab |
| `simlink://debug/thread?peer=<号码>` | 打开会话 |
| `simlink://debug/compose[?peer=<号码>]` | 写新信息 |
| `simlink://debug/home` | 回到会话列表 |
| `simlink://debug/draft?peer=<号码>&text=<文字>[&repeat=N]` | 写草稿并打开会话 |
| `simlink://debug/press-send` | 按一下当前对话页的发送按钮 |
| `simlink://debug/send?peer=<号码>&body=<文字>` | 直接发出一条（不经过输入框） |
| `simlink://debug/search?q=<词>` | 会话搜索（q 为空即清除） |
| `simlink://debug/retry?peer=<号码>` / `retry-now?peer=` | 对最后一条失败消息弹"重新发送 / 删除" / 直接重发 |
| `simlink://debug/delete-thread?peer=<号码>[&confirm=1]` | 删除会话（弹确认 / 直接删） |
| `simlink://debug/read?peer=<号码>` | 标为已读 |
| `simlink://debug/select-text?peer=<号码>` | 对最后一条消息打开"选择文本" |
| `simlink://debug/scroll-top` | 对话页滚到顶部 |
| `simlink://debug/recipient?text=<文字>` | 新信息页的收件人输入 |
| `simlink://debug/keypad[?number=<号码>]` | 打开拨号盘（可预填） |
| `simlink://debug/dial?number=<号码>` | 发起去电（与点"呼叫"同一入口） |
| `simlink://debug/calls/select?index=<n>` / `?id=<通话 ID>` | 选中一条通话记录 |
| `simlink://debug/calls/deselect` / `calls/closekeypad` | 取消选中 / 收起拨号盘 |
| `simlink://debug/calls/dismiss` / `calls/insist` | 对去电前的提示选"取消" / 选"仍然呼叫"（紧急号码即"经网关拨打"） |
| `simlink://debug/calls/filter?missed=<0\|1>` | 最近通话只看未接 |
| `simlink://debug/call/<answer\|decline\|hangup\|minimize\|expand>` | 操作当前通话 |
| `simlink://debug/call/dtmf?digits=<0-9*#>` | 通话中按键 |
| `simlink://debug/call/<mute\|speaker>?on=<0\|1>` / `call/keypad?show=<0\|1>` | 静音、扬声器、按键音键盘 |
| `simlink://debug/call/record?on=<0\|1>` | 通话中开始 / 暂停录音（先 `xcrun simctl privacy <设备> grant microphone <bundle id>` 预授权麦克风） |
| `simlink://debug/layout?mode=<split\|compact\|auto>` | 强制两栏 / 单栏，用来在 iPad 上模拟折叠屏的展开、折叠 |
| `simlink://debug/unpair` | 解除配对 |

## 现状

- Go 网关（`simlink-gateway`）：EC20 驱动（AT 口收发短信、长短信重组、拨号 / 接听 / 挂断、按键音、状态轮询，PCM 口收发语音），
  SQLite 存短信和通话记录，实现 docs/api.md 的接口、同步和事件流，发 APNs 推送；经中转的密封模式（Noise）和局域网明文模式；
  配对、设备管理、状态查询走本机的管理 socket。另有模拟模块，开发和测试不需要硬件。
- 中转（`simlink-edge`）：手机和网关都向它连出，它只做多路复用和转发密文，不持有任何密钥（docs/transport.md 第 2、3 节）。
- 真实的通话路径：app 的通话通道 ↔ 中转 ↔ 网关 ↔ 模块的 PCM 口。除了各端的单元测试和 `gateway/e2e`
  （真起中转和网关进程、用模拟模块跑去电和来电音频），整条链路已经在真机和真实模块上跑通：经中转的密封配对、
  收短信并收到推送、去电双向通话。通话音质是模块给主机的 8 kHz 窄带，听感接近普通电话，不是高清语音。
- 配对（扫码或粘贴链接）、解除配对、授权失效后回到配对页。
- 短信：会话列表、验证码 / 取件码在列表和横幅里一键复制、对话、发送状态与失败重试、草稿（杀掉 app 也不丢）、搜索（点结果定位到那条）、删除（先确认）、新信息（可从通讯录选人）。
- 电话：最近通话、未接筛选、详情、拨号盘、去电和来电的全屏界面（静音、扬声器、按键音、收起成顶部条）。
  通话开始时把音频会话配成通话用（`playAndRecord` + `voiceChat`，允许蓝牙免提），扬声器按钮真的切换输出，
  在系统通话界面或控制中心切的扬声器也会同步回 app；听筒出声时贴耳熄屏（界面收起时也是），全屏通话界面开着时屏幕常亮。
- 通话语音：真实网关上通话走通话通道（`GatewayCallTransport`，docs/transport.md 第 6 节），密封配对时整条通道端到端加密；
  对着 Python mock 时走 mock 的假信令（`SimulatedCallTransport`），没有声音。走哪条由网关自己报的能力决定（见下）。
  CallKit 模式下接听请求一发出就完成系统的接听动作，系统激活音频和模块接听同时进行；每次向系统报告来电、请求去电之前
  先同步配好音频会话的类别。模拟器（app 内来电界面）上去电发出、来电接听后 app 自己激活音频会话，引擎同样启动（回环引擎）。
- 麦克风：配对成功后先问通知、再问麦克风；之前就配对过的在回到前台时补问。被拒时电话列表顶部有提示（带"去设置"），
  照样能打能接，只是对方听不到；设置页"麦克风"一组看状态。
- 通话录音：通话界面右上角"录音"按钮，再点暂停，同一通里接着写同一个文件；设置里可以打开"默认录音"（接通即自动录，
  打开前提醒遵守当地法规）。录的是通话引擎里双方混好的声音（不是单独开麦克风）。录音是
  `Application Support/Simlink/Recordings/<通话 ID>.m4a`（8 kHz 单声道 AAC，24 kbps），通话中先写 `<通话 ID>.recording.caf`，
  挂断后在后台转码；app 在通话中被杀掉的话，下次打开时把留下的 `.caf` 补救成正式录音。一路声音都没有（mock）时不留文件。
  只在本机、不进 iCloud 备份、不上传网关；在通话详情里播放、分享、删除，列表里有录音的通话带波形标记；解除配对时一起删掉。
- 配对安全提示：配对链接没有网关公钥（`k`，即没有端到端加密）又指向公网时，确认页醒目警告（http 和 https 都算），
  用户坚持可以继续。设置页只显示网关的主机名（密封模式的根地址路径里有 secret），并显示这次配对是否端到端加密。
- 不替用户做决定：紧急号码（建议用系统电话）、模块离线、VoLTE 未注册、疑似短信通道号、看起来是固话的短信收件人，
  都只给提示，用户坚持就照做，结果以网关为准。只有物理上做不到的才不提供：没有号码可拨可回的（字母发件人、隐藏号码），
  以及模块同一时刻只能有一通电话。
- 离线可看：本地库缓存全部短信和通话记录；模块离线、网关连不上、同步失败时列表顶部有提示。
- 宽屏两栏、窄屏单栏；切换时选中的会话、输入到一半的文字、进行中的通话都不丢（状态都在 app 级模型和数据库里）。
- 深色模式、动态字体、VoiceOver 标签；日志不记短信正文和完整号码，不接任何统计上报。
- 后台、锁屏来电（真机）：PushKit 收 VoIP 推送、CallKit 显示系统来电界面，接通后回到 app 的通话界面；
  去电也报给 CallKit，系统"最近通话"、通讯录里点回拨会进 app 的统一拨号入口（前置检查照样只提示、可坚持）。
  模拟器上 PushKit 不工作，仍用 app 内的来电界面（`InAppCallUI`），界面测试依赖它。
- 推送注册：配对后上报 VoIP token、普通推送 token 和 `push_env`（按包里实际签名用的描述文件：开发描述文件 → `sandbox`，
  没有描述文件的 App Store / TestFlight 包和 Ad Hoc 包 → `production`）；配对成功后申请通知权限，被拒只影响短信、未接来电的提醒，
  不影响来电响铃。设置页"推送"一组看状态。
- 通知服务扩展：新短信、未接来电的推送正文用配对时下发的 `push_key` 加密（AES-256-GCM，`docs/api.md` 5.4），
  扩展解密后显示发件人（通讯录里有就用姓名，按号码单条查，沿用 app 的通讯录授权）和正文，验证码 / 取件码放在副标题；
  同一个对端的通知分在一组；点开通知直接进那个会话（未接来电进通话详情）。解不开时保留"新短信""未接来电"占位文案。
  密钥放在 app 和扩展共享的 Keychain 访问组里（只有 `push_key`，扩展读不到 bearer token），app 每次启动恢复会话时写一遍，
  所以扩展上线前就配对的设备升级后不用重新配对。模拟器上 `simctl push` 不经过扩展（见 `mock-gateway/README.md`）。
- 通知上的操作：新短信可以直接"回复"（不打开 app，经网关发出，发出后标为已读；没发出去时再来一条本地通知说明原因，
  点开进会话，失败的那条在会话里能重试）；未接来电可以"回拨"（打开 app，走统一拨号入口）。
  按钮由通知服务扩展解密后按内容决定（对端没有可回、可拨的号码就不给"回复""回拨"），解不开的占位通知没有按钮。
- 通知：图标角标跟着本地的未读短信 + 没看过的未接来电走，全读完时清掉通知中心里的旧通知；app 在前台且事件流连着时不弹新短信通知
  （app 内有横幅），事件流断着时照常弹。勿扰、专注模式下系统不显示的来电按未接处理（服务端记未接、照常发未接来电通知），不记成拒接。

### 通话走哪条路

`Session` 里的 `CallPathTransport` 按网关自己报告的能力给每通电话选路（`CallPath.resolve`），不靠启动参数，
真机连 mock、模拟器连真实网关都能对：

- 密封配对（配对链接带 `k`）：一律走通话通道。mock 只有明文模式。
- 明文配对：看缓存的 `GET /v1/config`。还带着旧的 `sip` 块、又没有 `media` 块的是 mock，走假信令；其余一律走通话通道。
  配置还没读到时（VoIP 推送冷启动）最多等 1 秒库里的缓存，库里没有就现取一次，都拿不到按通话通道处理。

界面测试对着 mock 跑，配置里有 `sip` 没有 `media`，所以固定走假信令，不碰音频会话；`-skipNotificationPrompt YES`
同时跳过通知和麦克风的权限请求。

接口细节见 [docs/api.md](docs/api.md)。
