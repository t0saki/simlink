# 发布

一个版本由一个 `v*` 标签触发，两个 workflow 各出一部分：

| workflow | 产物 | 去处 |
|---|---|---|
| `.github/workflows/images.yml` | `simlink-gateway`、`simlink-edge` 容器镜像（`linux/amd64`、`linux/arm64`） | GHCR：`ghcr.io/<仓库所属账号>/simlink-gateway`、`…/simlink-edge` |
| `.github/workflows/release.yml` | 未签名的 `Simlink-<版本>-unsigned.ipa`、它的 `.sha256`、两份 entitlements | 同名标签的 GitHub Release，同时留一份在这次运行的 artifact 里 |

## 发一个版本

1. 需要的话改 `ios/Config/Base.xcconfig` 的 `MARKETING_VERSION`（只是默认值，打标签发版时以标签为准），提交到默认分支。
2. 打标签并推送：

   ```sh
   git tag v1.2.3
   git push origin v1.2.3
   ```

之后：

- **镜像**带三个标签：`1.2.3`、`1.2`、`latest`。`latest` 只在打版本标签时移动，跟着它自动更新的主机（watchtower、podman auto-update）只在发版时升级；推到默认分支只更新 `main` 和 `sha-<提交>`。
- **IPA**：`CFBundleShortVersionString` 取标签去掉 `v` 后的数字部分（`v1.2.3-rc1` 得 `1.2.3`，文件名保留 `-rc1`），`CFBundleVersion` 是这个 workflow 的运行序号（`github.run_number`），只增不减。Release 不存在时创建，说明由 GitHub 按提交和合并请求自动生成；已存在时只补传文件，同名文件覆盖。

也可以在 Actions 页面手动运行 `release`：

- 在分支上运行：版本号是 `Base.xcconfig` 里的版本加 `-dev`，只出 artifact，不碰任何 Release。
- 在标签上运行并勾选 `publish`：和推送标签一样，用来重传某个版本的 IPA。

## 在本地构建 IPA

需要 Xcode 27.3 和 XcodeGen（`brew install xcodegen`）。在仓库根目录执行：

```sh
scripts/build-ipa.sh                                    # 版本、构建号取 Base.xcconfig
scripts/build-ipa.sh --version 1.2.3 --build 42 --output /tmp/simlink-ipa
```

产物默认在 `ios/build/release/`（已被 gitignore），最后一行打印 IPA 的路径；DerivedData、归档和 xcodebuild 日志在它下面的 `work/`，不用 `~/Library/Developer/Xcode/DerivedData`。

脚本先 `xcodegen generate`，再以 Release 配置 `xcodebuild archive`，关掉所有目标的签名，然后把 `Simlink.app` 打成 `Payload/Simlink.app` 的 zip。它不使用个人签名配置：`Local.xcconfig` 里的 `DEVELOPMENT_TEAM`、`SIMLINK_BUNDLE_ID` 在命令行上被覆盖成"没有团队"和入库的 bundle id。打包前会检查：包里没有 `embedded.mobileprovision` 和 `_CodeSignature`（有就说明签名没关掉），也找不到 `Local.xcconfig` 里的 Team ID；任何一项不满足都直接失败。

校验下载的文件：

```sh
shasum -a 256 -c Simlink-1.2.3-unsigned.ipa.sha256
```

## 未签名的 IPA 是什么、不是什么

**是**：Release 配置、arm64、iOS 27.1 起的 app，`PlugIns/` 里嵌着通知服务扩展。没有签名，没有描述文件，也没有 entitlements（entitlements 是签名的一部分）。

**不是**：能直接装到手机上的包。iOS 只装签过名的 app，必须先用自己的 Apple 开发者身份重签。也不能原样提交 App Store 或 TestFlight。

### 重签需要什么

包里有两个要签名的 bundle，**两个都要签**，先签扩展、再签 app（app 的签名把扩展的签名封在里面）：

