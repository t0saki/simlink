#!/usr/bin/env python3
"""SIM 网关小服务的 mock。

单文件、只用标准库（Python 3.9+）、状态全在内存里，重启即重置。
只模拟 HTTPS 接口这一侧；SIP 一侧用 /mock/sip/* 的假信令通道代替。
推送：给了 --apns-* 四个参数时经 APNs 真发（借系统的 curl 和 openssl），
否则只记录（GET /admin/pushes 可查）。

除 /admin/* 和 /mock/* 外，这里的行为就是真实服务端要实现的样子，
正式的接口文档见仓库根目录 docs/api.md。
"""

import argparse
import base64
import copy
import hashlib
import hmac
import json
import os
import queue
import re
import secrets
import select
import socket
import subprocess
import sys
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

MIN = 60 * 1000
SMS_MAX_CHARS = 1000
# 与 app 的 SimlinkCore EmergencyNumbers、docs/api.md 6.3 保持一致
EMERGENCY = {"110", "119", "120", "122", "12110", "12395", "12119",
             "999", "995", "112", "911"}
HOUR = 60 * MIN
DAY = 24 * HOUR
# 推送的占位文案只给 loc-key，由手机按自己的语言在 app 的 Localizable 里查（docs/api.md 5.2、5.3）
SMS_ALERT = {"title-loc-key": "PUSH_SMS_TITLE", "loc-key": "PUSH_SMS_BODY"}
MISSED_CALL_ALERT = {"title-loc-key": "PUSH_MISSED_CALL_TITLE", "loc-key": "PUSH_MISSED_CALL_BODY"}


def now_ms():
    return int(time.time() * 1000)


def log(*parts):
    print(time.strftime("%H:%M:%S"), *parts, flush=True)


HIDDEN_ALIASES = {"anonymous", "unknown", "private", "restricted", "unavailable", "withheld"}


# 全角数字、加号、括号、横线、空格 → 半角（粘贴来的号码常是全角），与 app 的 PeerInput 一致
_FULLWIDTH = {0xFF0B: "+", 0xFF08: "(", 0xFF09: ")", 0xFF0D: "-", 0x3000: " "}
_FULLWIDTH.update({0xFF10 + i: str(i) for i in range(10)})


def fold_width(s):
    return (s or "").translate(_FULLWIDTH)


def normalize_peer(raw):
    """号码规范化（docs/api.md 1.3）：手机、固话转 E.164；短号、通道号、字母发件人原样；隐藏号码为空串。"""
    s = (raw or "").strip()
    if s.lower() in HIDDEN_ALIASES:
        return ""
    compact = re.sub(r"[\s\-().]", "", fold_width(s))
    if not re.fullmatch(r"\+?\d+", compact, re.ASCII):
        return s  # 字母发件人
    if compact.startswith("0086"):
        compact = "+86" + compact[4:]
    elif re.fullmatch(r"00[1-9]\d{2,}", compact):
        compact = "+" + compact[2:]  # 国际冠字 00 + 非 86 国家码
    if compact.startswith("+"):
        # +86 后面多写的长途冠字 0（+86 (0)10 …、+86 0138…）
        if re.match(r"\+860[1-9]", compact):
            compact = "+86" + compact[4:]
        return compact
    if re.fullmatch(r"1[3-9]\d{9}", compact):
        return "+86" + compact
    if re.fullmatch(r"0[1-9]\d{8,10}", compact):
        return "+86" + compact[1:]
    return compact


VALID_RECIPIENT = re.compile(r"\+[1-9]\d{3,14}|\d{3,20}", re.ASCII)


# 区号 + 110/119/120/122：两位区号是 10、2x，三位的以 3–9 开头
_AREA_EMERGENCY = re.compile(r"(10|2\d|[3-9]\d\d)(110|119|120|122)", re.ASCII)


def is_emergency(number):
    """docs/api.md 6.3：折半角、去分隔符、去 +86/0086 后整串命中表；
    或 0 + 区号 + 110/119/120/122；或 +86 后直接跟区号 + 这四个号。"""
    n = re.sub(r"[\s\-().\u00a0\u3000]", "", fold_width(number))
    had_cc = False
    if n.startswith("+86"):
        n, had_cc = n[3:], True
    elif n.startswith("0086"):
        n, had_cc = n[4:], True
    if n in EMERGENCY:
        return True
    if n.startswith("0") and _AREA_EMERGENCY.fullmatch(n[1:]):
        return True
    return had_cc and bool(_AREA_EMERGENCY.fullmatch(n))


class ApiError(Exception):
    def __init__(self, status, code, message, extra=None):
        super().__init__(message)
        self.status = status
        self.code = code
        self.message = message
        self.extra = extra or {}


# ---------- APNs（docs/api.md 第 5 节） ----------

APNS_HOSTS = {"sandbox": "https://api.sandbox.push.apple.com", "production": "https://api.push.apple.com"}
# APNs 要求 provider token 不超过 1 小时、也不能频繁换（20 分钟内换会 TooManyProviderTokenUpdates）
APNS_TOKEN_REUSE_S = 50 * 60
APNS_TOKEN_MIN_AGE_S = 20 * 60
# 这两种结果说明 token 已作废，继续用只会一直失败
APNS_DEAD_TOKEN = {"BadDeviceToken", "Unregistered"}
HEX_TOKEN = re.compile(r"[0-9a-f]{16,200}", re.ASCII)
BUNDLE_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9.\-]{0,150}", re.ASCII)


def b64url(raw):
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()


def mask(token):
    """日志里的 token 只留前后各 4 位。"""
    t = token or ""
    return t[:4] + "…" + t[-4:] if len(t) > 8 else "…"


def mask_number(peer):
    """日志里不出现完整号码。"""
    return peer[:3] + "…" + peer[-2:] if len(peer) > 5 else ("…" if peer else "")


def der_to_raw_signature(der):
    """openssl 给的 ECDSA 签名是 DER（SEQUENCE{INTEGER r, INTEGER s}），JWS 的 ES256 要的是 r‖s 各 32 字节。"""
    def length(i):
        n = der[i]
        if n < 0x80:
            return n, i + 1
        k = n & 0x7F
        return int.from_bytes(der[i + 1:i + 1 + k], "big"), i + 1 + k

    if not der or der[0] != 0x30:
        raise ValueError("不是 DER SEQUENCE")
    _, i = length(1)
    out = b""
    for _ in range(2):
        if der[i] != 0x02:
            raise ValueError("不是 DER INTEGER")
        n, i = length(i + 1)
        v = der[i:i + n].lstrip(b"\x00")  # 正数最高位为 1 时 DER 会补一个 0x00
        i += n
        if len(v) > 32:
            raise ValueError("整数超过 32 字节")
        out += v.rjust(32, b"\x00")
    return out


def curl_quote(s):
    """curl 配置文件里的带引号参数：只需转义反斜杠和双引号（负载用 ensure_ascii，不含换行）。"""
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


class ApnsSetupError(Exception):
    pass


