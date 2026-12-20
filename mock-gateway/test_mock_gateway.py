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
            entry, threads = s.push("alert", {"aps": {"alert": {"title": "新短信", "body": "新短信"}},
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


if __name__ == "__main__":
    unittest.main()