| bundle | 默认 bundle id | entitlements |
|---|---|---|
| `Payload/Simlink.app/PlugIns/SimlinkNotificationService.appex` | `<app 的 bundle id>.NotificationService` | `SimlinkNotificationService.entitlements` |
| `Payload/Simlink.app` | 入库的 `SIMLINK_BUNDLE_ID` | `Simlink.entitlements` |

各自要一个描述文件（放进 bundle 里，名为 `embedded.mobileprovision`），对应的 App ID 需要这些能力：

- **app**：Push Notifications。`aps-environment` 在文件里写的是 `development`，要和描述文件一致：开发描述文件用 `development`，Ad Hoc 和分发描述文件用 `production`。app 运行时读包里的 `embedded.mobileprovision` 决定上报给网关的推送环境，不需要另外配置。
- **两者**：`keychain-access-groups`，组名以 Team 前缀开头，属于默认就有的钥匙串共享，不需要另开能力。项目不用 App Groups。
- 后台模式（`UIBackgroundModes`：`audio`、`voip`）写在 `Info.plist` 里，随包带着，不用在描述文件里开。VoIP 推送和普通推送共用 Push Notifications 这一项能力。

entitlements 文件和两个 `Info.plist` 里留着占位符 `$(AppIdentifierPrefix)`，签名前要换成签名团队的前缀，即 `<TEAMID>.`（Team ID 后面带一个点）：

- `Simlink.entitlements`、`SimlinkNotificationService.entitlements` 里的 `keychain-access-groups`；
- app 和扩展的 `Info.plist` 里的 `SimlinkSharedKeychainGroup`（值形如 `$(AppIdentifierPrefix)<bundle id>.shared`），两处要和 entitlements 里以 `.shared` 结尾的那一项完全相同。

`SimlinkSharedKeychainGroup` 没替换时 app 照常工作，只是不和扩展共享推送密钥：通知里显示不了短信正文和来电号码，只有占位文案。

仓库里的 `scripts/resign-ipa.sh` 把下面这些步骤做完：团队、两个 bundle id 和推送环境都从两份描述文件里读，entitlements 按描述文件现生成，所以不需要 Release 里那两份 entitlements 文件，也不用手工替换占位符。两份描述文件都可以是通配的：`<前缀>.*` 保留 IPA 里原有的 bundle id；`<前缀>.com.example.*` 这样的前缀通配也保留原有的 id，但 id 必须以 `com.example.` 开头，不匹配时脚本报错退出（扩展的 id 跟着 app 的走）。注意通配 App ID 开不了 Push Notifications，app 用通配描述文件就收不到推送。加 `--install <设备>` 会顺带用 `devicectl` 装到手机上。

```sh
security find-identity -v -p codesigning      # 找签名身份
scripts/resign-ipa.sh --ipa Simlink-1.2.3-unsigned.ipa \
    --identity "<签名身份>" \
    --app-profile app.mobileprovision --ext-profile ext.mobileprovision
```

同一个团队、同一个 bundle id 重签的包覆盖安装在旧版本上，数据和配对都保留：钥匙串组的前缀没变。

想手工做、或者用别的重签工具时，步骤如下（以 `codesign` 为例，身份和描述文件换成自己的；也可以用别的重签工具，要求相同）。两份 entitlements 是 Release 里和 IPA 并列的单独文件，不在 IPA 里；下面假设它们和 IPA、两个描述文件放在同一个目录，在这个目录里执行：