class Apns:
    """经 APNs 发推送。标准库没有 HTTP/2 客户端，借系统 curl --http2 发；JWT（ES256）借系统 openssl 签。

    JWT 和请求头只经 stdin 交给 curl（--config -），不出现在进程参数里，也从不打印。
    mode：off（只记录）、dry-run（打印将要发出的请求，不连 Apple）、live。
    """

    hosts = APNS_HOSTS  # 测试里换成本地地址

    def __init__(self, key_path=None, key_id=None, team_id=None, topic=None, env=None, dry_run=False,
                 openssl="openssl", curl="curl", clock=time.time):
        self.key_path, self.key_id, self.team_id, self.topic = key_path, key_id, team_id, topic
        self.env = env
        self.openssl, self.curl, self.clock = openssl, curl, clock
        self.missing = [n for n, v in (("--apns-key", key_path), ("--apns-key-id", key_id),
                                       ("--apns-team-id", team_id), ("--apns-topic", topic)) if not v]
        self.mode = "off" if self.missing else ("dry-run" if dry_run else "live")
        self._lock = threading.Lock()
        self._jwt = None
        self._jwt_at = 0.0
        self.signed = 0  # 签过几次，测试用来确认 token 被复用

    @property
    def enabled(self):
        return self.mode != "off"

    def check(self):
        """启动时签一次，密钥不对立刻报错，而不是等第一通来电才发现。"""
        if not os.path.isfile(self.key_path):
            raise ApnsSetupError("读不到 --apns-key 指定的文件")
        self.jwt()

    # ---------- provider token ----------

    def _sign(self):
        header = {"alg": "ES256", "kid": self.key_id}
        claims = {"iss": self.team_id, "iat": int(self.clock())}
        signing_input = "%s.%s" % (b64url(json.dumps(header, separators=(",", ":")).encode()),
                                   b64url(json.dumps(claims, separators=(",", ":")).encode()))
        try:
            p = subprocess.run([self.openssl, "dgst", "-sha256", "-sign", self.key_path],
                               input=signing_input.encode(), capture_output=True, timeout=10)
        except (OSError, subprocess.TimeoutExpired):
            raise ApnsSetupError("调用 openssl 失败")
        if p.returncode != 0:
            raise ApnsSetupError("openssl 签名失败：--apns-key 应是 App Store Connect 下载的 .p8（P-256 私钥）")
        try:
            sig = der_to_raw_signature(p.stdout)
        except (ValueError, IndexError):
            raise ApnsSetupError("openssl 输出的签名格式不对：--apns-key 应是 P-256 私钥")
        self.signed += 1
        return signing_input + "." + b64url(sig)

    def jwt(self):
        with self._lock:
            if self._jwt is None or self.clock() - self._jwt_at >= APNS_TOKEN_REUSE_S:
                self._jwt = self._sign()
                self._jwt_at = self.clock()
            return self._jwt

    def token_expired(self):
        """APNs 说 ExpiredProviderToken：够 20 分钟才换（再早换会被拒），否则多半是本机时钟不准。"""
        with self._lock:
            if self._jwt is not None and self.clock() - self._jwt_at >= APNS_TOKEN_MIN_AGE_S:
                self._jwt = None

    def jwt_summary(self):
        """dry-run 给测试看的 JWT 结构（不含签名本身）。"""
        parts = self.jwt().split(".")

        def dec(s):
            return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))
        return {"segments": len(parts), "header": json.loads(dec(parts[0])),
                "claims": json.loads(dec(parts[1])), "signature_bytes": len(dec(parts[2]))}

    # ---------- 请求 ----------

    def request(self, kind, token, env, topic, payload, collapse_id=None):
        """kind 为 voip 或 alert。返回将要发出的请求（不含 authorization）。"""
        if kind == "voip":
            headers = {
                "apns-push-type": "voip",
                "apns-topic": topic + ".voip",
                "apns-priority": "10",
                # 0 = 只投递一次、不在 APNs 排队：来电过了就没意义，晚到的反而会让 iOS 闪一下来电
                "apns-expiration": "0",
            }
        else:
            headers = {
                "apns-push-type": "alert",
                "apns-topic": topic,
                "apns-priority": "10",
                # 手机离线时 APNs 留一天，回到网络后还能看到
                "apns-expiration": str(int(self.clock()) + 86400),
            }
        if collapse_id:
            headers["apns-collapse-id"] = collapse_id
        return {"url": "%s/3/device/%s" % (self.hosts[env], token), "headers": headers, "payload": payload}

    def curl_config(self, req, jwt):
        lines = ["url = " + curl_quote(req["url"]), "http2", "silent", "show-error",
                 "connect-timeout = 5", "max-time = 10", "request = POST",
                 "header = " + curl_quote("authorization: bearer " + jwt),
                 "header = " + curl_quote("content-type: application/json")]
        lines += ["header = " + curl_quote("%s: %s" % kv) for kv in req["headers"].items()]
        lines.append("data-binary = " + curl_quote(json.dumps(req["payload"], separators=(",", ":"))))
        lines.append("write-out = " + curl_quote("\\n%{http_code} %header{apns-unique-id}"))
        return "\n".join(lines) + "\n"

    def send(self, req):
        """同步发一条，返回 {status, http, reason, apns_unique_id}；调用方放在后台线程里。"""
        if self.mode == "dry-run":
            return {"status": "dry-run", "http": None, "reason": None}
        try:
            jwt = self.jwt()
        except ApnsSetupError as e:
            return {"status": "error", "http": None, "reason": str(e)}
        try:
            # -q 必须是第一个参数：不读用户的 ~/.curlrc（里面的 fail、trace、proxy 会改结果或把 JWT 写出去）
            p = subprocess.run([self.curl, "-q", "--config", "-"], input=self.curl_config(req, jwt).encode(),
                               capture_output=True, timeout=15)
        except (OSError, subprocess.TimeoutExpired):
            return {"status": "error", "http": None, "reason": "curl 没有按时返回"}
        out = p.stdout.decode("utf-8", "replace")
        body, _, tail = out.rpartition("\n")
        code, _, unique_id = tail.partition(" ")
        if p.returncode != 0 or not code.isdigit() or code == "000":
            # curl 的报错里不会有 token（token 只在 URL 路径里，curl 报错只带主机名），保险起见再遮一遍
            err = p.stderr.decode("utf-8", "replace").strip().splitlines()
            reason = (err[-1] if err else "curl 退出码 %d" % p.returncode).replace(req["url"], "<url>")
            return {"status": "error", "http": None, "reason": reason}
        reason = None
        if body.strip():
            try:
                reason = json.loads(body).get("reason")
            except (ValueError, AttributeError):
                reason = body.strip()[:100]
        if reason == "ExpiredProviderToken":
            self.token_expired()
        return {"status": "sent" if code == "200" else "rejected", "http": int(code), "reason": reason,
                "apns_unique_id": unique_id.strip() or None}


# ---------- 推送正文加密：AES-256-GCM（docs/api.md 5.4） ----------
#
# 仅供 mock，不要用于生产。标准库没有 AES-GCM，mock 又不引入第三方依赖，所以照 FIPS-197（AES）和
# NIST SP 800-38D（GCM）写了一个纯 Python 版：慢（一条推送几十毫秒）、不防时序侧信道。
# 真实服务端请用成熟的库（如 Python 的 cryptography，见 5.4 的参考写法）。
# test_mock_gateway.py 用 NIST 公开的向量和 app 共用的固定向量验证它。

def _xtime(a):
    """GF(2^8) 里乘 x（AES 的多项式 x^8 + x^4 + x^3 + x + 1）。"""
    a <<= 1
    return (a ^ 0x11B) if a & 0x100 else a


def _make_sbox():
    """按定义生成 S 盒：GF(2^8) 求逆再做仿射变换（省得抄一张 256 项的表）。"""
    sbox = [0x63] * 256
    p = q = 1
    while True:
        # p 遍历 3 的幂（乘 3），q 同步除以 3，于是 q 始终是 p 的乘法逆元
        p = p ^ ((p << 1) & 0xFF) ^ (0x1B if p & 0x80 else 0)
        q ^= q << 1
        q ^= q << 2
        q ^= q << 4
        q &= 0xFF
        if q & 0x80:
            q ^= 0x09
        x = q
        for s in (1, 2, 3, 4):
            x ^= ((q << s) | (q >> (8 - s))) & 0xFF
        sbox[p] = x ^ 0x63
        if p == 1:
            return sbox


_SBOX = _make_sbox()


def _aes256_round_keys(key):
    """AES-256 密钥扩展：60 个字，分成 15 个 16 字节的轮密钥。"""
    words = [list(key[i:i + 4]) for i in range(0, 32, 4)]
    rcon = 1
    for i in range(8, 60):
        t = list(words[i - 1])
        if i % 8 == 0:
            t = [_SBOX[b] for b in t[1:] + t[:1]]
            t[0] ^= rcon
            rcon = _xtime(rcon)
        elif i % 8 == 4:
            t = [_SBOX[b] for b in t]
        words.append([a ^ b for a, b in zip(words[i - 8], t)])
    return [sum(words[r * 4:r * 4 + 4], []) for r in range(15)]


def _aes_encrypt_block(round_keys, block):
    """加密一个 16 字节块。状态按列存：第 i 字节是第 i % 4 行、第 i // 4 列。"""
    s = [b ^ k for b, k in zip(block, round_keys[0])]
    for rnd in range(1, 15):
        s = [_SBOX[b] for b in s]
        s = [s[(i + 4 * (i % 4)) % 16] for i in range(16)]  # ShiftRows：第 r 行左移 r 格
        if rnd != 14:  # 最后一轮没有 MixColumns
            mixed = []
            for c in range(0, 16, 4):
                a = s[c:c + 4]
                x = a[0] ^ a[1] ^ a[2] ^ a[3]
                mixed += [a[j] ^ x ^ _xtime(a[j] ^ a[(j + 1) % 4]) for j in range(4)]
            s = mixed
        s = [b ^ k for b, k in zip(s, round_keys[rnd])]
    return bytes(s)


