"""End-to-end test against a fake PBX on localhost.

Runs the host build of hedy-gateway with a temporary state directory, plays a
minimal SIP PBX (digest auth, calls both ways, MESSAGE, RTP echo) and drives
the gateway with the Python app client. Everything twice: with a PBX that knows
only PCMU, and with one that takes L16/16000.
"""

import hashlib
import json
import math
import os
import queue
import re
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import uuid

sys.path.insert(0, os.path.dirname(__file__))
from hedy_client import VOICE, Client, Media, Opus, Pairing, recv_tos, want_tos  # noqa: E402

GW = os.path.join(os.path.dirname(__file__), "..", "build", "host", "hedy-gateway")
PBX = ("127.0.0.1", 15060)
RTP = ("127.0.0.1", 15062)
PASSWORD = "s3cret-pw"
REALM = "asterisk"


def md5(s):
    return hashlib.md5(s.encode()).hexdigest()


def parse(data):
    head, _, body = data.decode().partition("\r\n\r\n")
    lines = head.split("\r\n")
    hdrs = []
    for l in lines[1:]:
        k, _, v = l.partition(":")
        hdrs.append((k.strip(), v.strip()))
    return lines[0], hdrs, body


def hget(hdrs, name):
    for k, v in hdrs:
        if k.lower() == name.lower():
            return v
    return None


def hall(hdrs, name):
    return [v for k, v in hdrs if k.lower() == name.lower()]


