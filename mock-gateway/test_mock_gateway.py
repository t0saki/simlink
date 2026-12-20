#!/usr/bin/env python3
"""mock 发 APNs 那部分的自动化测试（只用标准库，不连 Apple）。

    python3 -m unittest mock-gateway/test_mock_gateway.py     # 在仓库根目录

测试密钥在临时目录里现生成（TMPDIR 决定位置），用完即删，不进仓库。
"live" 用例把 APNs 地址换成本机的一个 HTTP 服务，走的是真正的 curl 子进程。
"""

import base64
import contextlib
import hashlib
import hmac
import io
import json
import os
import subprocess
import sys
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import mock_gateway as mg  # noqa: E402

KEY_ID = "TESTKEY123"
TEAM_ID = "TEAM123456"
TOPIC = "com.example.simlink"
VOIP_TOKEN = "ab" * 32
APNS_TOKEN = "cd" * 32


def b64d(s):
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


def raw_to_der(raw):
    """r‖s → DER，好让 openssl 按标准流程验签。"""
    def integer(b):
        b = b.lstrip(b"\x00") or b"\x00"
        if b[0] & 0x80:
            b = b"\x00" + b
        return b"\x02" + bytes([len(b)]) + b
    body = integer(raw[:32]) + integer(raw[32:])
    return b"\x30" + bytes([len(body)]) + body


class FakeClock:
    def __init__(self):
        self.t = 1_800_000_000.0

    def __call__(self):
        return self.t


class FakeAPNs(BaseHTTPRequestHandler):
    """假的 APNs：记下收到的请求；token 以 bad 结尾回 400 BadDeviceToken，以 gone 结尾回 410。"""
    received = []

    def log_message(self, *a):
        pass

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        FakeAPNs.received.append({"path": self.path, "headers": {k.lower(): v for k, v in self.headers.items()},
                                  "body": json.loads(body)})
        token = self.path.rsplit("/", 1)[-1]
        if token.endswith("bad"):
            self._reply(400, {"reason": "BadDeviceToken"})
        elif token.endswith("ee"):
            self._reply(410, {"reason": "Unregistered", "timestamp": 0})
        else:
            self._reply(200, None)

    def _reply(self, status, obj):
        raw = b"" if obj is None else json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("apns-id", "11111111-2222-3333-4444-555555555555")
        if status == 200:
            self.send_header("apns-unique-id", "uniq-1")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)


class ApnsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.key = os.path.join(cls.tmp.name, "AuthKey_%s.p8" % KEY_ID)
        cls.pub = os.path.join(cls.tmp.name, "pub.pem")
        ec = subprocess.run(["openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout"],
                            capture_output=True, check=True).stdout
        subprocess.run(["openssl", "pkcs8", "-topk8", "-nocrypt", "-out", cls.key], input=ec, check=True)
        subprocess.run(["openssl", "pkey", "-in", cls.key, "-pubout", "-out", cls.pub], check=True,
                       capture_output=True)
        cls.server = ThreadingHTTPServer(("127.0.0.1", 0), FakeAPNs)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()
        cls.fake_hosts = {"sandbox": "http://127.0.0.1:%d" % cls.server.server_port,
                          "production": "http://127.0.0.1:%d/prod" % cls.server.server_port}

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.tmp.cleanup()

    def setUp(self):
        FakeAPNs.received = []

    def apns(self, dry_run=False, clock=None, env=None):
        a = mg.Apns(self.key, KEY_ID, TEAM_ID, TOPIC, env=env, dry_run=dry_run, clock=clock or FakeClock())
        a.hosts = self.fake_hosts
        return a

    def verify_jwt(self, jwt):
        parts = jwt.split(".")
        self.assertEqual(len(parts), 3)
        header, claims, sig = json.loads(b64d(parts[0])), json.loads(b64d(parts[1])), b64d(parts[2])
        self.assertEqual(header, {"alg": "ES256", "kid": KEY_ID})
        self.assertEqual(set(claims), {"iss", "iat"})
        self.assertEqual(claims["iss"], TEAM_ID)
        self.assertIsInstance(claims["iat"], int)
        self.assertEqual(len(sig), 64)
        sig_path = os.path.join(self.tmp.name, "sig.der")
        with open(sig_path, "wb") as f:
            f.write(raw_to_der(sig))
        p = subprocess.run(["openssl", "dgst", "-sha256", "-verify", self.pub, "-signature", sig_path],
                           input=(parts[0] + "." + parts[1]).encode(), capture_output=True)
        self.assertEqual(p.returncode, 0, "ES256 签名验不过")
        return claims

    def store(self, apns, devices=1, **info):
        s = mg.Store({}, apns)
        for i in range(devices):
            s.devices["bearer-%d" % i] = {"device_id": "d_%d" % i, "name": "t",
                                         "push_key": base64.b64encode(bytes([i + 1]) * 32).decode(),
                                         "info": dict(info)}
        return s

    @staticmethod
    def wait(threads):
        for t in threads:
            t.join(15)

    # ---------- JWT ----------

    def test_jwt_is_valid_es256(self):
        claims = self.verify_jwt(self.apns().jwt())
        self.assertEqual(claims["iat"], int(FakeClock()()))

    def test_der_to_raw_pads_short_integers(self):
        raw = bytes(31) + b"\x01" + b"\x80" + bytes(31)
        self.assertEqual(mg.der_to_raw_signature(raw_to_der(raw)), raw)

    def test_token_reused_for_50_minutes(self):
        clock = FakeClock()
        a = self.apns(clock=clock)
        first = a.jwt()
        clock.t += 49 * 60
        self.assertEqual(a.jwt(), first)
        a.token_expired()  # APNs 说过期、且已用满 20 分钟：下次重签
        second = a.jwt()
        self.assertNotEqual(second, first)
        self.assertEqual(a.signed, 2)
        a.token_expired()  # 刚签的，不能马上换
        self.assertEqual(a.jwt(), second)
        clock.t += 50 * 60
        self.assertNotEqual(a.jwt(), second)
        self.assertEqual(a.signed, 3)

    def test_bad_key_fails_fast(self):
        bad = os.path.join(self.tmp.name, "AuthKey_BAD.p8")
        with open(bad, "w") as f:
            f.write("not a key")
        with self.assertRaises(mg.ApnsSetupError):
            mg.Apns(bad, KEY_ID, TEAM_ID, TOPIC).check()
        with self.assertRaises(mg.ApnsSetupError):
            mg.Apns(bad + ".missing", KEY_ID, TEAM_ID, TOPIC).check()

    def test_mode(self):
        self.assertEqual(mg.Apns().mode, "off")
        self.assertEqual(mg.Apns(self.key, KEY_ID, None, TOPIC).missing, ["--apns-team-id"])
        self.assertEqual(self.apns().mode, "live")
        self.assertEqual(self.apns(dry_run=True).mode, "dry-run")

    # ---------- 经 curl 发送 ----------

    def test_voip_push_headers_and_result(self):
        s = self.store(self.apns(), voip_token=VOIP_TOKEN, push_env="sandbox", bundle_id=TOPIC)
        threads = []
        push = s.push

        def spy(*a, **k):
            e, t = push(*a, **k)
            threads.extend(t)
            return e, t
        s.push = spy
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            s.incoming_call("+8613800138000", 300)
            entry = s.pushes[-1]
            self.wait(threads)
        self.assertEqual(len(FakeAPNs.received), 1)
        r = FakeAPNs.received[0]
        cid = entry["payload"]["call_id"]
        self.assertEqual(r["path"], "/3/device/" + VOIP_TOKEN)
        h = r["headers"]
        self.assertEqual(h["apns-push-type"], "voip")
        self.assertEqual(h["apns-topic"], TOPIC + ".voip")
        self.assertEqual(h["apns-priority"], "10")
        self.assertEqual(h["apns-expiration"], "0")
        self.assertEqual(h["apns-collapse-id"], cid)
        self.assertTrue(h["authorization"].startswith("bearer "))
        jwt = h["authorization"][7:]
        self.verify_jwt(jwt)
        self.assertEqual(r["body"], {"v": 1, "type": "call", "call_id": cid, "from": "+8613800138000",
                                     "ts": entry["payload"]["ts"]})
        d = entry["deliveries"][0]
        self.assertEqual((d["status"], d["http"], d["reason"], d["apns_unique_id"]), ("sent", 200, None, "uniq-1"))
        self.assertEqual(d["token"], VOIP_TOKEN[:4] + "…" + VOIP_TOKEN[-4:])
        log = out.getvalue()
        for secret in (jwt, VOIP_TOKEN, "+8613800138000", self.key):
            self.assertNotIn(secret, log)

    def test_alert_push_thread_id_and_dead_token(self):
        s = self.store(self.apns(), devices=2, apns_token=APNS_TOKEN, bundle_id=TOPIC)
        s.devices["bearer-1"]["info"]["apns_token"] = "cd" * 31 + "ee"  # 假 APNs 回 410
        with contextlib.redirect_stdout(io.StringIO()):
            entry, threads = s.push("alert", {"aps": {"alert": dict(mg.SMS_ALERT)},
                                              "v": 1, "type": "sms", "id": "m_1"}, peer="95588")
            self.wait(threads)
        self.assertEqual(len(FakeAPNs.received), 2)
        by_token = {r["path"].rsplit("/", 1)[-1]: r for r in FakeAPNs.received}
        r = by_token[APNS_TOKEN]
        self.assertEqual(r["headers"]["apns-push-type"], "alert")
        self.assertEqual(r["headers"]["apns-topic"], TOPIC)
        self.assertEqual(r["headers"]["apns-priority"], "10")
        self.assertNotIn("apns-collapse-id", r["headers"])
        want = hmac.new(bytes([1]) * 32, b"95588", hashlib.sha256).hexdigest()[:16]
        self.assertEqual(r["body"]["aps"]["thread-id"], want)
        self.assertNotIn("95588", json.dumps(r["body"]))
        gone = [d for d in entry["deliveries"] if d["device_id"] == "d_1"][0]
        self.assertEqual((gone["status"], gone["http"], gone["reason"]), ("rejected", 410, "Unregistered"))
        self.assertTrue(gone["token_removed"])
        self.assertNotIn("apns_token", s.devices["bearer-1"]["info"])
        self.assertIn("apns_token", s.devices["bearer-0"]["info"])

    def test_bad_device_token_removed(self):
        s = self.store(self.apns(), voip_token="ab" * 30 + "0bad")  # 假 APNs 回 400 BadDeviceToken
        with contextlib.redirect_stdout(io.StringIO()):
            entry, threads = s.push("voip", {"v": 1, "type": "call", "call_id": "x", "from": "", "ts": 0})
            self.wait(threads)
        d = entry["deliveries"][0]
        self.assertEqual((d["http"], d["reason"], d.get("token_removed")), (400, "BadDeviceToken", True))
        self.assertNotIn("voip_token", s.devices["bearer-0"]["info"])

    def test_env_and_topic_selection(self):
        s = self.store(self.apns(), voip_token=VOIP_TOKEN, push_env="production", bundle_id="io.example.other")
        with contextlib.redirect_stdout(io.StringIO()):
            entry, threads = s.push("voip", {"v": 1, "type": "call", "call_id": "x", "from": "", "ts": 0})
            self.wait(threads)
        r = FakeAPNs.received[0]
        self.assertEqual(r["path"], "/prod/3/device/" + VOIP_TOKEN)
        self.assertEqual(r["headers"]["apns-topic"], "io.example.other.voip")
        # --apns-env 固定环境时不看设备的 push_env；设备的 bundle_id 不合法时退回 --apns-topic
        FakeAPNs.received = []
        s = self.store(self.apns(env="sandbox"), voip_token=VOIP_TOKEN, push_env="production", bundle_id="x y")
        with contextlib.redirect_stdout(io.StringIO()):
            _, threads = s.push("voip", {"v": 1, "type": "call", "call_id": "x", "from": "", "ts": 0})
            self.wait(threads)
        r = FakeAPNs.received[0]
        self.assertEqual(r["path"], "/3/device/" + VOIP_TOKEN)
        self.assertEqual(r["headers"]["apns-topic"], TOPIC + ".voip")

    def test_skips_devices_without_token_and_off_mode(self):
        s = self.store(self.apns(), apns_token=APNS_TOKEN, voip_token="NOT-HEX")
        with contextlib.redirect_stdout(io.StringIO()):
            entry, threads = s.push("voip", {"v": 1, "type": "call", "call_id": "x", "from": "", "ts": 0})
            self.wait(threads)
            self.assertEqual(entry["deliveries"][0]["status"], "skipped")
            del s.devices["bearer-0"]["info"]["voip_token"]
            entry, _ = s.push("voip", {"v": 1, "type": "call", "call_id": "y", "from": "", "ts": 0})
            self.assertEqual(entry["deliveries"][0]["status"], "skipped")
            off = self.store(mg.Apns(), voip_token=VOIP_TOKEN)
            entry, threads = off.push("voip", {"v": 1, "type": "call", "call_id": "z", "from": "", "ts": 0})
        self.assertEqual(threads, [])
        self.assertEqual(entry["deliveries"][0]["status"], "off")
        self.assertEqual(FakeAPNs.received, [])

    def test_curl_failure_reported(self):
        a = self.apns()
        a.hosts = {"sandbox": "http://127.0.0.1:9", "production": "http://127.0.0.1:9"}
        s = self.store(a, voip_token=VOIP_TOKEN)
        with contextlib.redirect_stdout(io.StringIO()):
            entry, threads = s.push("voip", {"v": 1, "type": "call", "call_id": "x", "from": "", "ts": 0})
            self.wait(threads)
        d = entry["deliveries"][0]
        self.assertEqual(d["status"], "error")
        self.assertNotIn(VOIP_TOKEN, d["reason"])
        self.assertIn("voip_token", s.devices["bearer-0"]["info"])  # 网络错误不清 token

    def test_ignores_user_curlrc(self):
        # 用户的 ~/.curlrc 里有 fail 时，410 会变成 curl 退出码 22，作废的 token 就删不掉了
        rc_dir = os.path.join(self.tmp.name, "curlhome")
        os.makedirs(rc_dir, exist_ok=True)
        with open(os.path.join(rc_dir, ".curlrc"), "w") as f:
            f.write("fail\n")
        old = os.environ.get("CURL_HOME")
        os.environ["CURL_HOME"] = rc_dir
        try:
            s = self.store(self.apns(), voip_token="ab" * 31 + "ee")  # 假 APNs 回 410
            with contextlib.redirect_stdout(io.StringIO()):
                entry, threads = s.push("voip", {"v": 1, "type": "call", "call_id": "x", "from": "", "ts": 0})
                self.wait(threads)
        finally:
            if old is None:
                del os.environ["CURL_HOME"]
            else:
                os.environ["CURL_HOME"] = old
        d = entry["deliveries"][0]
        self.assertEqual((d["status"], d["http"], d.get("token_removed")), ("rejected", 410, True))

    # ---------- dry-run ----------

    def test_dry_run_prints_request_without_jwt(self):
        a = self.apns(dry_run=True)
        s = self.store(a, voip_token=VOIP_TOKEN)
        s.devices["bearer-1"] = {"device_id": "d_x", "name": "t", "push_key": base64.b64encode(bytes(32)).decode(),
                                 "info": {"voip_token": "ab" * 30 + "dead"}}
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            entry, threads = s.push("voip", {"v": 1, "type": "call", "call_id": "c1", "from": "+8613800138000",
                                             "ts": 0}, collapse_id="c1")
            self.wait(threads)
        self.assertEqual(FakeAPNs.received, [])
        d = entry["deliveries"][0]
        self.assertEqual(d["status"], "dry-run")
        self.assertEqual(d["request"]["headers"]["authorization"], "bearer <JWT 已隐藏>")
        self.assertEqual(d["request"]["headers"]["apns-expiration"], "0")
        self.assertEqual(d["jwt"]["segments"], 3)
        self.assertEqual(d["jwt"]["header"], {"alg": "ES256", "kid": KEY_ID})
        self.assertEqual(d["jwt"]["claims"]["iss"], TEAM_ID)
        self.assertEqual(d["jwt"]["signature_bytes"], 64)
        dead = entry["deliveries"][1]
        self.assertEqual((dead["http"], dead["reason"], dead.get("token_removed")), (410, "Unregistered", True))
        log = out.getvalue()
        self.assertIn("apns-push-type", log)
        for secret in (a.jwt(), a.jwt().split(".")[2], VOIP_TOKEN, "+8613800138000"):
            self.assertNotIn(secret, log)

    def test_curl_config_quoting(self):
        self.assertEqual(mg.curl_quote('a"b\\c'), '"a\\"b\\\\c"')
        cfg = self.apns().curl_config(
            {"url": "https://x/3/device/ab", "headers": {"apns-topic": "t"}, "payload": {"s": 'q"\\'}}, "JWT")
        self.assertIn('data-binary = "{\\"s\\":\\"q\\\\\\"\\\\\\\\\\"}"', cfg)


