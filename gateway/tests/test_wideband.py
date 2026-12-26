"""What the gateway does to the sound, measured with a PBX that takes PCMU only and with one that takes L16/16000.

    python tests/test_wideband.py          # needs only this machine

Sound between 4 and 7 kHz has to come through an L16 call in both directions, nothing may appear where nothing was sent (aliases, images), and
levels and delay have to be the same with both codecs. Also the choice of the codec, in calls both ways and in re-INVITEs."""

import contextlib, math, os, random, re, struct, subprocess, sys, tempfile, time, uuid  # noqa: E401

sys.path.insert(0, os.path.dirname(__file__))
from hedy_client import Client, Media, Opus, Pairing  # noqa: E402
from test_local import GW, PASSWORD, RTP, FakePBX, hget  # noqa: E402

RATE, FRAME, N = 16000, 320, 1024
L16 = "118 L16/16000"


# ---- sound ----

def fft(x):
    if len(x) == 1:
        return x
    a, b = fft(x[::2]), fft(x[1::2])
    n = len(x)
    t = [complex(math.cos(2 * math.pi * k / n), -math.sin(2 * math.pi * k / n)) * b[k] for k in range(n // 2)]
    return [a[k] + t[k] for k in range(n // 2)] + [a[k] - t[k] for k in range(n // 2)]


def spectrum(pcm, rate):
    """Mean power by frequency: [(Hz, power)]; the sum is the mean square of the samples."""
    window = [0.5 - 0.5 * math.cos(2 * math.pi * i / N) for i in range(N)]
    total, count = [0.0] * (N // 2), 0
    for at in range(0, len(pcm) - N, N // 2):
        s = fft([complex(v * w) for v, w in zip(pcm[at:at + N], window)])
        total = [t + abs(c) ** 2 for t, c in zip(total, s)]
        count += 1
    return [(k * rate / N, 2 * t / count / N / (N * 0.375)) for k, t in enumerate(total)]


def band(spec, low, high):
    return 10 * math.log10(sum(p for f, p in spec if low <= f < high) + 1e-3)


def speech(seconds, low, high, level, rate=RATE):
    """What Opus is made for, between two frequencies: a voice (harmonics of a wavering 140 Hz) if they are low, else a hiss, both in syllables."""
    rng, voiced = random.Random(5), low < 1000
    tones = [(f / 140 if voiced else f, 300 / f if voiced else 1, rng.uniform(0, 6.3)) for f in range(-(-low // 140) * 140 if voiced else low, high, 140 if voiced else 37)]
    out, phase = [], 0.0
    for i in range(int(seconds * rate)):
        t = i / rate
        phase += 2 * math.pi * (140 * (1 + 0.05 * math.sin(2 * math.pi * 1.7 * t)) if voiced else 1) / rate
        out.append((0.55 + 0.45 * math.sin(2 * math.pi * 4 * t)) * sum(a * math.sin(phase * f + p) for f, a, p in tones))
    scale = level / math.sqrt(sum(v * v for v in out) / len(out))
    return [v * scale for v in out]


def pcm16(x):
    return [max(-32768, min(32767, round(v))) for v in x]


def ulaw(v):
    s = min(abs(v), 32635) + 132
    e = s.bit_length() - 8
    return ~((v < 0) << 7 | e << 4 | s >> (e + 3) & 15) & 255


def unlaw(b):
    b = ~b & 255
    v = (((b & 15) << 3) + 132 << (b >> 4 & 7)) - 132
    return -v if b & 128 else v


assert all(abs(unlaw(ulaw(v)) - v) <= max(8, abs(v) / 16) for v in range(-32000, 32000, 7))


# ---- the gateway between a PBX and an app ----

@contextlib.contextmanager
def rig(formats):
    tmp = tempfile.mkdtemp(prefix="hedy-wide-")
    conf, logfile = os.path.join(tmp, "gateway.conf"), os.path.join(tmp, "gateway.log")
    with open(conf, "w") as f:
        f.write(f"name=Test\nstate_dir={tmp}/state\nsip_server=127.0.0.1:15060\nsip_user=hedy\nsip_password={PASSWORD}\nsip_port=15070\nrtp_port=17790\n"
                "media_port=17789\ncontrol_listen=127.0.0.1:17788\ndirect=127.0.0.1:17788\nstatus_file=\n")
    uri = subprocess.check_output([GW, "pair", "-c", conf, "--name", "T"], text=True, stderr=subprocess.DEVNULL).strip()
    pbx = FakePBX(formats)
    pbx.start()
    gw = subprocess.Popen([GW, "run", "-c", conf, "-v"], stderr=open(logfile, "w"))
    ok = False
    try:
        pbx.wait("registered")
        c = Client(Pairing(uri))
        c.send({"t": "hello", "app": "test"})
        c.wait("state")
        yield pbx, c, lambda: open(logfile).read()
        ok = True
    finally:
        gw.terminate()
        gw.wait(5)
        pbx.stop = True
        time.sleep(0.2)
        pbx.sock.close(), pbx.rtp.close()
        if not ok:
            print(open(logfile).read()[-5000:])


def dial(pbx, c):
    cid = str(uuid.uuid4()).upper()
    c.send({"t": "call.dial", "id": cid, "to": "600"})
    media = Media("127.0.0.1", c.wait("call.media", id=cid)["media"])
    pbx.wait("invite")
    c.wait("call.connected", id=cid)
    return cid, media


class Leg:
    """The PBX's end of the sound: keeps what comes, and sends `sound` with the packet clock of `run`."""

    def __init__(self, pbx):
        self.pbx, self.packets, self.to = pbx, [], None
        self.seq, self.ts = 100, 5000
        pbx.on_rtp = self.packet

    def packet(self, d, addr):
        self.to = addr
        self.packets.append((time.time(), d[1] & 0x7F, *struct.unpack(">HII", d[2:12]), d[12:]))

    def send(self, pt, samples):
        payload = struct.pack(f">{len(samples)}h", *samples) if pt else bytes(map(ulaw, samples))
        self.pbx.rtp.sendto(struct.pack(">BBHII", 0x80, pt, self.seq, self.ts, 77) + payload, self.to)
        self.seq, self.ts = self.seq + 1, self.ts + len(samples)

    def heard(self):
        """[(sample rate, samples)] of the audio packets."""
        return [(RATE, struct.unpack(f">{len(p[5]) // 2}h", p[5])) if p[1] != 0 else (8000, tuple(map(unlaw, p[5]))) for p in self.packets if p[1] != 101]


def run(media, leg, up, down, pt, then=lambda ms: None):
    """Send `up` from the app and `down` from the PBX (16 kHz; for PCMU, one that knows only 8 kHz) at the same time. Returns what the app hears.
    `then` is called before each frame."""
    enc, dec, heard = Opus(RATE), Opus(RATE), []
    enc.lib.opus_encoder_ctl(__import__("ctypes").c_void_p(enc.enc), 4002, 28000)  # the bit rate of the app
    size = FRAME if pt else FRAME // 2
    t0 = leg.began = time.time()
    for i in range(len(up) // FRAME):
        then(20 * i)
        media.send_audio(i * FRAME, enc.encode(up[i * FRAME:(i + 1) * FRAME]))
        if leg.to:
            leg.send(pt, down[i * size:(i + 1) * size])
        while time.time() < t0 + (i + 1) * 0.02:
            for kind, d in media.recv_all():
                if kind == 1:
                    heard.append((struct.unpack(">I", d[:4])[0], dec.decode(d[5:])))
    return heard


def onset(pcm, rate):
    """When the sound begins, in ms."""
    return next(i for i, v in enumerate(pcm) if abs(v) > 1500) * 1000 / rate


def sound(formats, pt):
    """The spectra of both directions with low and high sound together, and with each alone."""
    rate, out = RATE if pt else 8000, {}
    with rig(formats) as (pbx, c, log):
        for name, parts in (("both", ((300, 3300), (4300, 6900))), ("low", ((300, 3300),)), ("high", ((4300, 6900),))):
            cid, media = dial(pbx, c)
            leg = Leg(pbx)
            # 0.3 s of silence, then sound
            up, down = ([0] * (3 * r // 10) + pcm16([sum(v) for v in zip(*(speech(2.2, lo, hi, 2500, r) for lo, hi in parts if hi < r / 2))] or [0] * int(2.2 * r)) for r in (RATE, rate))
            heard = run(media, leg, up, down, pt)
            c.send({"t": "call.end", "id": cid})
            pbx.wait("bye")
            rates = {r for r, _ in leg.heard()}
            assert rates == {rate}, rates
            gaps = [(b[3] - a[3]) % 2**32 for a, b in zip(leg.packets, leg.packets[1:])]
            assert set(gaps) == {rate // 50}, set(gaps)  # the packet clock
            ups, downs = [v for _, f in leg.heard() for v in f], [v for _, f in heard for v in f]
            out[name] = {"up": (spectrum(ups[rate // 2:], rate), spectrum(up[RATE // 2:], RATE)),
                         "down": (spectrum(downs[RATE // 2:], RATE), spectrum(down[rate // 2:], rate))}
            if name != "high":
                at = onset(ups, rate)  # up: on the clock, for the PBX hears silence before the app has begun to speak
                audio = [p for p in leg.packets if p[1] != 101]
                out[name]["delay"] = (audio[int(at / 20)][0] - leg.began) * 1000 + at % 20 - onset(up, RATE), onset(downs, RATE) - onset(down, rate)
        assert log().count(f"pbx codec {'L16/16000' if pt else 'PCMU/8000'}") == 3, log()
    return out


def contents():
    wide, narrow = sound([L16, "0"], 118), sound(["0"], 0)
    for way in ("up", "down"):
        got, sent = wide["both"][way]
        for lo, hi in ((300, 3300), (4300, 5600), (5600, 6900)):
            loss = band(sent, lo, hi) - band(got, lo, hi)
            print(f"L16 {way:4} {lo}-{hi} Hz: {loss:+.1f} dB lost")
            assert abs(loss) < 3, loss
        # low sound alone: no images above it. High sound alone: nothing below it
        images = band(wide["low"][way][0], 300, 3300) - band(wide["low"][way][0], 4300, 7900)
        below = band(wide["high"][way][0], 4300, 6900) - band(wide["high"][way][0], 300, 3300)
        print(f"L16 {way:4} what was not sent: {images:.0f} dB below the sound above it, {below:.0f} dB below it")
        assert images > 25 and below > 15, (images, below)
        change = band(wide["low"][way][0], 300, 3300) - band(narrow["low"][way][0], 300, 3300)
        delays = wide["low"]["delay"][way == "down"], narrow["low"]["delay"][way == "down"]
        print(f"L16 against PCMU, {way:4}: level {change:+.1f} dB, delay {delays[0]:.1f} and {delays[1]:.1f} ms")
        assert abs(change) < 1, change
        assert abs(delays[0] - delays[1]) < 5, delays
    # PCMU: the app's high sound must not come back as low sound, nor the PBX's low sound as high sound
    alias = band(narrow["low"]["up"][0], 300, 3700) - band(narrow["high"]["up"][0], 300, 3700)
    images = band(narrow["low"]["down"][0], 300, 3300) - band(narrow["low"]["down"][0], 4300, 7900)
    print(f"PCMU: high sound of the app {alias:.0f} dB down as an alias, images toward the app {images:.0f} dB down")
    assert alias > 25 and images > 40, (alias, images)


def choices():
    """Which codec it settles for."""
    def media_line(sdp):
        return re.search(r"m=audio \d+ RTP/AVP ([\d ]+)", sdp).group(1), re.findall(r"a=rtpmap:(\d+ \S+)", sdp)

    with rig([L16, "0"]) as (pbx, c, log):
        for formats, codec in (([L16, "0"], "118"), (["0", L16], "118"), (["0", "97 L16/16000"], "97"), (["9 G722/8000", "97 l16/16000/1"], "97"), (["0"], "0"),
                               (["0", "96 L16/8000"], "0"), (["0", "96 L16/16000/2"], "0"), (["9 G722/8000"], None), (["96 L16/44100"], None)):
            callid = uuid.uuid4().hex
            pbx.invite_gateway(callid, formats)
            if codec is None:
                pbx.wait("response", code=488)
                continue
            inc = c.wait("call.incoming")
            c.send({"t": "call.answer", "id": inc["id"]})
            r = pbx.wait("response", code=200)
            line, maps = media_line(r[3])
            assert line == f"{codec} 101" and maps == [f"{codec} {'L16/16000' if codec != '0' else 'PCMU/8000'}", "101 telephone-event/8000"], (formats, r[3])
            totag = re.search(r"tag=([^;>]+)", hget(r[2], "To")).group(1)
            pbx.in_dialog("ACK", callid, totag, 10)

            def again(formats, cseq):
                pbx.in_dialog("INVITE", callid, totag, cseq, body=pbx.sdp(formats, cseq) if formats else "")
                e = pbx.wait("response")
                pbx.in_dialog("ACK", callid, totag, cseq)
                return media_line(e[3])[0] if e[1] == 200 else e[1]
            # The codec stays while the other side offers it, whatever else it offers, and when it leaves the offer to the gateway.
            assert again([L16, "0"], 11) == ("118 101" if codec != "0" else "0 101")
            assert again(None, 12) == ("118 101" if codec != "0" else "0 101")
            assert again(["9 G722/8000"], 13) == 488
            assert again([L16], 14) == "118 101"
            assert again(["0"], 15) == "0 101"
            pbx.in_dialog("BYE", callid, totag, 16)
            c.wait("call.ended", id=inc["id"])
            pbx.wait("response", code=200)
        # Its own number for keys, none at all, and one that is not a number: never two codecs with one number.
        for offer, answer in (("0 101 96|101 L16/16000|96 telephone-event/8000", "101 96"), ("0 101|101 L16/16000", "101"), ("0|356 telephone-event/8000", "0")):
            line, *maps = offer.split("|")
            pbx.sdp = lambda *a, body=f"v=0\r\nc=IN IP4 {RTP[0]}\r\nm=audio {RTP[1]} RTP/AVP {line}\r\n" + "".join(f"a=rtpmap:{m}\r\n" for m in maps): body
            callid = uuid.uuid4().hex
            pbx.invite_gateway(callid)
            inc = c.wait("call.incoming")
            c.send({"t": "call.answer", "id": inc["id"]})
            r = pbx.wait("response", code=200)
            line, maps = media_line(r[3])
            assert line == answer and [m.split()[0] for m in maps] == answer.split(), r[3]
            totag = re.search(r"tag=([^;>]+)", hget(r[2], "To")).group(1)
            pbx.in_dialog("ACK", callid, totag, 10), pbx.in_dialog("BYE", callid, totag, 11)
            c.wait("call.ended", id=inc["id"])
            pbx.wait("response", code=200)
    print("choice of the codec, and it stays: ok")


def mixtures():
    """A PBX that agreed to both may send either, and change; one may answer with another number than ours. Keys have the 8 kHz clock in between."""
    with rig([L16, "0"]) as (pbx, c, log):
        cid, media = dial(pbx, c)
        leg = Leg(pbx)
        sound = {pt: pcm16(speech(1, 300, 3300, 2500, r)) for pt, r in ((118, RATE), (0, 8000))}
        silence, heard = [0] * RATE, []
        for pt in (118, 0, 118, 0):
            heard.append(run(media, leg, silence, sound[pt], pt))
        levels = [math.sqrt(sum(v * v for _, f in h[10:] for v in f) / sum(len(f) for _, f in h[10:])) for h in heard]
        assert all(2100 < v < 2900 for v in levels), levels
        stamps = [t for h in heard for t, _ in h]
        assert all((b - a) % 2**32 == FRAME for a, b in zip(stamps, stamps[1:]))  # no pause, nothing twice
        assert {r for r, _ in leg.heard()} == {RATE}  # and it goes on to send what was agreed
        print(f"a PBX that changes between its codecs: levels {[round(v) for v in levels]}, no frame missing: ok")
        leg.packets.clear()
        time.sleep(0.1)
        c.send({"t": "call.dtmf", "id": cid, "digits": "5"})
        time.sleep(0.6)
        keys = [p for p in leg.packets if p[1] == 101]
        assert [struct.unpack(">H", p[5][2:])[0] for p in keys] == [160 * min(i, 8) for i in range(1, 12)] and len({p[3] for p in keys}) == 1, keys
        audio = [p for p in leg.packets if p[1] == 118]
        after = next(p for p in audio if p[2] > keys[-1][2])
        before = [p for p in audio if p[2] < keys[0][2]][-1]
        assert after[3] - before[3] == 12 * FRAME and keys[0][3] == before[3] + FRAME and before[4] == after[4]
        print("keys during L16: ok")
        c.send({"t": "call.end", "id": cid})
        pbx.wait("bye")

    # Another number of the PBX for L16: that is the one it gets, and it may use either. After a key the app is not heard later than before.
    for formats, pt in ((["97 L16/16000", "0"], 97), (["0"], 0)):
        with rig(formats) as (pbx, c, log):
            cid, media = dial(pbx, c)
            leg, rate = Leg(pbx), RATE if pt else 8000
            word, down = pcm16(speech(0.3, 300, 3300, 2500)), pcm16(speech(1, 300, 3300, 2500, rate))
            for number in (pt, 118 if pt else 0):
                assert any(any(f) for _, f in run(media, leg, [0] * RATE, down, number)[5:])
            leg.packets.clear()
            words = [0] * (RATE // 2) + word + [0] * (RATE * 6 // 5) + word + [0] * (RATE // 5)  # the second one a second after the keys
            run(media, leg, words, [0] * rate * 3, pt, lambda ms: ms == 900 and c.send({"t": "call.dtmf", "id": cid, "digits": "1#"}))
            assert len({p[3] for p in leg.packets if p[1] == 101}) == 2
            audio = [p for p in leg.packets if p[1] != 101]
            assert {p[1] for p in audio} == {pt} and {len(p[5]) for p in audio} == {640 if pt else 160}
            delays = []
            for at in (0, 1500):  # ms
                late = [p for p in audio if p[0] >= leg.began + at / 1000]
                begins = onset([v for p in late for v in (struct.unpack(f">{len(p[5]) // 2}h", p[5]) if pt else map(unlaw, p[5]))], rate)
                delays.append((late[int(begins / 20)][0] - leg.began) * 1000 + begins % 20 - at - onset(words[at * RATE // 1000:], RATE))
            print(f"payload type {pt}: delay {delays[0]:.0f} ms, a second after two keys {delays[1]:.0f} ms")
            assert abs(delays[1] - delays[0]) < 45, delays
            c.send({"t": "call.end", "id": cid})
            pbx.wait("bye")


def early():
    """Sound before the answer in one codec, the call in the other, in one stream: the app's clock does not jump, and the PBX is told of a new stream."""
    for before, after in ((["0"], [L16]), ([L16], ["0"])):
        with rig([*after]) as (pbx, c, log):
            pbx.early = before
            cid = str(uuid.uuid4()).upper()
            c.send({"t": "call.dial", "id": cid, "to": "600"})
            media = Media("127.0.0.1", c.wait("call.media", id=cid)["media"])
            leg, stamps = Leg(pbx), []
            for formats in (before, after):
                pt, rate = (118, RATE) if formats == [L16] else (0, 8000)
                if formats is after:
                    pbx.pick_up()
                    c.wait("call.connected", id=cid)
                    leg.ts = leg.ts * rate // (24000 - rate)  # the same time, counted at the new rate
                time.sleep(0.1)
                leg.packets.clear()
                stamps += [t for t, _ in run(media, leg, [0] * RATE, pcm16(speech(1, 300, 3300, 2500, rate)), pt)]
                assert {p[1] for p in leg.packets} == {pt}, formats
                if formats is before:
                    last = leg.packets[-1]
            first = leg.packets[0]
            assert last[4] != first[4] and 0 < (first[3] - last[3]) % 2**32 < 2 * RATE  # another stream, and its clock goes on upwards
            steps = {(b - a) % 2**32 // FRAME for a, b in zip(stamps, stamps[1:])}
            assert max(steps) < 15, steps  # the pause of 0.1 s and no more
            c.send({"t": "call.end", "id": cid})
            pbx.wait("bye")
    print("early sound in another codec than the call: ok")


if __name__ == "__main__":
    choices()
    mixtures()
    early()
    contents()
    print("wideband: ok")
