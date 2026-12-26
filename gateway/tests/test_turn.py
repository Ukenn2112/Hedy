"""A call whose media goes over TURN, on a gateway with two lines: they are cut in the middle of it.

    python test_turn.py            # needs only this machine: fake PBX, relay service and TURN server
    python test_turn.py ../ios/HedyKit/.build/debug/hedy-cli     # the app's code instead of our client; -v: the gateway's log
    --l16: with a PBX that takes L16/16000 instead of PCMU only

The lines are this machine's loopback and LAN addresses; the servers ignore one of them to cut it. While one line is
left no frame may be missing, whichever it is, and a line that comes back has to be used again."""

import base64, contextlib, hashlib, json, os, re, socket, ssl, struct, subprocess, sys, tempfile, threading, time, types, uuid

sys.path.insert(0, os.path.dirname(__file__))
from fake_turn import PASS, USER, FakeTurn  # noqa: E402
from hedy_client import VOICE, Client, Media, Opus, Pairing  # noqa: E402
from test_local import GW, PASSWORD, FakePBX, rms, tone_frames  # noqa: E402
from turn_client import TurnMedia  # noqa: E402


class FakeRelay(threading.Thread):
    """TLS: hands out TURN credentials and holds the gateway's WebSocket, answering its pings. From an address in `dead`
    it takes connections but says nothing, as a proxy in front of a dead line may."""

    def __init__(self, turn_port, tmp, dead):
        super().__init__(daemon=True)
        self.cert, key = os.path.join(tmp, "c.pem"), os.path.join(tmp, "k.pem")
        subprocess.check_call(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", key, "-out", self.cert, "-days", "2",
                               "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost"], stderr=subprocess.DEVNULL)
        self.ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.ctx.load_cert_chain(self.cert, key)
        self.k = socket.create_server(("0.0.0.0", 0))
        self.port, self.turn_port, self.dead, self.sockets = self.k.getsockname()[1], turn_port, dead, []
        self.start()

    def run(self):
        while True:
            c, a = self.k.accept()
            threading.Thread(target=self.serve, args=(c, a[0]), daemon=True).start()

    def serve(self, c, ip):
        try:
            if ip in self.dead:
                time.sleep(60)
            t = self.ctx.wrap_socket(c, server_side=True)
            head = b""
            while b"\r\n\r\n" not in head:
                head += t.recv(4096) or b"\r\n\r\n"
            if head.startswith(b"POST"):
                body = json.dumps({"iceServers": [{"urls": [f"turn:127.0.0.1:{self.turn_port}?transport=udp"],
                                                                                 "username": USER, "credential": PASS}]}).encode()
                t.sendall(b"HTTP/1.1 201 Created\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % len(body) + body)
                t.close()
                return
            k = re.search(rb"Sec-WebSocket-Key: (\S+)", head).group(1)
            accept = base64.b64encode(hashlib.sha1(k + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest())
            t.sendall(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " + accept + b"\r\n\r\n")
            self.sockets.append((time.time(), ip))
            while d := t.recv(4096):
                if ip not in self.dead and d[0] == 0x89:
                    n, mask = d[1] & 0x7F, d[2:6]
                    t.sendall(bytes([0x8A, n]) + bytes(x ^ mask[i & 3] for i, x in enumerate(d[6:6 + n])))
        except OSError:
            pass


class Phone(threading.Thread):
    """The app: sends a tone, keeps every timestamp it hears, and takes the gateway's addresses as they come."""

    def __init__(self, client, media, turn, call):
        super().__init__(daemon=True)
        self.c, self.m, self.turn, self.call = client, media, turn, call
        self.first = self.second = None
        self.heard, self.pcm, self.moved, self.stop, self.error = [], [], [], False, None

    def addresses(self, m):
        if m["t"] == "relay.candidate":
            self.first = m["addr"]
        elif m["t"] == "relay.standby":
            self.second = m["addr"]
        else:
            return
        self.moved.append((time.time(), m["t"], m["addr"]))
        self.turn.set_peers([a for a in dict.fromkeys((self.first, self.second)) if a])

    def run(self):
        try:
            enc, dec, tone = Opus(16000), Opus(16000), [f for f in tone_frames(1)]
            t0, i = time.time(), 0
            while not self.stop:
                if m := self.c.recv(0.0005):
                    self.addresses(m)
                self.m.send_audio(i * 320, enc.encode(tone[i % 50]))
                i += 1
                while time.time() < t0 + i * 0.02:
                    for kind, pt in self.m.recv_all():
                        if kind == 1:
                            self.heard.append((time.time(), struct.unpack(">I", pt[:4])[0]))
                            self.pcm.extend(dec.decode(pt[5:]))
                        elif kind == 2:
                            self.m.send(3, pt)
        except Exception as e:  # noqa: BLE001
            self.error = e

    def missing(self, since, until=None):
        ts = [s for t, s in self.heard if since <= t < (until or time.time())]
        known = {s for _, s in self.heard}  # what a slow line still delivers may be older than what came before `since`
        return sum(s not in known for s in range(min(ts), max(ts) + 1, 320))

    def longest_gap(self, since):
        t = [x for x, _ in self.heard if x >= since] + [time.time()]
        return max(b - a for a, b in zip(t, t[1:]))


def until(what, cond, timeout=10.0):
    end = time.time() + timeout
    while time.time() < end:
        if cond():
            return
        time.sleep(0.02)
    raise AssertionError(f"not in time: {what}")


def lan_address():
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as k:
        k.connect(("192.0.2.1", 9))  # sends nothing
        return k.getsockname()[0]


@contextlib.contextmanager
def rig():
    """A gateway with two lines, registered, with relay credentials."""
    tmp = tempfile.mkdtemp(prefix="hedy-turn-")
    lines = ["127.0.0.1", lan_address()]
    fake = FakeTurn()
    dead = fake.dead
    relay = FakeRelay(fake.port, tmp, dead)
    conf, logfile = os.path.join(tmp, "gateway.conf"), os.path.join(tmp, "gateway.log")
    with open(conf, "w") as f:
        f.write(f"name=Test\nstate_dir={tmp}/state\nsip_server=127.0.0.1:15060\nsip_user=hedy\nsip_password={PASSWORD}\nsip_port=15070\n"
                f"rtp_port=17790\nmedia_port=17789\ncontrol_listen=127.0.0.1:17788\ndirect=127.0.0.1:17788\nstatus_file=\n"
                f"relay=https://localhost:{relay.port}\nlines={",".join(lines)}\n")
    pair = lambda: subprocess.check_output([GW, "pair", "-c", conf, "--name", "T"], text=True, stderr=subprocess.DEVNULL).strip()  # noqa: E731
    first = pair()
    pbx = FakePBX(["118 L16/16000", "0"] if "--l16" in sys.argv else ["0"])
    pbx.start()
    gw = subprocess.Popen([GW, "run", "-c", conf], stderr=open(logfile, "w"), env=os.environ | {"SSL_CERT_FILE": relay.cert})
    log = lambda: open(logfile).read()  # noqa: E731
    ok = False
    try:
        pbx.wait("registered")
        until("credentials and relay", lambda: "credentials ready" in log() and relay.sockets)
        yield types.SimpleNamespace(tmp=tmp, lines=lines, fake=fake, dead=dead, relay=relay, pair=pair, uri=first, pbx=pbx, log=log)
        ok = True
    finally:
        gw.terminate()
        pbx.stop = True
        if not ok or "-v" in sys.argv:
            print(log()[-12000:])


def with_our_client():
    with rig() as x:
        lines, fake, dead, relay, pbx, log = x.lines, x.fake, x.dead, x.relay, x.pbx, x.log
        c = Client(Pairing(x.uri))
        c.send({"t": "hello", "app": "test", "wants": ["calls"]})
        c.wait("state")
        cid = str(uuid.uuid4()).upper()
        c.send({"t": "call.dial", "id": cid, "to": "600"})
        got = []
        while (m := c.recv(5))["t"] != "call.media":
            got.append(m)
        media = m["media"]
        turn = TurnMedia(media["turn"])
        fake.spared.add(turn.k.getsockname()[1])
        c.send({"t": "relay.candidate", "id": cid, "addr": turn.addr})
        voice = Media("127.0.0.1", media)
        voice.sock = turn
        phone = Phone(c, voice, turn, cid)
        for m in got:
            phone.addresses(m)
        phone.start()
        until("both lines", lambda: phone.first and phone.second and phone.first != phone.second and len(turn.copies) == 2)
        line_of = lambda addr: fake.by_relayed[int(addr.rpartition(":")[2])][0]  # noqa: E731
        time.sleep(1.5)
        a, b = list(turn.copies.values())
        assert abs(a - b) < 40 and min(a, b) > 40, turn.copies
        assert {line_of(phone.first), line_of(phone.second)} == set(lines)
        assert fake.tos == {VOICE}, fake.tos
        print("every packet comes over both lines, with the priority of voice: ok", turn.copies)

        # either line dies, first the one that carries the control connection: nothing is missing, control moves,
        # an app that knows only the first address is told the one that works
        for _ in range(2):
            t, gone = time.time(), relay.sockets[-1][1]
            dead.add(gone)
            until("control over the other line", lambda: relay.sockets[-1][1] != gone)
            control = relay.sockets[-1][0] - t
            until("the first address on the other line", lambda: line_of(phone.first) != gone)
            time.sleep(1.5)
            assert phone.missing(t) == 0, phone.missing(t)
            assert control < 7, control
            print(f"line {lines.index(gone)} dead: no frame missing, longest gap {phone.longest_gap(t) * 1000:.0f} ms, control after {control:.1f} s: ok")
            t = time.time()
            dead.discard(gone)
            until("both lines again", lambda: phone.first and phone.second and {line_of(phone.first), line_of(phone.second)} == set(lines), 15)
            print(f"  both lines again {time.time() - t:.1f} s after it is back")
            time.sleep(1)

        # both, for 4 s
        t = time.time()
        dead.update(lines)
        time.sleep(4)
        dead.clear()
        until("sound after the outage", lambda: phone.heard[-1][0] > t + 4.05, 15)
        print(f"both lines dead for 4 s: sound again {next(x for x, _ in phone.heard if x > t + 3.9) - t - 4:.1f} s after they are back: ok")
        until("both lines again", lambda: {line_of(phone.first), line_of(phone.second)} == set(lines) and all(phone.turn.fresh(a) for a in (phone.first, phone.second)), 15)

        # a line gets very slow, and then it is the only one: used as it is, not opened again and again
        slow, quick = lines
        for _ in range(5):  # a line that nobody heard in the outage is opened again a little later
            addresses, n = (phone.first, phone.second), log().count("opening it again")
            time.sleep(3)
            if (phone.first, phone.second) == addresses and log().count("opening it again") == n:
                break
        fake.slow[slow] = 1.2
        t = time.time()
        time.sleep(6)
        assert (phone.first, phone.second) == addresses and phone.missing(t) == 0, (addresses, phone.first, phone.second, phone.missing(t))
        dead.add(quick)
        time.sleep(8)
        assert log().count("opening it again") == n + 1, "only the dead one"
        assert phone.missing(t) == 0, phone.missing(t)
        dead.clear(), fake.slow.clear()
        print(f"a line that takes 1.2 s longer, then alone: no frame missing, longest gap {phone.longest_gap(t) * 1000:.0f} ms: ok")
        until("both lines again", lambda: {line_of(phone.first), line_of(phone.second)} == set(lines) and all(phone.turn.fresh(a) for a in (phone.first, phone.second)), 15)

        # only the way out of a line is dead
        time.sleep(1.5)  # for what the slow line still had on its way
        t, n = time.time(), log().count("opening it again")
        fake.mute.add(quick)
        until("the half-dead line is noticed", lambda: log().count("opening it again") > n, 8)
        fake.mute.clear()
        time.sleep(0.5)
        assert phone.missing(t) == 0
        until("both lines again", lambda: {line_of(phone.first), line_of(phone.second)} == set(lines) and all(phone.turn.fresh(a) for a in (phone.first, phone.second)), 15)
        print("the way out of a line dead: noticed, no frame missing: ok")

        # the app's own network changes: a new allocation, so a new address for the gateway
        t = time.time()
        fresh = TurnMedia(media["turn"])
        fake.spared.add(fresh.k.getsockname()[1])
        fresh.set_peers([phone.first, phone.second])
        phone.turn = voice.sock = fresh
        fake.refuse = 2  # the server is busy for a moment: asked again, and nothing is closed for it
        c.send({"t": "relay.candidate", "id": cid, "addr": fresh.addr})
        until("sound at the new address", lambda: len(fresh.copies) == 2, 5)
        print(f"the app's address changed: sound from both lines after {time.time() - t:.2f} s: ok")
        # and back to an address it had before: the same channel again
        c.send({"t": "relay.candidate", "id": cid, "addr": turn.addr})
        time.sleep(0.5)
        c.send({"t": "relay.candidate", "id": cid, "addr": fresh.addr})
        time.sleep(0.5)
        assert all(fresh.fresh(a) for a in (phone.first, phone.second)) and "failed (400)" not in log()
        assert phone.error is None, phone.error
        level = rms(phone.pcm[-16000:])
        assert level > 2000, level
        # the assistant's second way to its model
        echo = socket.create_server(("127.0.0.1", 0))

        def serve_echo():
            k, _ = echo.accept()
            while d := k.recv(65536):
                k.sendall(d)
            k.close()

        threading.Thread(target=serve_echo, daemon=True).start()
        helper = Client(Pairing(x.pair()))
        helper.send({"t": "hello", "app": "hedy-agent", "wants": ["agent"], "forward": f"localhost:{echo.getsockname()[1]}"})
        way = ("127.0.0.1", helper.wait("forward")["port"])
        blob = os.urandom(300_000)
        with socket.create_connection(way, 5) as k:
            threading.Thread(target=k.sendall, args=(blob,), daemon=True).start()
            back = b""
            while len(back) < len(blob):
                back += k.recv(65536)
        assert back == blob
        helper.close()
        time.sleep(0.3)
        with socket.create_connection(way, 5) as k:  # nobody there whose computer it could be
            k.settimeout(3)
            assert k.recv(1) == b""
        print("the assistant's way through the gateway: ok")
        phone.stop = True
        phone.join()
        c.send({"t": "call.end", "id": cid})
        pbx.wait("bye")
        until("the allocations are released", lambda: phone.first and int(phone.first.rpartition(":")[2]) not in fake.by_relayed, 3)
        assert "does not reach the internet any more" in log()
        stats = re.search(r"media stats: .*", log()).group(0)
        print(stats)
        assert int(re.search(r" bad (\d+)", stats).group(1)) == 0
        print("two lines: ok")


def with_the_app(cli):
    """The same with the app's own code (`swift build` makes hedy-cli)."""
    with rig() as x:
        env = os.environ | {"CFFIXED_USER_HOME": x.tmp}
        subprocess.check_call([cli, "pair", x.uri], env=env, stdout=subprocess.DEVNULL)
        app = subprocess.Popen([cli, "dial", "600", "--relay-only", "--seconds", "24"], env=env, stdout=subprocess.PIPE, text=True)
        # its media sockets share the loopback address with one of the lines
        until("the app's allocation", lambda: len(x.fake.alloc) == 3)
        addresses = [int(p) for p in re.findall(r"relayed address 127.0.0.1:(\d+)", x.log())]
        x.fake.spared.update(a[1] for a, d in x.fake.alloc.items() if d["relayed"] not in addresses)
        time.sleep(3)
        for line in x.lines:
            x.dead.add(line)
            time.sleep(5)
            x.dead.discard(line)
            time.sleep(4)
        out = app.communicate(timeout=30)[0]
        media = re.search(r"media: sent=(\d+) received=(\d+) lost=(\d+) late=(\d+).*rms=([\d.]+)", out)
        print(media.group(0))
        sent, received, late = (int(media.group(i)) for i in (1, 2, 4))
        assert sent > 1100 and sent - received <= 2 and late == 0 and float(media.group(5)) > 0.05, out
        # Not lost on the way: the player conceals a frame or two while it settles on its delay, without any cut as well.
        assert int(media.group(3)) <= 5, out
        print("two lines with the app's code: ok")


if __name__ == "__main__":
    apps = [a for a in sys.argv[1:] if not a.startswith("-")]
    with_the_app(apps[0]) if apps else with_our_client()
