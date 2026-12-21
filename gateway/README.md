# gateway

Simlink 的服务端，Go 写的，模块名 `simlink/gateway`。两个程序：

| 程序 | 跑在哪 | 作用 |
|---|---|---|
| `simlink-gateway` | 插着 4G 模块的机器（home） | 独占模块；存短信和通话记录（SQLite）；提供 app 的接口（`docs/api.md`）；跑通话；发 APNs 推送。主动拨出到 edge，不需要入站端口 |
| `simlink-edge` | 有公网地址的主机 | 中转：手机和 home 都连它，它只转发 Noise 密文，看不到内容，也没有任何密钥（`docs/transport.md` 第 2、3 节） |

另有排障用的 `modemtool`（见文末）。

协议和行为以这几份文档为准：

- `../docs/transport.md`：线路、多路复用、Noise、通话通道、配对链接
- `../docs/api.md`：业务接口、同步、推送负载
- `../docs/modem-notes.md`：EC20 模块的实测行为

## 构建

只需要 Go（版本见 `go.mod`），不需要 cgo：SQLite 用的是纯 Go 实现，交叉编译直接出静态二进制。

```sh
cd gateway
go build ./cmd/simlink-gateway ./cmd/simlink-edge ./cmd/modemtool

# 交叉编译
for arch in amd64 arm64; do
  for cmd in simlink-gateway simlink-edge modemtool; do
    CGO_ENABLED=0 GOOS=linux GOARCH=$arch go build -trimpath \
      -ldflags "-X main.version=$(git describe --always --dirty)" \
      -o dist/linux-$arch/$cmd ./cmd/$cmd
  done
done
```

`-X main.version` 只对 `simlink-gateway` 有意义（出现在 `/v1/status` 和日志里），给另外两个传也无害。

测试：

```sh
go test -race ./...            # 包括 e2e/：真起 edge 和网关两个进程，约 20 秒
go test -race ./e2e -v         # 只跑端到端
```

`e2e/` 会先用 `go build`（带 `-race` 时同样带上）编出两个程序，再用模拟模块跑完整流程：经 edge 和经局域网两种方式的配对、同步、收发短信、长短信乱序到达、回声模式下的去电和来电音频、两台设备抢接、撤销设备、两个进程各自重启。测试结束时检查日志里没有号码、正文、密钥和配对码。

## 配置

一个 JSON 文件，默认 `/etc/simlink-gateway/config.json`，`-config` 指定别的。不认识的字段直接报错。`deploy/gateway/config.example.json` 是部署用的样例。

| 字段 | 默认 | 说明 |
|---|---|---|
| `data_dir` | `/var/lib/simlink-gateway` | 数据库 `simlink.db` 和 home 的 Noise 静态私钥 `home_static.key`（首次启动生成，0600，不进日志）。**要备份**：私钥丢了，所有手机都得重新配对 |
| `admin_socket` | `<data_dir>/admin.sock` | 管理用的 unix socket，`pair`、`devices`、`status` 子命令走它 |
| `admin_socket_mode` | `0600` | socket 的权限；`0660` 让同组用户也能用。不允许给其他用户权限 |
| `modem.kind` | 必填 | `ec20`（真模块）或 `sim`（模拟模块，只用于开发） |
| `modem.at_path`, `modem.pcm_path` | `/dev/ec20/at`, `/dev/ec20/pcm` | 只对 `ec20`。设备节点由 udev 规则生成，见下文 |
| `modem.call_gap` | 驱动默认 | 只对 `ec20`：两通电话之间的最短间隔（Go 时长，如 `"8s"`），原因见 `modem-notes.md` |
| `modem.sim.echo` | `false` | 只对 `sim`：接通后把上行音频延迟 1 秒原样送回 |
| `modem.sim.time_scale` | `1` | 只对 `sim`：脚本化延迟（振铃、接通）的倍率，测试里用 `0.1` |
| `modem.sim.offline` | `false` | 只对 `sim`：启动时模块离线 |
| `edge.phone_url` | — | 手机用的根地址 `https://<host>/a/<phone-secret>`，即密封配对链接里的 `u` |
| `edge.home_url` | — | home 拨入点 `wss://<host>/a/<home-secret>/h` |
| `edge.conns` | `2` | 保持空闲的连接数（通话会独占一条，另补一条） |
| `edge.proxy` | — | 备用出口：`http://host:port`（CONNECT）或 `socks5://host:port`。直连连续失败 3 次后改走它 |
| `edge.tls` | `chrome` | `chrome`：uTLS 模拟浏览器的握手；`standard`：Go 自带 TLS |
| `lan.enabled` | `false` | 在局域网上直接提供明文 `/v1/*` 和 `/v1/call`（开发、模拟器） |
| `lan.listen` | `127.0.0.1:8080` | 监听地址。默认只听本机 |
| `lan.public_url` | `http://<listen>` | 明文配对链接里的根地址；监听 `0.0.0.0` 时必填 |
| `apns.key_file`, `apns.key_id`, `apns.team_id` | — | APNs 认证密钥（`.p8`）。三项齐了才发推送；都不配就不发推送，启动时记一条日志 |
| `apns.bundle_id` | — | app 没上报 `bundle_id` 时用的 topic |
| `apns.env` | 按设备上报 | 强制 `sandbox` 或 `production` |
| `apns.dry_run` | `false` | 构造并签名、记日志，但不发。可以不给密钥 |
| `sms_max_chars` | `1000` | 一条短信的上限（Unicode 码位） |
| `block_emergency` | `false` | 拒绝经网关拨紧急号码 |
| `log_level`, `log_format` | `info`, `text` | `debug`/`info`/`warn`/`error`；`text` 或 `json` |