class PushCryptoTests(unittest.TestCase):
    """推送正文加密（docs/api.md 5.4）：纯 Python 的 AES-256-GCM 和加密推送的组装。"""

    # 和 app 共用的固定向量（docs/api.md 5.4 末尾；Swift 侧 PushNotificationContentTests 断言同一个 enc）
    SHARED_KEY = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8="  # 0x00…0x1f
    SHARED_NONCE = bytes.fromhex("cafebabefacedbaddecaf888")
    SHARED_PLAIN = ('{"title": "95588", "body": "【工商银行】验证码 482913，5分钟内有效。", "peer": "95588", '
                    '"id": "m_27ad30b935f857ee", "ts": 1797741312987}')
    SHARED_ENC = ("yv66vvrO263eyviI8YHUT94WKjl8K3/kTiixBy8M4HO9dg4NbOUkU10J9Roa9STTRz3a1M76pIuyEsnP1bwG0EQqCfAXqkMF"
                  "j9dY/u23u/rJrc9AtVyj+DSXFq6QU4b9eAnhLdrIEQI2o7zI+EL+xbWfhNsoB2ougogrrIWYKGz++ainGSF8XARy1vAIDjc1"
                  "h0JKn+MQLnqpcL6ChvgUJbQsjBQ9ZvdpQDWbpxUMRGTXjekL")

    def test_aes256_block_fips197(self):
        # FIPS-197 附录 C.3（AES-256）
        rk = mg._aes256_round_keys(bytes(range(32)))
        self.assertEqual(mg._aes_encrypt_block(rk, bytes.fromhex("00112233445566778899aabbccddeeff")).hex(),
                         "8ea2b7ca516745bfeafc49904b496089")

    def test_gcm_published_vectors(self):
        # GCM 规范（McGrew & Viega）的 AES-256 测试用例 13–16，NIST 的 GCM 测试向量里也有
        k15 = bytes.fromhex("feffe9928665731c6d6a8f9467308308feffe9928665731c6d6a8f9467308308")
        iv15 = bytes.fromhex("cafebabefacedbaddecaf888")
        p15 = bytes.fromhex("d9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a72"
                            "1c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b391aafd255")
        c15 = ("522dc1f099567d07f47f37a32a84427d643a8cdcbfe5c0c97598a2bd2555d1aa"
               "8cb08e48590dbb3da7b08b1056828838c5f61e6393ba7a0abcc9f662898015ad")
        cases = [
            # (名字, 密钥, nonce, 明文, AAD, 密文, tag)
            ("13", bytes(32), bytes(12), b"", b"", "", "530f8afbc74536b9a963b4f1c4cb738b"),
            ("14", bytes(32), bytes(12), bytes(16), b"", "cea7403d4d606b6e074ec5d3baf39d18",
             "d0d1c8a799996bf0265b98b5d48ab919"),
            ("15", k15, iv15, p15, b"", c15, "b094dac5d93471bdec1a502270e3cc6c"),
            ("16", k15, iv15, p15[:60], bytes.fromhex("feedfacedeadbeeffeedfacedeadbeefabaddad2"), c15[:120],
             "76fc6ece0f4e1768cddf8853bb2d551b"),
        ]
        for name, key, iv, p, aad, c, t in cases:
            with self.subTest(case=name):
                g = mg.AesGcm(key)
                out = g.encrypt(iv, p, aad)
                self.assertEqual(out.hex(), c + t)
                self.assertEqual(g.decrypt(iv, out, aad), p)

    def test_shared_vector_with_app(self):
        plain = json.loads(self.SHARED_PLAIN)
        self.assertEqual(mg.push_plaintext_bytes(plain), self.SHARED_PLAIN.encode())
        self.assertEqual(mg.encrypt_push(self.SHARED_KEY, plain, nonce=self.SHARED_NONCE), self.SHARED_ENC)
        self.assertEqual(mg.decrypt_push(self.SHARED_KEY, self.SHARED_ENC), plain)

    def test_tampering_rejected(self):
        raw = bytearray(base64.b64decode(self.SHARED_ENC))
        key = base64.b64decode(self.SHARED_KEY)
        for i in (12, len(raw) - 20, len(raw) - 1):  # 密文开头、密文末尾、tag
            bad = bytearray(raw)
            bad[i] ^= 0x01
            with self.subTest(byte=i), self.assertRaises(ValueError):
                mg.AesGcm(key).decrypt(bytes(bad[:12]), bytes(bad[12:]))
        with self.assertRaises(ValueError):
            mg.AesGcm(bytes(32)).decrypt(bytes(raw[:12]), bytes(raw[12:]))  # 密钥不对
        with self.assertRaises(ValueError):
            mg.AesGcm(bytes(16))  # 不是 AES-256

    def test_random_nonce_each_time(self):
        plain = {"title": "t", "body": "b", "peer": "p", "id": "i", "ts": 1}
        a, b = mg.encrypt_push(self.SHARED_KEY, plain), mg.encrypt_push(self.SHARED_KEY, plain)
        self.assertNotEqual(base64.b64decode(a)[:12], base64.b64decode(b)[:12])

    def store(self, devices=2):
        s = mg.Store({}, mg.Apns())
        for i in range(devices):
            s.devices["bearer-%d" % i] = {"device_id": "d_%d" % i, "name": "t",
                                         "push_key": base64.b64encode(bytes([i + 7]) * 32).decode(), "info": {}}
        return s

    def test_sms_push_encrypted_per_device(self):
        s = self.store()
        body = "【工商银行】验证码 482913，5分钟内有效。"
        with contextlib.redirect_stdout(io.StringIO()) as out:
            m = s.inbound_sms("95588", body)
        entry = s.pushes[-1]
        # 记录里的是模板：只有占位文案，没有 enc、thread-id，也没有明文
        recorded = json.dumps(entry["payload"], ensure_ascii=False)
        self.assertNotIn("enc", entry["payload"])
        for secret in ("95588", "482913"):
            self.assertNotIn(secret, recorded)
            self.assertNotIn(secret, out.getvalue())
        for dev in s.devices.values():
            p = s.push_payloads[entry["id"]][dev["device_id"]]
            self.assertEqual(p["aps"]["alert"], {"title-loc-key": "PUSH_SMS_TITLE", "loc-key": "PUSH_SMS_BODY"})
            self.assertEqual(p["aps"]["mutable-content"], 1)
            key = base64.b64decode(dev["push_key"])
            self.assertEqual(p["aps"]["thread-id"], hmac.new(key, b"95588", hashlib.sha256).hexdigest()[:16])
            self.assertEqual(mg.decrypt_push(dev["push_key"], p["enc"]),
                             {"title": "95588", "body": body, "peer": "95588", "id": m["id"], "ts": m["ts"]})
        a, b = (s.push_payloads[entry["id"]][d]["enc"] for d in ("d_0", "d_1"))
        self.assertNotEqual(a, b)  # 每台设备各用自己的密钥

    def test_missed_call_push_encrypted(self):
        s = self.store(devices=1)
        with contextlib.redirect_stdout(io.StringIO()):
            c = s.incoming_call("+862158881234", 300)
            s.end_call(c["id"], remote=True)
        entry = s.pushes[-1]
        self.assertEqual(entry["payload"]["type"], "call_missed")
        p = s.push_payloads[entry["id"]]["d_0"]
        self.assertNotIn("thread-id", p["aps"])  # 5.3 没有 thread-id
        self.assertEqual(p["aps"]["alert"], {"title-loc-key": "PUSH_MISSED_CALL_TITLE", "loc-key": "PUSH_MISSED_CALL_BODY"})
        self.assertEqual(mg.decrypt_push(s.devices["bearer-0"]["push_key"], p["enc"]),
                         {"title": "未接来电", "body": "+862158881234", "peer": "+862158881234", "id": c["id"],
                          "ts": c["start_ts"]})
        self.assertNotIn("+862158881234", json.dumps(entry["payload"]))

    def test_long_body_truncated_to_4kb(self):
        s = self.store(devices=1)
        body = "很长的短信😀" * 1000
        with contextlib.redirect_stdout(io.StringIO()):
            s.inbound_sms("+8613800138000", body)
        p = s.push_payloads[s.pushes[-1]["id"]]["d_0"]
        size = len(json.dumps(p, separators=(",", ":")).encode())
        self.assertLessEqual(size, mg.PUSH_MAX_BYTES)
        self.assertGreater(size, mg.PUSH_MAX_BYTES - 8)  # 取的是放得下的最长前缀
        plain = mg.decrypt_push(s.devices["bearer-0"]["push_key"], p["enc"])
        self.assertIs(plain["truncated"], True)
        self.assertTrue(body.startswith(plain["body"]))
        # 不超的不加 truncated
        with contextlib.redirect_stdout(io.StringIO()):
            s.inbound_sms("+8613800138000", "短的")
        p = s.push_payloads[s.pushes[-1]["id"]]["d_0"]
        self.assertNotIn("truncated", mg.decrypt_push(s.devices["bearer-0"]["push_key"], p["enc"]))

    def test_admin_payload_endpoint(self):
        s = self.store()
        mg.Handler.store = s
        srv = ThreadingHTTPServer(("127.0.0.1", 0), mg.Handler)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        base = "http://127.0.0.1:%d" % srv.server_port

        def get(path):
            try:
                with urllib.request.urlopen(base + path, timeout=5) as r:
                    return r.status, json.loads(r.read())
            except urllib.error.HTTPError as e:
                with e:
                    return e.code, json.loads(e.read())
        try:
            with contextlib.redirect_stdout(io.StringIO()):
                s.inbound_sms("95588", "验证码 482913")
                pid = s.pushes[-1]["id"]
                status, latest = get("/admin/pushes/%d/payload" % pid)  # 缺省：最近配对的那台
                self.assertEqual(status, 200)
                self.assertEqual(latest, s.push_payloads[pid]["d_1"])
                status, first = get("/admin/pushes/%d/payload?device_id=d_0" % pid)
                self.assertEqual(first, s.push_payloads[pid]["d_0"])
                self.assertEqual(mg.decrypt_push(s.devices["bearer-0"]["push_key"], first["enc"])["body"],
                                 "验证码 482913")
                self.assertEqual(get("/admin/pushes/%d/payload?device_id=d_x" % pid)[0], 404)
                self.assertEqual(get("/admin/pushes/999/payload")[0], 404)
                # /admin/pushes 里照旧只有模板
                status, log = get("/admin/pushes")
                self.assertNotIn("482913", json.dumps(log, ensure_ascii=False))
                self.assertNotIn("enc", log["pushes"][-1]["payload"])
        finally:
            srv.shutdown()
            srv.server_close()


if __name__ == "__main__":
    unittest.main()