class FakePBX(threading.Thread):
    """`formats`: what it takes, the preferred first; its answer names those of them that were offered."""

    def __init__(self, formats=("0",)):
        super().__init__(daemon=True)
        self.formats, self.early = formats, None
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.bind(PBX)
        self.sock.settimeout(0.1)
        self.events = queue.Queue()
        self.contact = None
        self.gw_addr = None
        self.nonce = "abc123"
        self.stop = False
        self.rtp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.rtp.bind(RTP)
        self.rtp.settimeout(0.1)
        self.rtp_count = 0
        self.tos = want_tos(self.rtp)
        self.mute = False  # stop echoing, like a call that is still ringing
        self.dtx = False   # echo 200 ms, drop 200 ms: an announcement with pauses
        self.dtx_n = 0
        self.te = []
        self.on_rtp = None  # gets every packet instead of the echo
        threading.Thread(target=self.echo, daemon=True).start()

    def echo(self):
        while not self.stop:
            try:
                d, a, tos = recv_tos(self.rtp)
            except socket.timeout:
                continue
            self.tos.add(tos)
            self.rtp_count += 1
            if self.on_rtp:
                self.on_rtp(d, a)
                continue
            if d[1] & 0x7f == 101:
                self.te.append(d[12:16])
            elif not self.mute:
                self.dtx_n += 1
                if self.dtx and (self.dtx_n // 10) % 2:
                    continue  # paused: RTP timestamps run on, nothing is sent
                self.rtp.sendto(d, a)

    @staticmethod
    def sdp(formats, version=1):
        """`formats`: "0" for PCMU, or "<payload type> <encoding>" for a dynamic one."""
        numbers = [f.split()[0] for f in formats]
        return (f"v=0\r\no=pbx 1 {version} IN IP4 127.0.0.1\r\ns=pbx\r\nc=IN IP4 {RTP[0]}\r\nt=0 0\r\n"
                f"m=audio {RTP[1]} RTP/AVP {' '.join(numbers)} 101\r\na=rtpmap:0 PCMU/8000\r\n"
                + "".join(f"a=rtpmap:{f}\r\n" for f in formats if " " in f) + "a=rtpmap:101 telephone-event/8000\r\n")

    def check_auth(self, method, hdrs):
        a = hget(hdrs, "Authorization") or hget(hdrs, "Proxy-Authorization")
        if not a:
            return False
        p = dict(re.findall(r'(\w+)="?([^",]*)"?', a))
        ha1 = md5(f"{p['username']}:{REALM}:{PASSWORD}")
        ha2 = md5(f"{method}:{p['uri']}")
        want = md5(f"{ha1}:{p['nonce']}:{p['nc']}:{p['cnonce']}:{p['qop']}:{ha2}")
        return p["response"] == want

    def reply(self, hdrs, code, reason, addr, extra="", body="", totag="pbxtag"):
        out = f"SIP/2.0 {code} {reason}\r\n"
        for v in hall(hdrs, "Via"):
            out += f"Via: {v}\r\n"
        to = hget(hdrs, "To")
        if totag and "tag=" not in to:
            to += f";tag={totag}"
        out += f"From: {hget(hdrs, 'From')}\r\nTo: {to}\r\nCall-ID: {hget(hdrs, 'Call-ID')}\r\nCSeq: {hget(hdrs, 'CSeq')}\r\n"
        out += extra
        out += f"Content-Length: {len(body)}\r\n\r\n{body}"
        self.sock.sendto(out.encode(), addr)

    def send(self, data):
        self.sock.sendto(data.encode(), self.gw_addr)

    def run(self):
        while not self.stop:
            try:
                d, a = self.sock.recvfrom(9000)
            except socket.timeout:
                continue
            first, hdrs, body = parse(d)
            if first.startswith("SIP/2.0"):
                self.events.put(("response", int(first.split()[1]), hdrs, body))
                continue
            method = first.split()[0]
            if method in ("REGISTER", "INVITE", "MESSAGE") and not self.check_auth(method, hdrs):
                self.reply(hdrs, 401, "Unauthorized", a,
                           f'WWW-Authenticate: Digest realm="{REALM}",nonce="{self.nonce}",qop="auth",algorithm=MD5\r\n')
                continue
            if method == "REGISTER":
                self.gw_addr = a
                self.contact = hget(hdrs, "Contact")
                self.reply(hdrs, 200, "OK", a, f"Contact: {self.contact};expires=120\r\nExpires: 120\r\n")
                self.events.put(("registered",))
            elif method == "MESSAGE":
                self.reply(hdrs, 202, "Accepted", a)
                self.events.put(("message", first.split()[1], body))
            elif method == "INVITE":
                self.reply(hdrs, 100, "Trying", a, totag=None)
                self.reply(hdrs, 180, "Ringing", a)
                offered = re.findall(r"a=rtpmap:\d+ (\S+)", body)
                sdp = self.sdp([f for f in self.formats if f == "0" or f.split()[1] in offered])  # with a number of its own, if it has one
                self.pick_up = lambda sdp=sdp, hdrs=hdrs, a=a: self.reply(hdrs, 200, "OK", a, "Contact: <sip:600@127.0.0.1:15060>\r\nContent-Type: application/sdp\r\n", sdp)
                if self.early:  # sound before the answer; `pick_up` comes later
                    self.reply(hdrs, 183, "Session Progress", a, "Contact: <sip:600@127.0.0.1:15060>\r\nContent-Type: application/sdp\r\n", self.sdp(self.early))
                else:
                    self.pick_up()
                self.events.put(("invite", first.split()[1], body))
            elif method == "ACK":
                self.events.put(("ack",))
            elif method in ("BYE", "CANCEL"):
                self.reply(hdrs, 200, "OK", a)
                self.events.put((method.lower(),))

    def wait(self, kind, timeout=10, code=None):
        end = time.time() + timeout
        while time.time() < end:
            try:
                e = self.events.get(timeout=0.1)
            except queue.Empty:
                continue
            if e[0] == kind and (code is None or e[1] == code):
                return e
        raise TimeoutError(kind)

    def invite_gateway(self, callid, formats=None):
        body = self.sdp(formats or self.formats)
        self.inv_branch = "z9hG4bK" + uuid.uuid4().hex[:10]
        self.inv = (f"INVITE sip:hedy@127.0.0.1:15070 SIP/2.0\r\nVia: SIP/2.0/UDP 127.0.0.1:15060;branch={self.inv_branch}\r\n"
                    f"From: \"Test Caller\" <sip:+819011112222@127.0.0.1>;tag=caller1\r\nTo: <sip:hedy@127.0.0.1>\r\n"
                    f"Call-ID: {callid}\r\nCSeq: 10 INVITE\r\nContact: <sip:asterisk@127.0.0.1:15060>\r\n"
                    f"Content-Type: application/sdp\r\nContent-Length: {len(body)}\r\n\r\n{body}")
        self.send(self.inv)

    def in_dialog(self, method, callid, totag, cseq, branch=None, extra="", body=""):
        branch = branch or "z9hG4bK" + uuid.uuid4().hex[:10]
        self.send(f"{method} sip:hedy@127.0.0.1:15070 SIP/2.0\r\nVia: SIP/2.0/UDP 127.0.0.1:15060;branch={branch}\r\n"
                  f"From: \"Test Caller\" <sip:+819011112222@127.0.0.1>;tag=caller1\r\n"
                  f"To: <sip:hedy@127.0.0.1>{';tag=' + totag if totag else ''}\r\nCall-ID: {callid}\r\n"
                  f"CSeq: {cseq} {method}\r\n{extra}{'Content-Type: application/sdp' + chr(13) + chr(10) if body else ''}"
                  f"Content-Length: {len(body)}\r\n\r\n{body}")


def tone_frames(seconds, rate=16000, freq=440):
    n = rate // 50
    for f in range(int(seconds * 50)):
        yield [int(8000 * math.sin(2 * math.pi * freq * (f * n + i) / rate)) for i in range(n)]


def rms(samples):
    return math.sqrt(sum(s * s for s in samples) / max(1, len(samples)))


def audio_roundtrip(media, seconds=1.5, ts=0, stalls=()):
    """Send a tone from timestamp `ts`, return the RMS of what comes back (after warm-up).
    stalls: (first frame, frames) held back and sent together after them, like
    Wi-Fi delivering a stalled run late and in order."""
    enc, dec = Opus(16000), Opus(16000)
    got, held = [], []
    t0 = time.time()
    for i, frame in enumerate(tone_frames(seconds)):
        packet = (ts, enc.encode(frame))
        if any(first <= i < first + n for first, n in stalls):
            held.append(packet)
        else:
            for h in held:
                media.send_audio(*h)
            held = []
            media.send_audio(*packet)
        ts += 320
        target = t0 + (i + 1) * 0.02
        while time.time() < target:
            for ptype, pt in media.recv_all():
                if ptype == 1:
                    got.extend(dec.decode(pt[5:]))
            time.sleep(0.002)
    end = time.time() + 0.5
    while time.time() < end:
        for ptype, pt in media.recv_all():
            if ptype == 1:
                got.extend(dec.decode(pt[5:]))
        time.sleep(0.005)
    return rms(got[len(got) // 3:]), len(got)


def probe(media):
    media.send(2, b"\0\0\0\1" + int(time.time() * 1000).to_bytes(8, "big"))
    end = time.time() + 2
    while time.time() < end:
        for ptype, pt in media.recv_all():
            if ptype == 3 and pt[:4] == b"\0\0\0\1":
                return True
        time.sleep(0.01)
    return False


def main(formats):
    print("PBX with", ", ".join(formats))
    codec = "PCMU/8000" if formats[0] == "0" else "L16/16000"
    tmp = tempfile.mkdtemp(prefix="hedy-test-")
    conf = os.path.join(tmp, "gateway.conf")
    with open(conf, "w") as f:
        f.write(f"name=Test gateway\nstate_dir={tmp}/state\nsip_server=127.0.0.1:15060\nsip_user=hedy\n"
                f"sip_password={PASSWORD}\nsip_port=15070\nrtp_port=17790\nmedia_port=17789\n"
                f"control_listen=127.0.0.1:17788\ndirect=127.0.0.1:17788\n")
    uri = subprocess.check_output([GW, "pair", "-c", conf, "--name", "Test iPhone"], text=True).strip()
    print("pair uri ok:", uri.split("&psk=")[0] + "&psk=…")
    pairing = Pairing(uri)
    pbx = FakePBX(formats)
    pbx.start()
    log = open(os.path.join(tmp, "gateway.log"), "w")
    gw = subprocess.Popen([GW, "run", "-c", conf, "-v"], stderr=log)
    ok = False
    try:
        pbx.wait("registered")
        print("REGISTER with digest: ok")
        c = Client(pairing)
        c.send({"t": "hello", "app": "test", "push": {"voip": "aa" * 32, "topic": "com.example.voip", "sandbox": True}})
        st = c.wait("state")
        assert st["line"]["registered"] is True, st
        print("handshake + hello/state: ok", st)

        # bad psk is rejected
        bad = Pairing(uri)
        bad.psk = b"\0" * 32
        try:
            Client(bad)
            raise AssertionError("bad psk accepted")
        except (AssertionError, ConnectionError) as e:
            if "accepted" in str(e):
                raise
        print("wrong psk rejected: ok")

        # incoming SMS
        pbx.send("MESSAGE sip:hedy@127.0.0.1:15070 SIP/2.0\r\nVia: SIP/2.0/UDP 127.0.0.1:15060;branch=z9hG4bKm1\r\n"
                 "From: <sip:+819011112222@127.0.0.1>;tag=m1\r\nTo: <sip:hedy@127.0.0.1>\r\nCall-ID: m1@pbx\r\n"
                 "CSeq: 1 MESSAGE\r\nContent-Type: text/plain\r\nContent-Length: 12\r\n\r\nhello \xe4\xbd\xa0\xe5\xa5\xbd".replace("\xe4\xbd\xa0\xe5\xa5\xbd", "你好"))
        m = c.wait("msg.incoming")
        assert m["from"] == "+819011112222" and m["body"] == "hello 你好", m
        c.send({"t": "msg.sync", "after": 0})
        b = c.wait("msg.batch")
        assert b["items"][-1]["body"] == "hello 你好" and b["last"] == m["seq"], b
        print("incoming MESSAGE + msg.sync: ok")

        # outgoing SMS
        mid = str(uuid.uuid4()).upper()
        c.send({"t": "msg.send", "id": mid, "to": "+81 90-3333-4444", "body": "test ✓"})
        e = pbx.wait("message")
        assert "+819033334444" in e[1] and e[2] == "test ✓", e
        s = c.wait("msg.status", id=mid)
        assert s["status"] == "sent", s
        print("outgoing MESSAGE with digest + msg.status: ok")

        # outgoing call with audio echo
        cid = str(uuid.uuid4()).upper()
        c.send({"t": "call.dial", "id": cid, "to": "600"})
        md = c.wait("call.media", id=cid)
        offer = pbx.wait("invite")[2]
        assert re.search(r"m=audio 17790 RTP/AVP 118 0 101\r", offer) and "a=rtpmap:118 L16/16000\r" in offer, offer
        c.wait("call.connected", id=cid)
        media = Media("127.0.0.1", md["media"])
        assert probe(media), "no probe reply"
        level, n = audio_roundtrip(media)
        print(f"outgoing call: connected, probe ok, echo rms {level:.0f} over {n} samples")
        assert level > 500, level
        assert pbx.tos == media.tos == {VOICE}, (pbx.tos, media.tos)
        print("voice packets carry their priority, to the PBX and to the app: ok")
        c.send({"t": "call.dtmf", "id": cid, "digits": "1#"})
        time.sleep(0.8)
        events = sorted({(e[0], bool(e[1] & 0x80)) for e in pbx.te})
        assert events == [(1, False), (1, True), (11, False), (11, True)], events
        print("DTMF 1# as RFC 4733 events: ok")
        c.send({"t": "call.end", "id": cid})
        pbx.wait("bye")
        print("hangup -> BYE: ok")

        # incoming call answered
        callid = "in1@pbx"
        pbx.invite_gateway(callid)
        inc = c.wait("call.incoming")
        assert inc["from"] == "+819011112222" and inc["name"] == "Test Caller", inc
        c.send({"t": "call.ack", "id": inc["id"]})
        pbx.wait("response", code=180)
        c.send({"t": "call.answer", "id": inc["id"]})
        r = pbx.wait("response", code=200)
        totag = re.search(r"tag=([^;>]+)", hget(r[2], "To")).group(1)
        assert f"m=audio 17790 RTP/AVP {formats[0].split()[0]} 101\r" in r[3], r[3]
        pbx.in_dialog("ACK", callid, totag, 10)
        c.wait("call.connected", id=inc["id"])
        media = Media("127.0.0.1", inc["media"])
        level, n = audio_roundtrip(media, 1.0)
        assert level > 500, level
        # The app pauses (iOS restarts its audio when answering on the lock
        # screen) and continues its timestamps: the gateway must follow.
        # While nothing comes from the PBX (silence, a call ringing out) the
        # gateway keeps the app's path heard: the app fails over after 600 ms.
        pbx.mute = True
        time.sleep(0.1)
        media.recv_all()
        probes, gaps, last = 0, [], time.time()
        end = last + 1.0
        while time.time() < end:
            for ptype, pt in media.recv_all():
                if ptype in (1, 2):
                    gaps.append(time.time() - last)
                    last = time.time()
                    probes += ptype == 2
            time.sleep(0.005)
        gaps.append(time.time() - last)
        print(f"silent PBX: {probes} keepalive probes, longest gap {max(gaps) * 1000:.0f} ms")
        assert probes >= 3 and max(gaps) < 0.35, (probes, gaps)
        pbx.mute = False
        level2, _ = audio_roundtrip(media, 1.0, ts=50 * 320)
        print(f"audio after a 1 s pause with continued timestamps: echo rms {level2:.0f}")
        # Wi-Fi stalls: 100 ms runs arrive late and together. The gateway plays
        # them after all (its delay grows) instead of dropping them.
        level3, _ = audio_roundtrip(media, 3.0, ts=100 * 320, stalls=((40, 5), (100, 5)))
        assert level3 > 500, level3
        # A PBX stream that pauses (announcements, silence suppression): the
        # app's timestamps must jump over each pause, or everything after one
        # reaches the app's playout late.
        pbx.dtx = True
        enc, steps, last = Opus(16000), [], None
        t0, ts = time.time(), 250 * 320
        for i, frame in enumerate(tone_frames(2.0)):
            media.send_audio(ts, enc.encode(frame))
            ts += 320
            while time.time() < t0 + (i + 1) * 0.02:
                for ptype, pt in media.recv_all():
                    if ptype == 1:
                        t = struct.unpack(">I", pt[:4])[0]
                        if last is not None:
                            steps.append((t - last) % 2**32 // 320)
                        last = t
                time.sleep(0.002)
        pbx.dtx = False
        pauses = [s for s in steps if s > 1]
        assert len(pauses) >= 3 and all(9 <= s <= 12 for s in pauses), steps
        print(f"PBX pauses carried to the app: {len(pauses)} jumps of {sorted(set(pauses))} frames: ok")
        assert level2 > 500, level2
        pbx.in_dialog("BYE", callid, totag, 11)
        e = c.wait("call.ended", id=inc["id"])
        assert e["reason"] == "remote", e
        print(f"incoming call: ringing on ack, answered, echo rms {level:.0f}, remote BYE: ok")
        log.flush()
        time.sleep(0.2)
        stats = re.findall(r"jitter buffer stretched (\d+) shrunk (\d+) peak (\d+)",
                           open(os.path.join(tmp, "gateway.log")).read())[-1]
        assert int(stats[0]) >= 1 and int(stats[2]) <= 16, stats
        codecs = re.findall(r"pbx codec (\S+)", open(os.path.join(tmp, "gateway.log")).read())
        assert codecs == [codec, codec], codecs
        print(f"Wi-Fi stalls: jitter buffer stretched {stats[0]}, shrunk {stats[1]}, peak {stats[2]} frames: ok")

        # incoming call cancelled because another phone answered
        callid = "in2@pbx"
        pbx.invite_gateway(callid)
        inc = c.wait("call.incoming")
        pbx.in_dialog("CANCEL", callid, None, 10, branch=pbx.inv_branch, extra='Reason: SIP;cause=200;text="Call completed elsewhere"\r\n')
        pbx.wait("response", code=487)
        e = c.wait("call.ended", id=inc["id"])
        assert e["reason"] == "answered-elsewhere", e
        print("incoming call cancelled (answered elsewhere): ok")

        # reconnect during a ringing call re-sends call.incoming
        callid = "in3@pbx"
        pbx.invite_gateway(callid)
        inc = c.wait("call.incoming")
        c.close()
        c = Client(pairing)
        c.send({"t": "hello", "app": "test"})
        again = c.wait("call.incoming")
        assert again["id"] == inc["id"]
        c.send({"t": "call.end", "id": inc["id"]})
        pbx.wait("response", code=486)
        print("reconnect re-sends call.incoming; reject -> 486: ok")
        c.close()

        # persistence: restart, the message is still there
        gw.terminate()
        gw.wait(5)
        gw = subprocess.Popen([GW, "run", "-c", conf], stderr=log)
        pbx.wait("registered")
        c = Client(pairing)
        c.send({"t": "hello", "app": "test"})
        c.send({"t": "msg.sync", "after": 0})
        b = c.wait("msg.batch")
        assert any(i["body"] == "hello 你好" for i in b["items"]), b
        print("messages survive restart: ok")
        c.close()

        # The assistant (§9): the gateway passes `ai.` messages between it and the apps.
        def pair(name):
            return Pairing(subprocess.check_output([GW, "pair", "-c", conf, "--name", name], text=True).strip())
        app, old, helper = Client(pairing), Client(pair("Old app")), pair("Assistant")
        app.send({"t": "hello", "app": "test", "wants": ["calls", "ai"]})
        assert app.wait("state")["agent"] is False
        old.send({"t": "hello", "app": "test"})
        old.wait("state")
        app.send({"t": "ai.sync"})
        app.wait("ai.offline")
        agent = Client(helper)
        agent.send({"t": "hello", "wants": ["agent"]})
        assert agent.wait("state")
        assert app.wait("state")["agent"] is True and old.wait("state")["agent"] is True
        app.send({"t": "ai.new", "job": "j1", "request": "订位 🍣", "device": "forged"})
        got = agent.wait("ai.new")
        assert got["request"] == "订位 🍣" and got["device"] == pairing.device.hex(), got
        old.send({"t": "ai.sync"})
        other = agent.wait("ai.sync")["device"]
        assert other == old.p.device.hex()
        agent.send({"t": "ai.sample", "device": got["device"], "voice": "x"})
        agent.send({"t": "ai.push", "id": "j1", "title": "店", "body": "?", "kind": "question", "question": 1})
        agent.send({"t": "ai.push", "id": 5})
        agent.send({"t": "ai.job", "job": "j1", "text": "x" * 15000})
        m = app.wait("ai.sample")
        assert "device" not in m and app.wait("ai.job")["job"] == "j1"
        agent.send({"t": "ai.me", "device": other})
        assert old.recv()["t"] == "ai.me"  # and not the job before it: this app did not ask for `ai`
        # One assistant: the newest.
        second = pair("Second assistant")
        newer = Client(second)
        newer.send({"t": "hello", "wants": ["agent"]})
        newer.wait("state")
        try:
            while agent.recv():
                pass
            raise AssertionError("two assistants connected")
        except ConnectionError:
            pass
        app.send({"t": "ai.sync"})
        assert newer.wait("ai.sync")["device"] == got["device"]
        # Revoking one ends its session at once.
        subprocess.check_call([GW, "revoke", "-c", conf, second.device.hex()], stdout=subprocess.DEVNULL)
        try:
            while newer.recv():
                pass
            raise AssertionError("a revoked device stays connected")
        except ConnectionError:
            pass
        app.send({"t": "ai.sync"})
        app.wait("ai.offline")
        agent = Client(helper)
        agent.send({"t": "hello", "wants": ["agent"]})
        while not app.wait("state")["agent"]:
            pass
        agent.close()
        while app.wait("state")["agent"]:
            pass
        app.close()
        old.close()
        print("assistant messages: ok")

        # A pending pairing (LuCI's "Add device") is saved only when the app connects.
        def devices():
            return json.loads(subprocess.check_output([GW, "devices", "-c", conf, "--json"], text=True))
        before = len(devices())
        p = json.loads(subprocess.check_output([GW, "pair", "-c", conf, "--name", "Pending", "--json", "--pending"], text=True))
        assert re.fullmatch(r"[0-9a-f]{32}", p["id"]) and len(devices()) == before, p
        wrong = Pairing(p["uri"])
        wrong.psk = b"\1" * 32
        try:
            Client(wrong)
            raise AssertionError("wrong psk accepted for a pending pairing")
        except (AssertionError, ConnectionError) as e:
            if "accepted" in str(e):
                raise
        assert len(devices()) == before
        c = Client(Pairing(p["uri"]))
        c.send({"t": "hello", "app": "test"})
        c.wait("state")
        assert p["id"] in [d["id"] for d in devices()]
        c.close()
        c = Client(Pairing(p["uri"]))  # now an ordinary paired device
        c.send({"t": "hello", "app": "test"})
        c.wait("state")
        c.close()
        print("pending pairing confirmed on first connect: ok")

        # A pairing without any address the app could use is refused.
        bare = os.path.join(tmp, "bare.conf")
        with open(bare, "w") as f:
            f.write(f"state_dir={tmp}/bare\nsip_server=127.0.0.1:15060\nsip_user=hedy\nsip_password=x\n"
                    "control_listen=127.0.0.1:17788\ndirect=\n")
        r = subprocess.run([GW, "pair", "-c", bare, "--name", "X"], capture_output=True, text=True)
        assert r.returncode != 0 and "no address" in r.stderr, r
        print("pairing without a direct address or relay refused: ok")
        ok = True
    finally:
        gw.terminate()
        try:
            gw.wait(5)
        except subprocess.TimeoutExpired:
            gw.kill()
        pbx.stop = True
        time.sleep(0.2)
        pbx.sock.close(), pbx.rtp.close()
        log.close()
        if not ok:
            print(open(os.path.join(tmp, "gateway.log")).read()[-6000:])
    print("local end-to-end: ok")


if __name__ == "__main__":
    main(["0"])
    main(["118 L16/16000", "0"])