edge 和 lan 至少要开一个。

**含密钥的值可以放环境变量**，配置文件里就不用写，systemd 用 `EnvironmentFile=`，容器用 `env_file`（样例 `deploy/gateway/secrets.env.example`）：

| 环境变量 | 覆盖 |
|---|---|
| `SIMLINK_EDGE_PHONE_URL` | `edge.phone_url` |
| `SIMLINK_EDGE_HOME_URL` | `edge.home_url` |
| `SIMLINK_EDGE_PROXY` | `edge.proxy` |
| `SIMLINK_APNS_KEY_FILE`, `SIMLINK_APNS_KEY_ID`, `SIMLINK_APNS_TEAM_ID` | `apns.*` |

日志里不出现完整号码（打码）、短信正文、token、密钥和配对链接；edge 的地址只记主机名。

## 用模拟模块开发

```sh
cat > /tmp/sg.json <<'EOF'
{
  "data_dir": "/tmp/sg/data",
  "admin_socket": "/tmp/sg/admin.sock",
  "modem": {"kind": "sim", "sim": {"echo": true}},
  "lan": {"enabled": true, "listen": "127.0.0.1:8080"},
  "apns": {"dry_run": true, "bundle_id": "com.example.simlink"},
  "log_level": "debug"
}
EOF
go run ./cmd/simlink-gateway run -config /tmp/sg.json -dev-admin
```

模拟模块的去电按号码尾数走：`…0000` 振铃后忙，`…0001` 一直不接，其余 1.5 秒振铃、4 秒接通。

`-dev-admin`（只在 `modem.kind` 为 `sim` 且开了 lan 时允许）把模拟模块的控制接口也挂到局域网监听上，形状尽量和 Python mock 一致，给模拟器和 UI 测试用。不加时这些接口只在管理 socket 上（`curl --unix-socket /tmp/sg/admin.sock http://x/admin/...`）。

开了 `-dev-admin` 之后有几处和平时不同：

- 配对限速从每个来源每分钟 5 次放宽到 600 次（测试里每个用例都要配一台新设备）。
- 模拟模块离线时 VoLTE 注册也会掉，恢复要同时发 `{"online": true, "ims_registered": true}`。
- `/admin/pushes` 是网关自己的格式：每次投递一条，字段有 `kind`、`type`、`ref`、`device_id`、`outcome` 等，和 Python mock 的格式不一样。