def _gf128_mul(x, y):
    """GHASH 的乘法（SP 800-38D 算法 1），块按大端整数表示。"""
    z, v = 0, y
    for i in range(127, -1, -1):
        if (x >> i) & 1:
            z ^= v
        v = (v >> 1) ^ (0xE1 << 120) if v & 1 else v >> 1
    return z


class AesGcm:
    """AES-256-GCM，96 位 nonce、128 位 tag。仅供 mock（见本节开头）。"""

    def __init__(self, key):
        if len(key) != 32:
            raise ValueError("AES-256 的密钥必须是 32 字节")
        self._rk = _aes256_round_keys(key)
        self._h = int.from_bytes(_aes_encrypt_block(self._rk, bytes(16)), "big")

    def _ctr(self, nonce, data):
        """GCTR，从 inc32(J0) 开始（J0 = nonce ‖ 0x00000001）。"""
        out = bytearray()
        for n, i in enumerate(range(0, len(data), 16)):
            ks = _aes_encrypt_block(self._rk, nonce + ((n + 2) & 0xFFFFFFFF).to_bytes(4, "big"))
            out += bytes(a ^ b for a, b in zip(data[i:i + 16], ks))
        return bytes(out)

    def _tag(self, nonce, aad, ct):
        y = 0
        for part in (aad, ct):
            for i in range(0, len(part), 16):
                y = _gf128_mul(y ^ int.from_bytes(part[i:i + 16].ljust(16, b"\x00"), "big"), self._h)
        y = _gf128_mul(y ^ ((len(aad) * 8) << 64 | len(ct) * 8), self._h)
        return (y ^ int.from_bytes(_aes_encrypt_block(self._rk, nonce + b"\x00\x00\x00\x01"), "big")).to_bytes(16, "big")

    def encrypt(self, nonce, plaintext, aad=b""):
        """返回 ciphertext ‖ tag（和 cryptography 的 AESGCM.encrypt 一样）。"""
        if len(nonce) != 12:
            raise ValueError("nonce 必须是 12 字节")
        ct = self._ctr(nonce, plaintext)
        return ct + self._tag(nonce, aad, ct)

    def decrypt(self, nonce, data, aad=b""):
        if len(nonce) != 12 or len(data) < 16:
            raise ValueError("nonce 或密文长度不对")
        ct, tag = data[:-16], data[-16:]
        if not hmac.compare_digest(self._tag(nonce, aad, ct), tag):
            raise ValueError("tag 校验失败")
        return self._ctr(nonce, ct)


# 整个推送负载（按发给 APNs 的紧凑 JSON 计）不能超过 4 KB（docs/api.md 5.2）
PUSH_MAX_BYTES = 4096


def push_plaintext_bytes(plain):
    """明文 JSON 的 UTF-8 字节（5.4：ensure_ascii=False）。"""
    return json.dumps(plain, ensure_ascii=False).encode("utf-8")


def encrypt_push(push_key, plain, nonce=None):
    """按 5.4 加密推送明文：base64(nonce ‖ ciphertext ‖ tag)。push_key 是配对时下发的 base64 串。"""
    nonce = nonce or secrets.token_bytes(12)
    sealed = AesGcm(base64.b64decode(push_key)).encrypt(nonce, push_plaintext_bytes(plain))
    return base64.b64encode(nonce + sealed).decode()


def decrypt_push(push_key, enc):
    raw = base64.b64decode(enc)
    return json.loads(AesGcm(base64.b64decode(push_key)).decrypt(raw[:12], raw[12:]).decode("utf-8"))