```sh
TEAM=<TEAMID>                     # 签名团队的 Team ID
BUNDLE=<app 的 bundle id>         # 没换 bundle id 时就是入库的 SIMLINK_BUNDLE_ID
unzip -q Simlink-1.2.3-unsigned.ipa -d work
APP=work/Payload/Simlink.app EXT=work/Payload/Simlink.app/PlugIns/SimlinkNotificationService.appex

# 包里的 Info.plist 是二进制 plist，用 plutil 改，不要用 sed 或文本编辑器
for p in "$APP/Info.plist" "$EXT/Info.plist"; do
  plutil -replace SimlinkSharedKeychainGroup -string "$TEAM.$BUNDLE.shared" "$p"
done
# entitlements 是 XML 文本，可以直接替换
sed -i '' "s/\$(AppIdentifierPrefix)/$TEAM./g" Simlink.entitlements SimlinkNotificationService.entitlements
# 文件里没有、但签名里要有的两项：应用标识（<前缀>.<bundle id>）和团队，
# 缺了 iOS 对不上描述文件，通常装不上（resign-ipa.sh 也是这样补的）
plutil -insert application-identifier -string "$TEAM.$BUNDLE" Simlink.entitlements
plutil -insert application-identifier -string "$TEAM.$BUNDLE.NotificationService" SimlinkNotificationService.entitlements
for e in Simlink.entitlements SimlinkNotificationService.entitlements; do
  plutil -insert 'com\.apple\.developer\.team-identifier' -string "$TEAM" "$e"
done

cp ext.mobileprovision "$EXT/embedded.mobileprovision"
cp app.mobileprovision "$APP/embedded.mobileprovision"
codesign -f -s "<签名身份>" --entitlements SimlinkNotificationService.entitlements "$EXT"
codesign -f -s "<签名身份>" --entitlements Simlink.entitlements "$APP"
(cd work && zip -qry ../Simlink-resigned.ipa Payload)
```

### 换 bundle id

在自己的账号下用入库的 bundle id 多半注册不了，通常要换成自己的。要改的地方：

- 两个 `Info.plist` 的 `CFBundleIdentifier`（`plutil -replace CFBundleIdentifier -string <新 id> <Info.plist>`）。扩展的必须是 app 的 bundle id 加 `.NotificationService` 这样的后缀，否则 iOS 拒绝安装；
- 两份 entitlements 和两个 `Info.plist` 里 `keychain-access-groups`、`SimlinkSharedKeychainGroup` 中的 bundle id。上面的步骤里 `BUNDLE` 设成新 id 时，`Info.plist` 那两处已经一并改好，entitlements 里的 bundle id 还要另外替换。

### 免费 Apple ID 的限制

免费账号（Personal Team）开不了 Push Notifications，它的描述文件里没有 `aps-environment`。签名前要先把这一项从 `Simlink.entitlements` 里删掉，只留 `keychain-access-groups`，否则描述文件不允许这个 entitlement，iOS 拒绝安装：

```sh
plutil -remove aps-environment Simlink.entitlements
```

这样重签出来的 app 能装、能用，但：

- 收不到 VoIP 推送：app 不在前台、锁屏时**来电不会响铃**；
- 收不到普通推送：后台时**新短信、未接来电没有通知**。

app 在前台时靠事件流照常收短信和来电。免费账号的描述文件 7 天过期，过期后要重签重装。

### 网关的推送配置

推送由网关直接发往 APNs（`gateway/README.md` 的"配置"一节）。重签的人要用**自己的** APNs 认证密钥，而且密钥所属的团队必须拥有 app 的 App ID：

- `apns.key_file`、`apns.key_id`、`apns.team_id`：自己开发者账号里建的 `.p8` 密钥、它的 Key ID、团队的 Team ID。也可以放环境变量 `SIMLINK_APNS_KEY_FILE`、`SIMLINK_APNS_KEY_ID`、`SIMLINK_APNS_TEAM_ID`（样例 `gateway/deploy/gateway/secrets.env.example`）。三项齐了才发推送。
- topic 不用配：app 配对后上报自己的 bundle id，普通推送的 topic 就是它，VoIP 推送是 `<bundle id>.voip`（`docs/api.md` 2.3、5.0）。`apns.bundle_id` 只在 app 没上报时兜底，换了 bundle id 时一并改掉。
- `apns.env` 一般不配，按 app 上报的推送环境选 sandbox 或 production。

密钥的团队和 bundle id 对不上时，APNs 返回 `TopicDisallowed` 或 `DeviceTokenNotForTopic`，可以在网关的推送记录里看到（`gateway/README.md` 的"排障"）。