```sh
B=http://127.0.0.1:8080
curl -X POST $B/admin/pair                                                  # {"link": "simlink://pair?…", …}
curl -X POST $B/admin/sms  -d '{"from":"12345","body":"测试"}'               # 长短信加 "reverse": true 模拟乱序
curl -X POST $B/admin/call -d '{"from":"+8613800138000","ring_seconds":30}'  # 返回通话记录，id 用于下一行
curl -X POST $B/admin/calls/<id>/end                                        # 对方挂断
curl -X POST $B/admin/modem -d '{"online":false}'                           # 还有 ims_registered、signal_bars、echo
curl $B/admin/sim                                                           # 模块发出的短信、收到的 DTMF
curl $B/admin/pushes                                                        # 最近的推送结果（token 打码，不含负载）
```

## 配对

```sh
simlink-gateway pair -config /etc/simlink-gateway/config.json          # 经 edge 的密封链接
simlink-gateway pair -config … -lan                                     # 局域网明文链接
```

打印 `simlink://pair?u=…&c=…&k=…`：`u` 是根地址、`k` 是 home 的静态公钥，都是不带填充的 base64url（`docs/transport.md` 第 7 节）。装了 `qrencode` 的话同时在终端画二维码，用 app 扫。配对码一次有效、10 分钟过期。链接只打到标准输出，不进日志，也不经过 edge。

其他管理命令：

```sh
simlink-gateway devices                     # 已配对设备
simlink-gateway devices revoke d_0123abcd   # 撤销：立即断开它的会话、事件流和通话通道
simlink-gateway status                      # 模块、edge 连接、当前通话、计数（不含个人数据）
```

都走管理 socket，可以用 `-socket PATH` 直接指定。

## 部署

```
phone ──TLS 443──▶ edge ◀──TLS 443── home（simlink-gateway + 模块）
```

**edge**：放在有公网地址和域名的主机上，可以直接监听 443（证书用 ACME 自动申请），也可以放在一个按 SNI 透传 TLS 的前端（如 nginx `stream` + `ssl_preread`）后面，和别的站点共用 443。生成两把路径密钥、配置文件、systemd 单元和 nginx 样例都在 `deploy/edge/`。

**网关**：放在插着模块的机器上。`deploy/gateway/` 里有：