def push_size(payload, plain, thread_id):
    """加密后整条负载的字节数。enc 的长度只取决于明文长度，不用真的加密。"""
    sample = copy.deepcopy(payload)
    if thread_id:
        sample["aps"]["thread-id"] = "0" * 16
    sample["enc"] = "A" * (4 * ((12 + len(push_plaintext_bytes(plain)) + 16 + 2) // 3))
    return len(json.dumps(sample, separators=(",", ":")).encode())


def fit_push_plaintext(payload, plain, thread_id):
    """负载超过 4 KB 时按码位截断 body 并加 truncated: true（5.2），取放得下的最长前缀。"""
    if push_size(payload, plain, thread_id) <= PUSH_MAX_BYTES:
        return plain
    body = plain["body"]
    lo, hi = 0, len(body)
    while lo < hi:
        mid = (lo + hi + 1) // 2
        if push_size(payload, dict(plain, body=body[:mid], truncated=True), thread_id) <= PUSH_MAX_BYTES:
            lo = mid
        else:
            hi = mid - 1
    return dict(plain, body=body[:lo], truncated=True)


class Store:
    def __init__(self, cfg, apns=None):
        self.cfg = cfg
        self.apns = apns or Apns()
        self.lock = threading.RLock()
        self.push_settled = threading.Condition(self.lock)  # 有推送拿到发送结果时通知（/admin/pushes?settle=1 在等）
        self.devices = {}  # token -> device
        self.subs = {}  # SSE 订阅者的队列 -> 设备 id（假 SIP 的 INVITE 只发给对应设备的连接）
        self.reset()

    # ---------- 基础 ----------

    def reset(self):
        with self.lock:
            # 每次启动 / 重置换一个 epoch，写进同步游标。重置后 seq 从 0 重新涨，
            # 没有 epoch 的话旧游标可能又"有效"了，客户端会静默漏掉一段事件。
            self.epoch = secrets.token_hex(4)
            self.seq = 0
            self.events = []
            self.messages = {}
            self.calls = {}
            # call_id -> {"invites": {device_id: 收到 INVITE 的事件流连接}, "owner": device_id}，不进通话记录
            self.call_meta = {}
            self.pushes = []
            self.push_payloads = {}  # 推送 id -> {device_id: 实际发给这台设备的负载}，不进 /admin/pushes
            self.push_seq = 0
            self.modem = {
                "online": True,
                "operator": "CHINA MOBILE",
                "rat": "LTE",
                "signal_bars": 4,
                "ims_registered": True,
                "in_call": False,
            }
            # 模块读出来的 SIM 信息和短信存储计数；POST /admin/modem {"unreadable": true} 置成 null
            self.sim = {"number": "+8613700001111", "operator": "中国移动"}
            self.sms_storage = {"used": 2, "total": 50}
            self._seed()

    def emit(self, etype, data):
        with self.lock:
            self.seq += 1
            self.events.append({"seq": self.seq, "type": etype, "data": dict(data)})
            self.broadcast("sync", {"seq": self.seq})

    def broadcast(self, name, data):
        """向所有事件流连接推一条 SSE 事件。"""
        with self.lock:
            for q in list(self.subs):
                q.put((name, dict(data)))

    def badge(self):
        unread = sum(1 for m in self.messages.values() if m["direction"] == "in" and not m["read"])
        missed = sum(1 for c in self.calls.values() if c["result"] == "missed" and not c["seen"])
        return unread + missed

    def push(self, kind, payload, peer=None, collapse_id=None, secret=None):
        """记录一条推送；配了 APNs 时给每台上报过对应 token 的设备各发一条（后台线程，不阻塞请求线程）。

        kind：voip 发往 voip_token，alert 发往 apns_token（docs/api.md 第 5 节）。
        peer 只用来给每台设备算 thread-id（不能放明文号码）。
        secret 是要加密的明文（5.2 / 5.3），用每台设备自己的 push_key 加密成 enc；超过 4 KB 时先截断正文。
        记录里的 payload 是不带 thread-id、enc 的模板，不含明文。返回 (记录, 发送线程)。
        """
        field = "voip_token" if kind == "voip" else "apns_token"
        per_device = kind == "alert" and (peer is not None or secret is not None)
        if secret is not None:
            secret = fit_push_plaintext(payload, secret, thread_id=peer is not None)
        jobs = []
        with self.lock:
            self.push_seq += 1
            entry = {"id": self.push_seq, "ts": now_ms(), "kind": kind, "payload": payload,
                     "apns": self.apns.mode, "deliveries": []}
            device_payloads = {}
            for dev in self.devices.values():
                p = payload
                if per_device:
                    p = copy.deepcopy(payload)
                    if peer is not None:
                        key = base64.b64decode(dev["push_key"])
                        p["aps"]["thread-id"] = hmac.new(key, peer.encode(), hashlib.sha256).hexdigest()[:16]
                    if secret is not None:
                        p["enc"] = encrypt_push(dev["push_key"], secret)
                # 没配 APNs、没上报 token 的设备也留一份，调试接口（GET /admin/pushes/<id>/payload）导出给 simctl push 用
                device_payloads[dev["device_id"]] = p
                info = dev["info"]
                token = info.get(field)
                d = {"device_id": dev["device_id"]}
                entry["deliveries"].append(d)
                if not isinstance(token, str) or not token:
                    d.update(status="skipped", reason="设备没上报 %s" % field)
                    continue
                d["token"] = mask(token)
                if not HEX_TOKEN.fullmatch(token):
                    d.update(status="skipped", reason="%s 不是小写十六进制" % field)
                    continue
                if not self.apns.enabled:
                    d.update(status="off", reason="未配置 APNs，只记录")
                    continue
                env = self.apns.env or info.get("push_env")
                if env not in APNS_HOSTS:
                    env = "sandbox"  # 设备没报时按开发包算：Debug 包的 token 只在 sandbox 有效
                bundle = info.get("bundle_id")
                topic = bundle if isinstance(bundle, str) and BUNDLE_ID.fullmatch(bundle) else self.apns.topic
                req = self.apns.request(kind, token, env, topic, p, collapse_id)
                d.update(env=env, topic=req["headers"]["apns-topic"], status="pending")
                jobs.append((d, dev, field, token, req))
            self.pushes.append(entry)
            del self.pushes[:-200]
            self.push_payloads[entry["id"]] = device_payloads
            for old in [i for i in self.push_payloads if i <= entry["id"] - 200]:
                del self.push_payloads[old]
        skipped = sum(1 for d in entry["deliveries"] if d["status"] == "skipped")
        what = " ".join(filter(None, (payload.get("type"), payload.get("call_id") or payload.get("id"))))
        log("[push:%s] %s：%d 台设备待发%s%s" % (
            kind, what, len(jobs), "，%d 台跳过（没有 %s）" % (skipped, field) if skipped else "",
            "" if self.apns.enabled else "（未配置 APNs，只记录）"))
        threads = []
        for job in jobs:
            t = threading.Thread(target=self._deliver, args=(kind,) + job, daemon=True)
            t.start()
            threads.append(t)
        return entry, threads

    def _deliver(self, kind, d, dev, field, token, req):
        if self.apns.mode == "dry-run":
            shown = dict(req["headers"], authorization="bearer <JWT 已隐藏>")
            payload = dict(req["payload"])
            if "from" in payload:
                payload["from"] = mask_number(payload["from"])
            log("[apns dry-run] POST %s %s %s" % (req["url"].replace(token, mask(token)),
                                                 json.dumps(shown, ensure_ascii=False),
                                                 json.dumps(payload, ensure_ascii=False)))
            result = {"status": "dry-run", "http": None, "reason": None,
                      "request": {"url": req["url"].replace(token, mask(token)),
                                  "headers": shown, "payload": req["payload"]}}
            try:
                result["jwt"] = self.apns.jwt_summary()
            except ApnsSetupError as e:
                result.update(status="error", reason=str(e))
            if token.endswith("dead"):
                # dry-run 里模拟 APNs 说 token 已失效，好测清理逻辑
                result.update(status="rejected", http=410, reason="Unregistered")
        else:
            result = self.apns.send(req)
        removed = False
        with self.lock:
            d.update(result)
            if (result.get("http") == 410 or result.get("reason") in APNS_DEAD_TOKEN) and dev["info"].get(field) == token:
                del dev["info"][field]
                d["token_removed"] = removed = True
            self.push_settled.notify_all()
        log("[apns] %s %s %s %s -> %s%s%s" % (
            kind, dev["device_id"], mask(token), d["env"], result.get("http") or result["status"],
            " " + result["reason"] if result.get("reason") else "",
            "（token 已作废，已从设备记录里清掉）" if removed else ""))

    def after(self, seconds, fn, *args):
        t = threading.Timer(seconds, fn, args)
        t.daemon = True
        t.start()

    # ---------- 短信 ----------

    def _put_message(self, m):
        self.messages[m["id"]] = m
        self.emit("message.upsert", m)

    def inbound_sms(self, peer, body, ts=None, read=False, notify=True):
        peer = normalize_peer(peer)
        with self.lock:
            m = {
                "id": "m_" + secrets.token_hex(8),
                "peer": peer,
                "direction": "in",
                "body": body,
                "ts": ts or now_ms(),
                "status": "received",
                "error": None,
                "read": read,
                "client_id": None,
            }
            self._put_message(m)
            if notify:
                # alert 里只放占位文案，发件人和正文加密在 enc 里，不经 Apple 明文传（docs/api.md 5.2）。
                self.push("alert", {
                    "aps": {
                        "alert": dict(SMS_ALERT),
                        "mutable-content": 1,
                        "sound": "default",
                        "badge": self.badge(),
                    },
                    "v": 1, "type": "sms", "id": m["id"],
                }, peer=peer, secret={"title": peer, "body": body, "peer": peer, "id": m["id"], "ts": m["ts"]})
            return m

    def send_sms(self, to, body, client_id):
        to = normalize_peer(to)
        with self.lock:
            if client_id:
                for m in self.messages.values():
                    if m["client_id"] == client_id:
                        return m, False
            # 合法收件号码见 docs/api.md 3.4：+国家码号码，或 3–20 位纯数字（手机、短号、通道号）
            if not VALID_RECIPIENT.fullmatch(to):
                raise ApiError(400, "bad_request", "号码不合法")
            # len() 按 Unicode 码位计数，与 app 一致（docs/api.md 2.5）
            if len(body) > SMS_MAX_CHARS:
                raise ApiError(400, "too_long", "短信超过 %d 字" % SMS_MAX_CHARS)
            if not self.modem["online"]:
                raise ApiError(503, "modem_offline", "模块不在线")
            m = {
                "id": "m_" + secrets.token_hex(8),
                "peer": to,
                "direction": "out",
                "body": body,
                "ts": now_ms(),
                "status": "queued",
                "error": None,
                "read": True,
                "client_id": client_id,
            }
            self._put_message(m)
        fail = to.endswith("0000") or "#fail" in body
        self.after(1.0, self._advance, m["id"], "sending", None)
        if fail:
            self.after(3.0, self._advance, m["id"], "failed", "运营商拒绝发送（mock 模拟的失败）")
        else:
            self.after(3.0, self._advance, m["id"], "sent", None)
            if to in ("10086", "+8610086"):
                self.after(5.0, self.inbound_sms, to,
                           "【中国移动】尊敬的客户，您当前话费余额 38.60 元，套餐内剩余流量 12.3GB。")
        return m, True

    def _advance(self, mid, status, error):
        with self.lock:
            m = self.messages.get(mid)
            if not m:
                return
            m["status"] = status
            m["error"] = error
            self.emit("message.upsert", m)

    def read_thread(self, peer, up_to_ts):
        with self.lock:
            for m in self.messages.values():
                if m["peer"] == peer and m["direction"] == "in" and m["ts"] <= up_to_ts:
                    m["read"] = True
            self.emit("thread.read", {"peer": peer, "up_to_ts": up_to_ts})

    def delete_message(self, mid):
        with self.lock:
            if self.messages.pop(mid, None) is not None:  # 不存在也算成功（幂等）
                self.emit("message.delete", {"id": mid})

    def delete_thread(self, peer, up_to_ts):
        """只删 ts <= up_to_ts 的：离线删除晚到时不能连带删掉之后的新消息。"""
        with self.lock:
            for mid in [k for k, m in self.messages.items() if m["peer"] == peer and m["ts"] <= up_to_ts]:
                del self.messages[mid]
            self.emit("thread.delete", {"peer": peer, "up_to_ts": up_to_ts})

    # ---------- 通话 ----------

    def _put_call(self, c, live=False):
        """存一条通话记录并进变更流；live=True 时（来电产生、接通、结束）再向事件流发 call 事件。"""
        self.calls[c["id"]] = c
        self.emit("call.upsert", c)
        if live:
            self.broadcast("call", c)

    def sip(self, etype, cid, result=None):
        """假 SIP 信令（仅 mock）：真实环境里这些由 Asterisk 经 SIP 发给 app。"""
        self.broadcast("mock.sip", {"type": etype, "call_id": cid, "result": result})
        log("[sip] -> app %s %s%s" % (etype, cid, " (%s)" % result if result else ""))

    def _set_in_call(self, value):
        """模块通话状态变化时推一条 status 事件（docs/api.md：模块状态变化都推），app 的"通话"一行才会跟着变。"""
        if self.modem["in_call"] != value:
            self.modem["in_call"] = value
            self.broadcast("status", {"modem": dict(self.modem)})

    def incoming_call(self, peer, ring_seconds):
        peer = normalize_peer(peer)
        with self.lock:
            if self.modem["in_call"]:
                raise ApiError(409, "busy", "模块正在通话中")
            c = {
                "id": str(uuid.uuid4()),
                "peer": peer,
                "direction": "in",
                "start_ts": now_ms(),
                "answer_ts": None,
                "end_ts": None,
                "result": None,
                "seen": False,
            }
            self._set_in_call(True)
            self.call_meta[c["id"]] = {"invites": {}}
            self._put_call(c, live=True)
            self.push("voip", {"v": 1, "type": "call", "call_id": c["id"], "from": peer, "ts": c["start_ts"]},
                      collapse_id=c["id"])
        self.after(ring_seconds, self._ring_timeout, c["id"])
        return c

    def _ring_timeout(self, cid):
        with self.lock:
            c = self.calls.get(cid)
            if c and c["result"] is None and c["answer_ts"] is None:
                self.end_call(cid, "missed", remote=True)

    def get_call(self, cid):
        c = self.calls.get(cid.lower())
        if not c:
            raise ApiError(404, "not_found", "通话不存在")
        return c

    def call_ready(self, cid, device_id):
        with self.lock:
            c = self.get_call(cid)
            if c["result"] is None:
                invites = self.call_meta.setdefault(c["id"], {}).setdefault("invites", {})
                sent = invites.get(device_id)
                # 重复 ready 不重复呼叫，除非上次的 INVITE 已经送不到（那条连接断了：app 被杀后重启、掉线），
                # 相当于 Asterisk 呼叫该设备失败后、设备重新注册再 ready（docs/api.md 6.1 要点 3）。
                if sent is None or (sent and not any(q in self.subs for q in sent)):
                    invites[device_id] = set()  # 空集合：已安排，还没送到任何连接
                    log("[call] 设备已就绪 %s：真实服务端此时让 Asterisk 发 INVITE（带 X-Simlink-Call-ID）" % c["id"])
                    self.after(0.5, self._invite, c["id"], device_id)
                return {"state": "ringing"}
            return {"state": "ended", "result": c["result"]}

    def _invite(self, cid, device_id, queues=None):
        """把假 INVITE 发给这台设备现有的事件流连接；一条都没有时等它连上（见 stream）。"""
        with self.lock:
            c = self.calls.get(cid)
            if not (c and c["result"] is None and c["answer_ts"] is None):
                return
            targets = queues or [q for q, dev in self.subs.items() if dev == device_id]
            for q in targets:
                q.put(("mock.sip", {"type": "invite", "call_id": cid, "result": None}))
            self.call_meta[cid]["invites"][device_id] = set(targets)
        if targets:
            log("[sip] -> app invite %s" % cid)

    def pending_invites(self, device_id):
        """这台设备已 ready、INVITE 还没送到任何连接的来电。"""
        with self.lock:
            return [cid for cid, meta in self.call_meta.items()
                    if meta.get("invites", {}).get(device_id) == set()]

    def answer_call(self, cid):
        with self.lock:
            c = self.get_call(cid)
            if c["result"] is not None:
                raise ApiError(409, "call_ended", "通话已结束", {"call": c})
            if c["answer_ts"] is None:
                c["answer_ts"] = now_ms()
                self._put_call(c, live=True)
            return c

    def end_call(self, cid, result=None, remote=False):
        """结束通话。remote=True 表示是对方/网络一侧结束的，要额外发一条 mock.sip ended。"""
        with self.lock:
            c = self.get_call(cid)
            if c["result"] is not None:
                raise ApiError(409, "call_ended", "通话已结束", {"call": c})
            c["end_ts"] = now_ms()
            c["result"] = result or ("answered" if c["answer_ts"] else "missed")
            self._set_in_call(False)
            self._put_call(c, live=True)
            if remote:
                self.sip("ended", c["id"], c["result"])
            if c["result"] == "missed":
                self.push("alert", {
                    "aps": {
                        "alert": dict(MISSED_CALL_ALERT),
                        "mutable-content": 1,
                        "sound": "default",
                        "badge": self.badge(),
                    },
                    "v": 1, "type": "call_missed", "call_id": c["id"],
                }, secret={"title": "未接来电", "body": c["peer"], "peer": c["peer"], "id": c["id"],
                           "ts": c["start_ts"]})
            return c

    def reject_call(self, cid):
        """app 在 SIP 建立前拒接。已结束的通话幂等成功。"""
        with self.lock:
            c = self.get_call(cid)
            if c["result"] is None:
                self.end_call(cid, "rejected")

    def hangup_call(self, cid, device_id):
        """app 找不到自己的 SIP 会话时的兜底挂断（任何阶段）。不存在或已结束都幂等成功。
        通话在另一台仍配对的设备上时 403，免得一台设备的对账挂掉另一台正在打的电话。"""
        with self.lock:
            c = self.calls.get(cid.lower())
            if c is None or c["result"] is not None:
                return
            owner = self.call_meta.get(c["id"], {}).get("owner")
            if owner and owner != device_id and any(d["device_id"] == owner for d in self.devices.values()):
                raise ApiError(403, "not_owner", "这通电话在另一台设备上")
            if c["answer_ts"] is not None:
                result = "answered"
            else:
                result = "cancelled" if c["direction"] == "out" else "missed"
            # remote=True：持有 SIP 会话的一方（如果还在）也要收到结束信令。
            self.end_call(c["id"], result, remote=True)
        log("[call] 网关挂断 %s -> %s" % (c["id"], result))

    def set_owner(self, cid, device_id):
        """记下这通电话由哪台设备持有（去电发起方 / 来电接听方）。真实服务端从 Asterisk 的 endpoint 得知。"""
        with self.lock:
            self.call_meta.setdefault(cid.lower(), {})["owner"] = device_id

    def calls_seen(self, up_to_ts):
        with self.lock:
            for c in self.calls.values():
                if c["result"] == "missed" and not c["seen"] and c["start_ts"] <= up_to_ts:
                    c["seen"] = True
                    self.emit("call.upsert", c)

    # ---------- 假 SIP 通道（仅 mock） ----------

    def sip_dial(self, to, cid):
        cid = cid.lower()
        with self.lock:
            old = self.calls.get(cid)
            if old is not None:
                if old["direction"] != "out":
                    raise ApiError(409, "conflict", "call_id 已被占用")
                return old, False  # 客户端重试：幂等返回同一条
            # 是否拒绝紧急号码由服务端配置决定（--block-emergency），app 不依赖它。
            if self.cfg["block_emergency"] and is_emergency(to):
                raise ApiError(403, "emergency_blocked", "紧急号码不能经网关拨出，请用系统电话")
            to = normalize_peer(to)
            if not self.modem["online"] or not self.modem["ims_registered"]:
                raise ApiError(503, "modem_offline", "模块不在线或 VoLTE 未注册")
            if self.modem["in_call"]:
                raise ApiError(409, "busy", "模块正在通话中")
            c = {
                "id": cid,
                "peer": to,
                "direction": "out",
                "start_ts": now_ms(),
                "answer_ts": None,
                "end_ts": None,
                "result": None,
                "seen": True,
            }
            self._set_in_call(True)
            self.call_meta[cid] = {}
            self._put_call(c, live=True)
        log("[sip] app -> INVITE %s" % cid)
        self.after(1.5, self._out_ringing, cid)
        if to.endswith("0000"):
            self.after(2.0, self._out_end, cid, "busy")
        elif to.endswith("0001"):
            self.after(45.0, self._out_end, cid, "failed")
        else:
            self.after(4.0, self._out_answered, cid)
        return c, True

    def _out_ringing(self, cid):
        with self.lock:
            c = self.calls.get(cid)
            if c and c["result"] is None and c["answer_ts"] is None:
                self.sip("ringing", cid)

    def _out_answered(self, cid):
        with self.lock:
            c = self.calls.get(cid)
            if c and c["result"] is None and c["answer_ts"] is None:
                c["answer_ts"] = now_ms()
                self._put_call(c, live=True)
                self.sip("answered", cid)

    def _out_end(self, cid, result):
        with self.lock:
            c = self.calls.get(cid)
            if c and c["result"] is None:
                self.end_call(cid, result, remote=True)

    def sip_answer(self, cid):
        with self.lock:
            c = self.get_call(cid)
            if c["direction"] != "in":
                raise ApiError(409, "conflict", "只能接听来电")
            self.answer_call(cid)
        log("[sip] app -> 200 OK %s" % c["id"])

    def sip_hangup(self, cid):
        with self.lock:
            c = self.get_call(cid)
            if c["result"] is not None:
                return  # 幂等
            if c["answer_ts"] is not None:
                result = "answered"
            else:
                result = "cancelled" if c["direction"] == "out" else "rejected"
            self.end_call(cid, result)
        log("[sip] app -> %s %s" % ("BYE" if result == "answered" else "CANCEL/486", c["id"]))

    # ---------- 同步 ----------

    def sync(self, since, limit):
        """since 是 "0"（从头）或上次返回的 "<epoch>:<seq>"。认不出、epoch 不符、seq 超前一律 410。"""
        with self.lock:
            if since == "0":
                start = 0
            else:
                epoch, sep, seq = since.rpartition(":")
                if not sep or epoch != self.epoch or not seq.isdigit() or int(seq) > self.seq:
                    raise ApiError(410, "cursor_expired", "游标已失效，请从 0 重新同步")
                start = int(seq)
            batch = [e for e in self.events if e["seq"] > start][:limit]
            nxt = batch[-1]["seq"] if batch else start
            return {"events": batch, "next": "%s:%d" % (self.epoch, nxt), "has_more": nxt < self.seq}

    # ---------- 种子数据 ----------

    def _seed(self):
        t = now_ms()

        def sms(peer, direction, body, ago, read=True, status=None):
            self._put_message({
                "id": "m_" + secrets.token_hex(8),
                "peer": peer,
                "direction": direction,
                "body": body,
                "ts": t - ago,
                "status": status or ("received" if direction == "in" else "sent"),
                "error": "号码无法接通" if status == "failed" else None,
                "read": read if direction == "in" else True,
                "client_id": None,
            })

        def call(peer, direction, result, ago, dur=0, seen=True):
            start = t - ago
            self._put_call({
                "id": str(uuid.uuid4()),
                "peer": peer,
                "direction": direction,
                "start_ts": start,
                "answer_ts": start + 8000 if result == "answered" else None,
                "end_ts": start + 8000 + dur * 1000 if result == "answered" else start + 25000,
                "result": result,
                "seen": seen,
            })

        mom, friend, courier = "+8613800138000", "+8613912345678", "+8615600001234"

        sms(mom, "in", "到新加坡那边还习惯吗？", 6 * DAY)
        sms(mom, "out", "挺好的，这两天一直下雨，不算热。", 6 * DAY - 5 * MIN)
        sms(mom, "in", "家里宽带师傅说周三上午来换光猫，我在家等他。你那台小机器要不要先关掉？", 2 * DAY)
        sms(mom, "out", "不用关，换完重新插上电就行。", 2 * DAY - 3 * MIN)
        sms(mom, "in", "好👌", 2 * DAY - 2 * MIN)

        sms(friend, "in", "周末回来吗？老地方吃个饭", 3 * DAY)
        sms(friend, "out", "这周回不去，下个月初吧", 3 * DAY - 20 * MIN)
        sms(friend, "out", "到时候提前跟你说", 3 * DAY - 19 * MIN, status="failed")

        sms("95588", "in", "【工商银行】您尾号8888的借记卡12月18日21:03支出（消费）128.50元，余额10,234.56元。", 2 * DAY + 3 * HOUR)
        sms("95588", "in", "【工商银行】验证码 482913，您正在登录手机银行，5分钟内有效。请勿向任何人泄露。", 40 * MIN, read=False)

        sms("10086", "in",
            "【中国移动】尊敬的客户，您好！您本月套餐使用情况如下：国内通用流量已使用5.21GB，剩余14.79GB；"
            "国内通话已使用36分钟，剩余164分钟；短信已使用12条。以上数据统计截至12月19日24时，可能存在延迟，"
            "具体以月结账单为准。如需查询更多信息，请登录中国移动APP，或回复“CXLL”查询流量、回复“CXYE”查询余额。"
            "感谢您的使用，祝您生活愉快！", 1 * DAY)

        sms("106575001234567", "in", "【菜鸟驿站】您的包裹已到小区北门驿站，取件码 3-2-1047，请于今日21:00前领取。", 5 * HOUR, read=False)
        sms("1069070069", "in", "【支付宝】验证码 7391，用于身份验证，请勿泄露。", 4 * DAY)
        sms("Apple", "in", "Your Apple Account code is: 640271. Don't share it with anyone.", 9 * DAY)
        sms(courier, "in", "你好，顺丰快递，门口没人，东西放门卫了。", 1 * DAY + 2 * HOUR)

        call(mom, "in", "answered", 5 * DAY, dur=754)
        call(friend, "out", "answered", 3 * DAY + HOUR, dur=96)
        call(courier, "in", "missed", 1 * DAY + 2 * HOUR + 3 * MIN)
        call("+862158881234", "in", "missed", 3 * HOUR, seen=False)
        call("10086", "out", "answered", 2 * DAY, dur=41)
        call(friend, "out", "cancelled", 6 * HOUR)
        call("", "in", "rejected", 8 * DAY)


ROUTES = []


def route(method, pattern, auth=True):
    def deco(fn):
        ROUTES.append((method, re.compile("^" + pattern + "$"), auth, fn))
        return fn
    return deco


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    store = None  # type: Store

    def log_message(self, fmt, *args):
        pass

    # ---------- 收发 ----------

    def _body(self):
        n = int(self.headers.get("Content-Length") or 0)
        if not n:
            return {}
        try:
            data = json.loads(self.rfile.read(n).decode("utf-8"))
        except ValueError:
            raise ApiError(400, "bad_json", "请求体不是合法的 JSON")
        if not isinstance(data, dict):
            raise ApiError(400, "bad_json", "请求体应为 JSON 对象")
        return data

    def _send(self, status, obj=None):
        raw = b"" if obj is None else json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        if obj is not None:
            self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def _device(self):
        h = self.headers.get("Authorization") or ""
        token = h[7:] if h.startswith("Bearer ") else ""
        dev = self.store.devices.get(token)
        if not dev:
            raise ApiError(401, "unauthorized", "token 无效或已撤销")
        return dev

    def _dispatch(self, method):
        url = urlparse(self.path)
        # keep_blank_values：隐藏号码会话的 peer 是空串，DELETE /v1/threads?peer=&… 要能收到
        self.query = {k: v[0] for k, v in parse_qs(url.query, keep_blank_values=True).items()}
        status = 500
        latency = self.store.cfg.get("latency_ms", 0)
        if latency and (url.path.startswith("/v1/") or url.path.startswith("/mock/")):
            time.sleep(latency / 1000.0)
        try:
            for m, rx, auth, fn in ROUTES:
                mt = rx.match(url.path)
                if m == method and mt:
                    self.device = self._device() if auth else None
                    self.body = self._body() if method in ("POST", "PUT") else {}
                    result = fn(self, *mt.groups())
                    if result == "stream":
                        return
                    status = 204 if result is None else 200
                    if isinstance(result, tuple):
                        status, result = result
                    self._send(status, result)
                    return
            raise ApiError(404, "not_found", "没有这个接口")
        except ApiError as e:
            status = e.status
            err = {"error": dict({"code": e.code, "message": e.message}, **e.extra)}
            self._send(e.status, err)
        finally:
            if url.path != "/v1/stream":
                log("%s %s -> %s" % (method, url.path, status))

    def do_GET(self):
        self._dispatch("GET")

    def do_POST(self):
        self._dispatch("POST")

    def do_PUT(self):
        self._dispatch("PUT")

    def do_DELETE(self):
        self._dispatch("DELETE")

    def need(self, key, kind=str):
        v = self.body.get(key)
        if not isinstance(v, kind) or (kind is str and not v):
            raise ApiError(400, "bad_request", "缺少字段或类型不对：%s" % key)
        return v


# ---------- 面向 app 的接口 ----------

@route("POST", "/v1/pair", auth=False)
def pair(h):
    s = h.store
    if h.need("code") != s.cfg["pair_code"]:
        raise ApiError(400, "bad_code", "配对码无效或已过期")
    token = secrets.token_urlsafe(32)
    dev = {
        "device_id": "d_" + secrets.token_hex(6),
        "name": h.body.get("device_name") or "",
        "push_key": base64.b64encode(secrets.token_bytes(32)).decode(),
        "info": {},
    }
    with s.lock:
        s.devices[token] = dev
    log("[pair] 新设备 %s（%s）" % (dev["device_id"], dev["name"]))
    return {"device_id": dev["device_id"], "token": token, "push_key": dev["push_key"]}


@route("PUT", "/v1/device")
def put_device(h):
    # 按字段合并：app 启动时只报 name/app_version，推送 token 以后单独报，不能互相覆盖
    h.device["info"].update(h.body)
    if isinstance(h.body.get("name"), str) and h.body["name"]:
        h.device["name"] = h.body["name"]
    shown = {k: (mask(v) if k.endswith("_token") and isinstance(v, str) else v) for k, v in h.body.items()}
    log("[device] %s 上报 %s" % (h.device["device_id"], json.dumps(shown, ensure_ascii=False)))
    for k in ("apns_token", "voip_token"):
        v = h.body.get(k)
        if v is not None and not (isinstance(v, str) and HEX_TOKEN.fullmatch(v)):
            # 只提示不拒收；发推送时会跳过这个 token
            log("[device] %s 的 %s 不是小写十六进制，发推送时会跳过" % (h.device["device_id"], k))
    return None


@route("DELETE", "/v1/device")
def delete_device(h):
    s = h.store
    with s.lock:
        for token, dev in list(s.devices.items()):
            if dev is h.device:
                del s.devices[token]
    return None


@route("GET", "/v1/config")
def get_config(h):
    c = h.store.cfg
    with h.store.lock:
        sim = dict(h.store.sim)
    return {
        "sim": sim,
        "sip": {
            "host": c["sip_host"],
            "port": c["sip_port"],
            "transport": "tls",
            "domain": c["sip_host"],
            "username": "ios-" + h.device["device_id"][2:],
            "password": "mock-sip-password",
            "srtp": "sdes",
            "codecs": ["opus", "PCMA", "PCMU"],
            "register_expires": 120,
        },
        "limits": {"sms_max_chars": SMS_MAX_CHARS},
        "features": {"stream": True, "delivery_report": False},
    }


@route("GET", "/v1/status")
def get_status(h):
    s = h.store
    with s.lock:
        return {
            "modem": dict(s.modem),
            "sms_storage": dict(s.sms_storage),
            "server_ts": now_ms(),
            "version": "mock-0.1",
        }


@route("GET", "/v1/sync")
def get_sync(h):
    try:
        limit = max(1, min(500, int(h.query.get("limit", "200"))))
    except ValueError:
        raise ApiError(400, "bad_request", "limit 不是数字")
    return h.store.sync(h.query.get("since", "0"), limit)


@route("POST", "/v1/messages")
def post_message(h):
    m, created = h.store.send_sms(h.need("to"), h.need("body"), h.body.get("client_id"))
    return (201 if created else 200), dict(m)


@route("DELETE", "/v1/messages/([^/]+)")
def delete_message(h, mid):
    h.store.delete_message(mid)
    return None


@route("POST", "/v1/threads/read")
def read_thread(h):
    peer = h.body.get("peer")
    if not isinstance(peer, str):  # 空串合法：隐藏号码会话
        raise ApiError(400, "bad_request", "缺少字段或类型不对：peer")
    h.store.read_thread(peer, h.need("up_to_ts", int))
    return None


@route("DELETE", "/v1/threads")
def delete_thread(h):
    for key in ("peer", "up_to_ts"):
        if key not in h.query:
            raise ApiError(400, "bad_request", "缺少参数：%s" % key)
    try:
        up_to_ts = int(h.query["up_to_ts"])
    except ValueError:
        raise ApiError(400, "bad_request", "up_to_ts 不是数字")
    h.store.delete_thread(h.query["peer"], up_to_ts)
    return None


@route("POST", "/v1/calls/seen")
def calls_seen(h):
    h.store.calls_seen(h.need("up_to_ts", int))
    return None


@route("GET", "/v1/calls/([^/]+)")
def get_call(h, cid):
    with h.store.lock:
        return dict(h.store.get_call(cid))


@route("POST", "/v1/calls/([^/]+)/ready")
def call_ready(h, cid):
    return h.store.call_ready(cid, h.device["device_id"])


@route("POST", "/v1/calls/([^/]+)/reject")
def call_reject(h, cid):
    h.store.reject_call(cid)
    return None


@route("POST", "/v1/calls/([^/]+)/hangup")
def call_hangup(h, cid):
    h.store.hangup_call(cid, h.device["device_id"])
    return None


def peer_closed(sock):
    """对端是否已经关闭连接（可读且读到 EOF）。事件流的客户端不会再发数据，可读就意味着关了或出错了。"""
    try:
        readable, _, _ = select.select([sock], [], [], 0)
        return bool(readable) and sock.recv(1, socket.MSG_PEEK) == b""
    except OSError:
        return True


@route("GET", "/v1/stream")
def stream(h):
    s = h.store
    q = queue.Queue()
    with s.lock:
        s.subs[q] = h.device["device_id"]
    h.close_connection = True
    h.send_response(200)
    h.send_header("Content-Type", "text/event-stream")
    h.send_header("Cache-Control", "no-cache")
    h.send_header("Connection", "close")
    h.end_headers()
    try:
        h.wfile.write(b": connected\n\n")
        h.wfile.flush()
        for cid in s.pending_invites(h.device["device_id"]):
            s._invite(cid, h.device["device_id"], [q])
        last_write = time.monotonic()
        while True:
            try:
                name, data = q.get(timeout=1)
                h.wfile.write(("event: %s\ndata: %s\n\n" % (name, json.dumps(data, ensure_ascii=False))).encode())
            except queue.Empty:
                # 每秒看一眼对端是否已关闭（app 被杀时系统会关掉连接），尽快摘掉这条订阅：
                # 假 SIP 靠它判断上次的 INVITE 还送不送得到（见 call_ready）。
                if peer_closed(h.connection):
                    break
                if time.monotonic() - last_write < 15:
                    continue
                h.wfile.write(b": keepalive\n\n")
            h.wfile.flush()
            last_write = time.monotonic()
    except (BrokenPipeError, ConnectionResetError, OSError):
        pass
    finally:
        with s.lock:
            s.subs.pop(q, None)
    return "stream"


# ---------- 假 SIP 通道（仅 mock，真实服务端没有；代表 SIP 一侧，需要认证） ----------

@route("POST", "/mock/sip/dial")
def sip_dial(h):
    c, created = h.store.sip_dial(h.need("to"), h.need("call_id"))
    if created:
        h.store.set_owner(c["id"], h.device["device_id"])
    return (201 if created else 200), dict(c)


@route("POST", "/mock/sip/calls/([^/]+)/answer")
def sip_answer(h, cid):
    h.store.sip_answer(cid)
    h.store.set_owner(cid, h.device["device_id"])
    return None


@route("POST", "/mock/sip/calls/([^/]+)/hangup")
def sip_hangup(h, cid):
    h.store.sip_hangup(cid)
    return None


@route("POST", "/mock/sip/calls/([^/]+)/dtmf")
def sip_dtmf(h, cid):
    digits = h.need("digits")
    h.store.get_call(cid)
    log("[sip] app -> DTMF %s %s" % (cid.lower(), digits))
    return None


# ---------- 管理接口（不需要认证，用来制造事件） ----------

@route("GET", "/admin/pair", auth=False)
def admin_pair(h):
    return {"link": h.store.cfg["pair_link"], "code": h.store.cfg["pair_code"]}


@route("POST", "/admin/sms", auth=False)
def admin_sms(h):
    return dict(h.store.inbound_sms(h.need("from"), h.need("body")))


@route("POST", "/admin/call", auth=False)
def admin_call(h):
    ring = h.body.get("ring_seconds", 30)
    return dict(h.store.incoming_call(h.body.get("from", ""), float(ring)))


@route("POST", "/admin/calls/([^/]+)/answer", auth=False)
def admin_answer(h, cid):
    return dict(h.store.answer_call(cid))


@route("POST", "/admin/calls/([^/]+)/end", auth=False)
def admin_end(h, cid):
    """对方挂断（或运营商侧结束）。"""
    return dict(h.store.end_call(cid, h.body.get("result"), remote=True))


@route("POST", "/admin/modem", auth=False)
def admin_modem(h):
    s = h.store
    with s.lock:
        for k in ("online", "ims_registered", "signal_bars", "operator", "rat"):
            if k in h.body:
                s.modem[k] = h.body[k]
        # unreadable=true：模拟模块读不到的字段（null），测 app 的容错；false 恢复默认值
        if "unreadable" in h.body:
            unreadable = bool(h.body["unreadable"])
            defaults = {"operator": "CHINA MOBILE", "rat": "LTE", "signal_bars": 4}
            for k, v in defaults.items():
                s.modem[k] = None if unreadable else v
            s.sim = {"number": None, "operator": None} if unreadable else {"number": "+8613700001111", "operator": "中国移动"}
            s.sms_storage = {"used": None, "total": None} if unreadable else {"used": 2, "total": 50}
        snap = dict(s.modem)
        s.broadcast("status", {"modem": snap})
    return snap


@route("GET", "/admin/pushes", auth=False)
def admin_pushes(h):
    """?settle=1：等正在发的推送都有了结果（最多 15 秒）再返回，测试不用自己轮询。"""
    s = h.store
    with s.lock:
        if h.query.get("settle") == "1":
            s.push_settled.wait_for(
                lambda: all(d["status"] != "pending" for e in s.pushes for d in e["deliveries"]), timeout=15)
        return {"apns": s.apns.mode, "pushes": copy.deepcopy(s.pushes)}


@route("GET", "/admin/pushes/([0-9]+)/payload", auth=False)
def admin_push_payload(h, push_id):
    """调试用：某条推送实际发给某台设备的完整负载（带这台设备的 thread-id 和 enc），
    可以直接交给 `xcrun simctl push` 在模拟器上触发通知服务扩展。

    ?device_id= 缺省时取最近配对的那台。负载里只有密文，不含明文正文和号码。
    """
    s = h.store
    with s.lock:
        payloads = s.push_payloads.get(int(push_id))
        if payloads is None:
            raise ApiError(404, "not_found", "没有这条推送（或已滚出最近 200 条）")
        device_id = h.query.get("device_id")
        if not device_id:
            recent = [d["device_id"] for d in s.devices.values() if d["device_id"] in payloads]
            if not recent:
                raise ApiError(404, "not_found", "这条推送没有发给任何仍配对的设备")
            device_id = recent[-1]
        if device_id not in payloads:
            raise ApiError(404, "not_found", "这条推送没有发给这台设备")
        return copy.deepcopy(payloads[device_id])


@route("POST", "/admin/push-test", auth=False)
def admin_push_test(h):
    """给每台已配对设备各发一条测试推送，等发送结果一起返回，用来排查 APNs 配置。

    VoIP 测试推送带一个不存在的 call_id：app 会报一通来电（系统来电界面闪一下），ready 得到 404 后立刻结束。
    """
    kinds = h.body.get("kinds", ["voip", "alert"])
    if not isinstance(kinds, list) or not kinds or not set(kinds) <= {"voip", "alert"}:
        raise ApiError(400, "bad_request", "kinds 只能是 voip、alert 的组合")
    s = h.store
    entries, threads = [], []
    if "voip" in kinds:
        cid = str(uuid.uuid4())
        e, t = s.push("voip", {"v": 1, "type": "call", "call_id": cid, "from": "", "ts": now_ms()}, collapse_id=cid)
        entries.append(e)
        threads += t
    if "alert" in kinds:
        e, t = s.push("alert", {"aps": {"alert": {"title": "Simlink 推送测试", "body": "看到这条说明普通推送通了"},
                                        "sound": "default"},
                                "v": 1, "type": "test"})
        entries.append(e)
        threads += t
    deadline = time.monotonic() + 20
    for t in threads:
        t.join(max(0, deadline - time.monotonic()))
    with s.lock:
        return {"apns": s.apns.mode, "pushes": copy.deepcopy(entries)}


@route("POST", "/admin/reset", auth=False)
def admin_reset(h):
    h.store.reset()
    return None


def main():
    ap = argparse.ArgumentParser(description="SIM 网关小服务的 mock")
    ap.add_argument("--host", default="0.0.0.0")
    ap.add_argument("--port", type=int, default=8787)
    ap.add_argument("--public-url", help="app 访问这个 mock 用的地址，写进配对链接；默认 http://127.0.0.1:<port>")
    ap.add_argument("--pair-code", default="mock-pair-code", help="配对码（mock 里可重复使用）")
    ap.add_argument("--sip-host", default="sip.example.com", help="/v1/config 里返回的 SIP 地址")
    ap.add_argument("--sip-port", type=int, default=12840)
    ap.add_argument("--latency-ms", type=int, default=0, help="给每个 /v1 和 /mock 请求加的延迟，模拟跨境链路")
    ap.add_argument("--block-emergency", action="store_true",
                    help="拒绝经网关拨紧急号码（去电返回 403 emergency_blocked）；默认不拒绝")
    g = ap.add_argument_group("APNs（四个都给了才真发推送，否则只记录）")
    g.add_argument("--apns-key", metavar="P8", help="APNs 认证密钥 AuthKey_<KEYID>.p8 的路径（放仓库外）")
    g.add_argument("--apns-key-id", metavar="ID", help="这把密钥的 Key ID")
    g.add_argument("--apns-team-id", metavar="ID", help="开发者账号的 Team ID")
    g.add_argument("--apns-topic", metavar="BUNDLE_ID", help="app 的 bundle id；设备上报了 bundle_id 时以设备为准")
    g.add_argument("--apns-env", choices=sorted(APNS_HOSTS), help="固定用哪个环境；缺省按设备上报的 push_env（没报按 sandbox）")
    g.add_argument("--apns-dry-run", action="store_true", help="只打印将要发出的请求（不含 JWT），不连 Apple")
    a = ap.parse_args()

    apns = Apns(a.apns_key, a.apns_key_id, a.apns_team_id, a.apns_topic, a.apns_env, a.apns_dry_run)
    if apns.enabled:
        try:
            apns.check()
        except ApnsSetupError as e:
            sys.exit("APNs 配置有误：%s" % e)

    base = (a.public_url or "http://127.0.0.1:%d" % a.port).rstrip("/")
    u = base64.urlsafe_b64encode(base.encode()).decode().rstrip("=")
    cfg = {
        "pair_code": a.pair_code,
        "pair_link": "simlink://pair?u=%s&c=%s" % (u, a.pair_code),
        "sip_host": a.sip_host,
        "sip_port": a.sip_port,
        "latency_ms": max(0, a.latency_ms),
        "block_emergency": a.block_emergency,
    }
    Handler.store = Store(cfg, apns)

    srv = ThreadingHTTPServer((a.host, a.port), Handler)
    srv.daemon_threads = True
    log("mock 网关已启动：%s（监听 %s:%d）" % (base, a.host, a.port))
    log("配对链接：%s" % cfg["pair_link"])
    if cfg["latency_ms"]:
        log("每个 /v1、/mock 请求额外延迟 %d ms" % cfg["latency_ms"])
    if cfg["block_emergency"]:
        log("拒绝经网关拨紧急号码")
    env = a.apns_env or "按设备上报的 push_env"
    if apns.mode == "live":
        log("APNs 已配置：topic %s，环境 %s；推送会真的发出" % (a.apns_topic, env))
    elif apns.mode == "dry-run":
        log("APNs dry-run：topic %s，环境 %s；只打印将要发出的请求，不连 Apple" % (a.apns_topic, env))
    elif len(apns.missing) < 4 or a.apns_dry_run:
        log("未配置 APNs，推送只打印：缺 %s（--apns-dry-run 也要这四个，可以用临时生成的测试密钥）"
            % "、".join(apns.missing))
    else:
        log("未配置 APNs，推送只打印（GET /admin/pushes 可查）")
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
