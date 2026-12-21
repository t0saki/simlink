#!/usr/bin/env bash
# 联调：真的 Go 网关（模拟模块）+ 真的中转（edge），对着它们跑 SimlinkKit 的 Swift 客户端代码。
#
# 做的事：
#   1. 把 simlink-edge、simlink-gateway 编到临时目录；
#   2. 挑空闲端口（不会用 8800），起 edge（不开 TLS，只听回环）和网关（模拟模块、回声、APNs dry-run、
#      局域网监听加 -dev-admin），等它们就绪；
#   3. 用 "simlink-gateway pair" 拿一条经 edge 的密封配对链接和一条局域网明文链接，导出成环境变量；
#   4. 跑 Swift 的联调用例（Interop*），再拿局域网地址当 SIMLINK_MOCK_URL 跑原有的 MockGatewayIntegration；
#   5. 不管成败都停掉两个进程，打印日志位置。
#
# 用法：
#   scripts/interop.sh [--keep] [--print-links] [--no-tests] [--no-mock-suite]
#                      [--filter REGEX] [--scratch-path DIR] [--time-scale X]
#
#   --keep           跑完（或 --no-tests 时立刻）不停进程，打印地址和环境变量后等 Ctrl-C，方便手动用模拟器连
#   --print-links    打印配对链接（默认不打：链接一次有效，也算凭据）
#   --no-tests       只起服务，不跑 Swift 测试（通常配合 --keep）
#   --no-mock-suite  不跑原有的 MockGatewayIntegration
#   --filter REGEX   swift test --filter 的值，默认 "Interop"
#   --scratch-path   swift 的构建目录（默认包里的 .build）
#   --time-scale X   模拟模块的脚本延迟倍率，默认 0.25（振铃约 0.4 秒、接通约 1 秒；回声延迟固定 1 秒）
#
# 测试用到的环境变量（脚本导出，测试里缺了就跳过）：
#   SIMLINK_INTEROP_SEALED_LINK  经 edge 的密封配对链接（一次有效）
#   SIMLINK_INTEROP_LAN_LINK     局域网明文配对链接（一次有效）
#   SIMLINK_INTEROP_ADMIN_URL    网关局域网监听的根地址（带 -dev-admin 的 /admin/* 控制接口）
#   SIMLINK_INTEROP_CTL          控制脚本：`$SIMLINK_INTEROP_CTL restart-gateway` 重启网关（同一数据目录），
#                                `status` 打印管理 socket 上的 /admin/status
#   SIMLINK_MOCK_URL             只在跑 MockGatewayIntegration 时设置，等于 SIMLINK_INTEROP_ADMIN_URL
#
# 只依赖 go、swift、python3。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SELF="$ROOT/scripts/interop.sh"

# ---------------------------------------------------------------------------
# 控制子命令：测试经 $SIMLINK_INTEROP_CTL 调进来。
#   interop.sh --ctl WORKDIR restart-gateway | stop-gateway | start-gateway | status
# ---------------------------------------------------------------------------

log() { printf '[interop] %s\n' "$*" >&2; }

# wait_gateway WORKDIR：等管理 socket 回答、edge 两条连接都连上、局域网监听能连。
wait_gateway() {
    local work="$1" deadline=$((SECONDS + 30))
    # shellcheck disable=SC1091
    source "$work/env.sh"
    while ((SECONDS < deadline)); do
        local pid
        pid="$(cat "$work/gateway.pid" 2>/dev/null || true)"
        if [[ -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; then
            log "网关进程已退出，日志：$work/gateway.log"
            tail -n 40 "$work/gateway.log" >&2 || true
            return 1
        fi
        local st
        if st="$("$BIN/simlink-gateway" status -socket "$SOCK" 2>/dev/null)" &&
            python3 -c 'import json,sys; s=json.load(sys.stdin); sys.exit(0 if (s.get("edge") or {}).get("connected",0)>=2 else 1)' <<<"$st" &&
            python3 - "$LAN_ADDR" <<'PY'
import socket, sys
host, port = sys.argv[1].rsplit(":", 1)
socket.create_connection((host, int(port)), timeout=1).close()
PY
        then
            return 0
        fi
        sleep 0.1
    done
    log "网关 30 秒内没有就绪，日志：$work/gateway.log"
    tail -n 40 "$work/gateway.log" >&2 || true
    return 1
}

start_gateway() {
    local work="$1"
    # shellcheck disable=SC1091
    source "$work/env.sh"
    # 密钥走环境变量，和部署时一样不写进配置文件。
    SIMLINK_EDGE_PHONE_URL="$PHONE_URL" SIMLINK_EDGE_HOME_URL="$HOME_URL" \
        nohup "$BIN/simlink-gateway" run -config "$work/gateway.json" -dev-admin \
        </dev/null >>"$work/gateway.log" 2>&1 &
    echo $! >"$work/gateway.pid"
}

stop_pid_file() {
    local file="$1" pid
    pid="$(cat "$file" 2>/dev/null || true)"
    [[ -n "$pid" ]] || return 0
    if kill -0 "$pid" 2>/dev/null; then
        kill -TERM "$pid" 2>/dev/null || true
        for _ in $(seq 1 150); do
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.1
        done
        if kill -0 "$pid" 2>/dev/null; then
            log "进程 $pid 15 秒内没退出，强制结束"
            kill -KILL "$pid" 2>/dev/null || true
        fi
    fi
    rm -f "$file"
}

if [[ "${1:-}" == "--ctl" ]]; then
    work="${2:?--ctl 需要工作目录}"
    cmd="${3:?--ctl 需要命令}"
    case "$cmd" in
    restart-gateway)
        echo "--- restart $(date '+%H:%M:%S') ---" >>"$work/gateway.log"
        stop_pid_file "$work/gateway.pid"
        start_gateway "$work"
        wait_gateway "$work"
        ;;
    stop-gateway)
        stop_pid_file "$work/gateway.pid"
        ;;
    start-gateway)
        start_gateway "$work"
        wait_gateway "$work"
        ;;
    status)
        # shellcheck disable=SC1091
        source "$work/env.sh"
        "$BIN/simlink-gateway" status -socket "$SOCK"
        ;;
    *)
        log "不认识的命令：$cmd（restart-gateway、stop-gateway、start-gateway、status）"
        exit 2
        ;;
    esac
    exit 0