- `simlink-gateway.service`：systemd 单元，专用用户 `simlink`，`ProtectSystem=strict`、`NoNewPrivileges`、只放行 USB 串口设备等加固项；数据在 `StateDirectory`，管理 socket 在 `/run/simlink-gateway/`。
- `install.sh`：建用户和目录、装二进制和单元，不覆盖已有配置；不加 `--enable` 不会启用或启动，`--dry-run` 只打印步骤，`--udev` 顺带装下面的规则。
- `99-simlink-ec20.rules` 和 `simlink-ec20-dev`：按 USB 接口号（`2c7c:0125`，接口 `02` 是 AT 口、`01` 是 PCM 音频口）生成 `/dev/ec20/at`、`/dev/ec20/pcm`，属主在 `/etc/default/simlink-ec20` 里配，并让 ModemManager 不碰这个模块。生成的是真设备节点，模块重新枚举时原地替换。
- `Dockerfile`、`compose.example.yaml`：容器方式，非 root、无 capability、只读根文件系统；`/dev/ec20` 以目录挂进容器，cgroup 只放行 USB 串口。镜像由 CI 构建并发布到 GHCR（`.github/workflows/images.yml`）：`ghcr.io/<仓库所属账号>/simlink-gateway` 和 `simlink-edge`，`linux/amd64` 与 `linux/arm64` 都有；默认分支出 `main` 和 `sha-<提交>`；打 `vX.Y.Z` 标签出 `X.Y.Z`、`X.Y` 和 `latest`。`latest` 只随版本标签移动：想让主机自动跟发布版（watchtower、podman auto-update）就用 `:latest`，想跟分支就用 `:main`。包设为公开之后，`ghcr.io` 可以换成任意一个 GHCR 拉取代理的主机名。中转的容器用法见 `deploy/edge/README.md`。
- `simlink-gateway.container`：Podman Quadlet 单元，把同一个镜像跑成普通的 systemd 服务（`systemctl status simlink-gateway`、`journalctl -u simlink-gateway` 照常用），`podman-auto-update.timer` 在标签移动时拉新镜像并重启，重启失败就退回上一个镜像。示例单元里的 `Notify=true` 默认是注释掉的，需要时自己打开。不打开时进程一跑起来就算启动成功，只有容器本身建不起来、起不来才回滚。打开后的好处：0.1.0 之后的镜像会在配置、数据库、密钥和监听都就绪后经 `sd_notify` 报 `READY=1`（不等模块插上、不等 edge 连上），重启要等到这一条才算成功，所以新镜像的网关在启动阶段失败（配置不被接受、数据库迁移失败、端口或 socket 绑不上）也会回滚；报过 READY 之后再崩溃不会回滚。前提：正在跑的镜像、以及自动升级可能退回去的镜像，都要比 0.1.0 新（0.1.0 不报 READY）。打开后执行 `systemctl daemon-reload && systemctl restart simlink-gateway`，确认 `systemctl show -p ActiveState simlink-gateway` 是 `active`（不是一直 `activating`），`journalctl -u simlink-gateway` 里没有 `NOTIFY_SOCKET is set but writing READY failed` 这条错误。要是 READY 一直没到（镜像不报，或者容器写不进 notify socket），systemd 会在 `TimeoutStartSec` 到点时杀掉服务，再因为 `Restart=always` 重新拉起，如此循环：每隔 `TimeoutStartSec` 重启一次网关，每次都挂断正在进行的通话。遇到这种情况就把这一行重新注释掉。沿用 systemd 方式留下的文件（`config.json`、`AuthKey.p8` 是 `0640 root:simlink`）时，容器用户要读得到它们：把单元里的 `User=`、`Group=` 改成 `simlink` 账号的数字 id，或者把文件改归 65532；不用 APNs 时去掉 `AuthKey.p8` 那条挂载，单元开头的注释有细节。用 docker compose 时，自动升级交给 watchtower 一类的更新器。自动升级会重启网关，正在进行的通话会被挂断，定时放在不打电话的时段。
- `config.example.json`、`secrets.env.example`。

典型步骤：

```sh
GOOS=linux GOARCH=arm64 go build -o simlink-gateway ./cmd/simlink-gateway   # 按目标机器选 arch
scp -r simlink-gateway deploy/gateway target:/tmp/sg/
# 在目标机器上
sudo /tmp/sg/gateway/install.sh -b /tmp/sg/simlink-gateway --udev
sudoedit /etc/simlink-gateway/config.json /etc/simlink-gateway/secrets.env
sudo systemctl enable --now simlink-gateway
sudo -u simlink simlink-gateway pair -config /etc/simlink-gateway/config.json
journalctl -u simlink-gateway -f
```

`SIGTERM` 时网关依次：停止接新请求、断开 edge，挂断进行中的通话并写好记录，停核心服务，发完队列里的推送，关模块，关数据库。

## 排障

- `simlink-gateway status`：模块是否在线、VoLTE 是否注册、信号；edge 连上了几条（`edge.connected`）、是否走了备用出口；当前通话。
- `simlink-gateway run -config … -check`：只校验配置。
- edge 连不上：网关日志里有 `edge connected` / 失败原因（地址里的密钥已抹掉）；edge 侧确认两把密钥的 SHA-256 和 home、手机用的那两把对得上。
- 推送：`/admin/pushes`（管理 socket）列出最近的结果和 APNs 的 `reason`，含义见 `mock-gateway/README.md` 的表。
- 模块本身：**先停掉网关**（模块端口是独占打开的），再用 `modemtool`：

  ```sh
  sudo systemctl stop simlink-gateway
  M="sudo -u simlink modemtool --at /dev/ec20/at --pcm /dev/ec20/pcm"
  $M status          # 驻网、VoLTE、信号、短信存储
  $M watch           # 实时看事件（来电、短信、状态）
  $M sms-list        # 模块里存着的短信段（只显示元数据）
  ```

  `modemtool call` / `answer` 会真的打出或接听电话，只在需要验证音频时手动用。端口找不到时看 udev 规则是否生效：`ls -l /dev/ec20/`、`udevadm info /dev/ttyUSB2`。