fi

# ---------------------------------------------------------------------------
# 主流程
# ---------------------------------------------------------------------------

KEEP=0
PRINT_LINKS=0
RUN_TESTS=1
RUN_MOCK_SUITE=1
FILTER="Interop"
SCRATCH=""
TIME_SCALE="0.25"

while (($#)); do
    case "$1" in
    --keep) KEEP=1 ;;
    --print-links) PRINT_LINKS=1 ;;
    --no-tests) RUN_TESTS=0 ;;
    --no-mock-suite) RUN_MOCK_SUITE=0 ;;
    --filter) FILTER="${2:?}"; shift ;;
    --scratch-path) SCRATCH="${2:?}"; shift ;;
    --time-scale) TIME_SCALE="${2:?}"; shift ;;
    -h | --help)
        sed -n '2,32p' "$SELF" | sed 's/^# \{0,1\}//'
        exit 0
        ;;
    *)
        log "不认识的参数：$1"
        exit 2
        ;;
    esac
    shift
done

for tool in go swift python3; do
    command -v "$tool" >/dev/null || { log "找不到 $tool"; exit 2; }
done

# 短路径：管理 socket 的路径有约 100 字节的上限。
WORK="$(mktemp -d "${TMPDIR:-/tmp}/simlink-interop.XXXXXX")"
WORK="$(cd "$WORK" && pwd -P)"
BIN="$WORK/bin"
mkdir -p "$BIN" "$WORK/data"

cleanup() {
    local status=$?
    stop_pid_file "$WORK/gateway.pid"
    stop_pid_file "$WORK/edge.pid"
    log "日志：$WORK/gateway.log、$WORK/edge.log（工作目录 $WORK 保留，可以手动删）"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

log "编译 simlink-edge、simlink-gateway → $BIN"
(cd "$ROOT/gateway" && go build -o "$BIN/simlink-gateway" ./cmd/simlink-gateway && go build -o "$BIN/simlink-edge" ./cmd/simlink-edge)

# 空闲端口：让系统分配，避开 8800（那里可能挂着接了真手机的 mock）。
free_port() {
    python3 - <<'PY'
import socket
while True:
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    if port != 8800:
        print(port)
        break
PY
}
EDGE_PORT="$(free_port)"
LAN_PORT="$(free_port)"
while [[ "$LAN_PORT" == "$EDGE_PORT" ]]; do LAN_PORT="$(free_port)"; done
EDGE_ADDR="127.0.0.1:$EDGE_PORT"
LAN_ADDR="127.0.0.1:$LAN_PORT"

secret() { python3 -c 'import secrets; print(secrets.token_urlsafe(32))'; }
sha256() { python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest())' "$1"; }
PHONE_SECRET="$(secret)"
HOME_SECRET="$(secret)"

cat >"$WORK/edge.json" <<EOF
{
  "listen": "tcp:$EDGE_ADDR",
  "tls": "off",
  "phone_secret_sha256": "$(sha256 "$PHONE_SECRET")",
  "home_secret_sha256": "$(sha256 "$HOME_SECRET")",
  "rate_per_minute": 100000,
  "max_streams_per_source": 64,
  "log_level": "debug"
}
EOF

cat >"$WORK/gateway.json" <<EOF
{
  "data_dir": "$WORK/data",
  "admin_socket": "$WORK/admin.sock",
  "modem": {"kind": "sim", "sim": {"echo": true, "time_scale": $TIME_SCALE}},
  "edge": {"conns": 2},
  "lan": {"enabled": true, "listen": "$LAN_ADDR"},
  "apns": {"dry_run": true, "bundle_id": "com.example.simlink"},
  "log_level": "debug"
}
EOF

# 控制子命令要用到的东西。
cat >"$WORK/env.sh" <<EOF
BIN='$BIN'
SOCK='$WORK/admin.sock'
LAN_ADDR='$LAN_ADDR'
PHONE_URL='http://$EDGE_ADDR/a/$PHONE_SECRET'
HOME_URL='ws://$EDGE_ADDR/a/$HOME_SECRET/h'
EOF
chmod 600 "$WORK/env.sh" "$WORK/edge.json" "$WORK/gateway.json"

cat >"$WORK/ctl" <<EOF
#!/usr/bin/env bash
exec '$SELF' --ctl '$WORK' "\$@"
EOF
chmod 700 "$WORK/ctl"

log "启动 edge（$EDGE_ADDR，不开 TLS）"
nohup "$BIN/simlink-edge" -config "$WORK/edge.json" </dev/null >>"$WORK/edge.log" 2>&1 &
echo $! >"$WORK/edge.pid"
for _ in $(seq 1 150); do
    python3 - "$EDGE_ADDR" <<'PY' 2>/dev/null && break
import socket, sys
host, port = sys.argv[1].rsplit(":", 1)
socket.create_connection((host, int(port)), timeout=1).close()
PY
    kill -0 "$(cat "$WORK/edge.pid")" 2>/dev/null || { log "edge 退出了"; tail -n 40 "$WORK/edge.log" >&2; exit 1; }
    sleep 0.1
done

log "启动网关（模拟模块，回声，time_scale $TIME_SCALE，局域网 $LAN_ADDR + -dev-admin）"
start_gateway "$WORK"
wait_gateway "$WORK"

pair_link() {
    # PATH 里去掉 qrencode：只要链接本身。
    PATH=/usr/bin:/bin "$BIN/simlink-gateway" pair -socket "$WORK/admin.sock" -no-qr "$@" 2>/dev/null | head -n 1
}
SEALED_LINK="$(pair_link)"
LAN_LINK="$(pair_link -lan)"
[[ "$SEALED_LINK" == simlink://pair\?*\&k=* ]] || { log "密封配对链接不对：$SEALED_LINK"; exit 1; }
[[ "$LAN_LINK" == simlink://pair\?* && "$LAN_LINK" != *\&k=* ]] || { log "局域网配对链接不对"; exit 1; }

export SIMLINK_INTEROP_SEALED_LINK="$SEALED_LINK"
export SIMLINK_INTEROP_LAN_LINK="$LAN_LINK"
export SIMLINK_INTEROP_ADMIN_URL="http://$LAN_ADDR"
export SIMLINK_INTEROP_CTL="$WORK/ctl"

log "就绪：edge http://$EDGE_ADDR，网关局域网 http://$LAN_ADDR"
if ((PRINT_LINKS)); then
    printf 'SIMLINK_INTEROP_SEALED_LINK=%s\n' "$SEALED_LINK"
    printf 'SIMLINK_INTEROP_LAN_LINK=%s\n' "$LAN_LINK"
fi

STATUS=0
if ((RUN_TESTS)); then
    SWIFT_ARGS=()
    [[ -n "$SCRATCH" ]] && SWIFT_ARGS+=(--scratch-path "$SCRATCH")
    cd "$ROOT/ios/Packages/SimlinkKit"
    log "swift test --filter '$FILTER'"
    # pipefail：swift 失败时整条管道失败，tee 不会吃掉退出码。
    if ! swift test "${SWIFT_ARGS[@]}" --filter "$FILTER" 2>&1 | tee "$WORK/swift-interop.log"; then
        STATUS=1
    fi
    if ((RUN_MOCK_SUITE)); then
        log "原有的 MockGatewayIntegration，对着网关的局域网监听"
        if ! SIMLINK_MOCK_URL="$SIMLINK_INTEROP_ADMIN_URL" \
            swift test "${SWIFT_ARGS[@]}" --skip-build --filter MockGatewayIntegration 2>&1 | tee "$WORK/swift-mock-suite.log"; then
            STATUS=1
        fi
    fi
    log "Swift 输出：$WORK/swift-interop.log$( ((RUN_MOCK_SUITE)) && echo "、$WORK/swift-mock-suite.log")"
fi

if ((KEEP)); then
    log "--keep：服务继续运行，Ctrl-C 结束。手动用时："
    printf '  export SIMLINK_INTEROP_ADMIN_URL=%s\n' "$SIMLINK_INTEROP_ADMIN_URL"
    printf '  export SIMLINK_INTEROP_CTL=%s\n' "$SIMLINK_INTEROP_CTL"
    printf '  curl -X POST %s/admin/pair            # 新的密封链接；?mode=lan 是局域网明文链接\n' "$SIMLINK_INTEROP_ADMIN_URL"
    # sleep 放后台再 wait：bash 在前台子进程结束前不处理信号，这样 Ctrl-C / TERM 立刻触发清理。
    while true; do
        sleep 3600 &
        wait $! || true
    done
fi

exit "$STATUS"
