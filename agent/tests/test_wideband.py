"""Sound at 16 kHz and at 8 kHz: what arrives, how loud, how late, and that nothing arrives that was not there."""

import asyncio
import base64
import math
import random
import re
import struct

import pytest

import hedy_agent.live as live_module
from hedy_agent.audio import FRAME, RATE, SAMPLES, SILENCE, Resampler, compress, expand, from_narrow, level, linear, swap, to_narrow
from hedy_agent.ears import PAUSE, Ears
from hedy_agent.live import Live
from hedy_agent.sip import SipPhone
from test_live import Client
from test_sip import PASSWORD, Pbx

LOW, HIGH = (400, 1000, 3000), (4500, 5600, 6900)  # Hz


def tones(*hz, rate=RATE, seconds=0.5, amplitude=3000) -> bytes:
    return linear([round(sum(amplitude * math.sin(2 * math.pi * f * i / rate + f) for f in hz)) for i in range(round(rate * seconds))])


def frames(data: bytes, size: int = FRAME) -> list[bytes]:
    return [data[i:i + size] for i in range(0, len(data) - size + 1, size)]


def strength(data: bytes, hz: int, rate: int = RATE) -> float:
    """Of one tone, in dB against the 3000 of `tones`; the ends, where filters begin, are left out."""
    x = memoryview(data).cast("h").tolist()[rate // 10:]
    x = x[:len(x) - len(x) % (rate // 50)]
    w = [0.5 - 0.5 * math.cos(2 * math.pi * (i + 0.5) / len(x)) for i in range(len(x))]
    a, b = (sum(v * u * f(2 * math.pi * hz * i / rate) for i, (v, u) in enumerate(zip(x, w))) for f in (math.cos, math.sin))
    return 20 * math.log10(4 * math.hypot(a, b) / len(x) / 3000 + 1e-9)


# ---- resampling ----


@pytest.mark.parametrize("make, rate, up, down, kept, delay", [
    (from_narrow, 8000, 2, 1, LOW, 2.0), (to_narrow, RATE, 1, 2, LOW, 2.5), (lambda: Resampler(3, 2, RATE, 7900, 32), RATE, 3, 2, LOW + HIGH, 1.0)])
def test_another_rate_keeps_the_sound(make, rate, up, down, kept, delay):
    x, new = tones(*kept, rate=rate), rate * up // down
    whole = make()(x)
    assert len(whole) * down == len(x) * up  # nothing is gained or lost, so nothing drifts
    assert all(abs(strength(whole, f, new)) < 0.2 for f in kept)
    for size in (2, 74, 2 * (rate // 50)):  # the joints are not heard
        r = make()
        assert b"".join(r(x[i:i + size]) for i in range(0, len(x), size)) == whole
    r = make()
    click = r(linear([0] * 100 + [20000] + [0] * 100))
    peak = max(range(len(click) // 2), key=memoryview(click).cast("h").__getitem__)
    assert abs(1000 * (peak / new - 100 / rate) - delay) < 0.1  # ms
    r = make()
    assert set(memoryview(r(linear([1234] * 2000))).cast("h")[-500:]) == {1234}  # not louder, not softer
    r(tones(1000, rate=rate, seconds=0.02))
    r(bytes(2 * r._taps))
    assert not any(r(bytes(200)))  # silence is silence


def test_a_level_means_the_same_with_either_codec():
    """The thresholds of `call.py`, `pace.py` and `turn.py` were found on PCMU."""
    hiss = random.Random(3)
    room = [linear([round(hiss.gauss(0, 250)) for _ in range(SAMPLES)]) for _ in range(50)]
    down, up = to_narrow(), from_narrow()
    narrow = [up(expand(compress(down(f)))) for f in room]
    assert sum(map(level, room)) == pytest.approx(sum(map(level, narrow)), rel=0.2)  # white noise, the worst case: 1.4 times without the filter
    voice = tones(300, 900)
    assert level(voice) == pytest.approx(sum(map(abs, memoryview(voice).cast("h"))) / (len(voice) // 2), rel=0.02) and level(b"") == level(SILENCE) == 0


def test_what_does_not_fit_is_taken_out():
    narrow = to_narrow()(tones(*LOW, *HIGH))
    for f in HIGH:
        assert strength(narrow, 8000 - f, 8000) < -50  # where it would come back
    wide = from_narrow()(tones(*LOW, rate=8000))
    for f in LOW:
        assert strength(wide, 8000 - f) < -50


# ---- the telephone ----


class Exchange(Pbx):
    """Knows the given codecs, in this order; keeps what it hears and sends it back."""

    def __init__(self, *codecs, **kw):
        super().__init__(**kw)
        self.codecs, self.media = codecs, []

    async def start(self):
        await super().start()
        echo, receive = self.rtp.get_protocol(), self.rtp.get_protocol().datagram_received

        def heard(d, a):
            self.media.append(d)
            receive(d, a)
        echo.datagram_received = heard
        return self

    def sdp(self, *codecs):
        names = {"0": "PCMU/8000", "101": "telephone-event/8000", "96": "telephone-event/8000"}
        codecs = [*(codecs or self.codecs)]
        if not {"101", "96"} & {*codecs}:
            codecs.append("101")
        port = self.rtp.get_extra_info("sockname")[1]
        return (f"v=0\r\no=p 1 1 IN IP4 127.0.0.1\r\ns=p\r\nc=IN IP4 127.0.0.1\r\nt=0 0\r\nm=audio {port} RTP/AVP {' '.join(codecs)}\r\n"
                + "".join(f"a=rtpmap:{c} {names.get(c, 'L16/16000')}\r\n" for c in codecs))

    def again(self, call, *codecs, cseq=5):
        """Change the running call."""
        body = self.sdp(*codecs) if codecs else ""
        self.t.sendto((f"INVITE sip:ai@127.0.0.1 SIP/2.0\r\nVia: SIP/2.0/UDP 127.0.0.1:{self.port};branch=z9hG4bKre{cseq}\r\nFrom: <sip:x@pbx>;tag=pbx\r\n"
                       f"To: <sip:ai@pbx>;tag={call.tag}\r\nCall-ID: {call.call_id}\r\nCSeq: {cseq} INVITE\r\nContent-Length: {len(body)}\r\n\r\n{body}").encode(), self.phone)
        return self.wait(lambda m: m.status and m.get("cseq") == f"{cseq} INVITE")

    def sound(self) -> dict[int, bytes]:
        out = {}
        for d in self.media:
            out[d[1] & 0x7F] = out.get(d[1] & 0x7F, b"") + d[12:]
        return out


async def calling(*codecs, picked_up=True, **kw):
    pbx = await Exchange(*codecs, **kw).start()
    phone = SipPhone(f"127.0.0.1:{pbx.port}", "ai", PASSWORD)
    await phone.start()
    call = await phone.dial("0312345678")
    await asyncio.wait_for((call.answered if picked_up else call.ringing).wait(), 3)
    return pbx, call


async def talk(call, sound: bytes) -> bytes:
    heard = b""
    for f in frames(sound) + [SILENCE] * 8:
        call.write(f)
        await asyncio.sleep(0.002)
        heard += call.read()
    return heard


def codecs_in(body: str) -> list[str]:
    return re.search(r"m=audio \d+ RTP/AVP ([\d ]+)", body)[1].split()


@pytest.mark.parametrize("codecs", [("118",), ("118", "0"), ("0", "118"), ("97",)])
async def test_a_wideband_call(codecs):
    pbx, call = await calling(*codecs)
    assert codecs_in(pbx.invite.body) == ["118", "0", "101"] and "a=rtpmap:118 L16/16000\r\n" in pbx.invite.body
    x = tones(*LOW, *HIGH)
    heard, (number, sent) = await talk(call, x), *pbx.sound().items()
    assert number == int(codecs[0] if codecs[0] != "0" else codecs[1])
    assert swap(sent)[:len(x)] == x  # network byte order, not a bit is changed
    assert x in heard
    assert {len(d) for d in pbx.media} == {12 + FRAME}
    assert {struct.unpack(">I", b[4:8])[0] - struct.unpack(">I", a[4:8])[0] for a, b in zip(pbx.media, pbx.media[1:])} <= {SAMPLES, SAMPLES - 2 ** 32}


async def test_an_exchange_that_knows_only_pcmu():
    pbx, call = await calling("0")
    x = tones(*LOW, *HIGH)
    heard, ((number, sent),) = await talk(call, x), pbx.sound().items()
    assert number == 0 and {len(d) for d in pbx.media} == {12 + 160}
    assert {(struct.unpack(">I", b[4:8])[0] - struct.unpack(">I", a[4:8])[0]) % 2 ** 32 for a, b in zip(pbx.media, pbx.media[1:])} == {160}
    sent = expand(sent)[:len(x) // 2]
    assert all(abs(strength(sent, f, 8000)) < 0.3 for f in LOW) and all(strength(sent, 8000 - f, 8000) < -38 for f in HIGH)  # G.711 has noise of its own
    heard = heard[next(i for i, f in enumerate(frames(heard)) if level(f) > 500) * FRAME:][:len(x)]
    assert all(abs(strength(heard, f)) < 0.3 for f in LOW) and all(strength(heard, f) < -38 for f in HIGH)


@pytest.mark.parametrize("codec", ["118", "0"])
async def test_the_codec_adds_no_delay(codec):
    pbx, call = await calling(codec)
    sent = [SILENCE] * 20 + [linear([8000] * SAMPLES)] * 5 + [SILENCE] * 20
    heard = []
    for f in sent:
        call.write(f)
        await asyncio.sleep(0.005)
        heard.append(call.read())
    first = next(i for i, f in enumerate(heard) if level(f) > 100)
    assert first in (22, 23)  # the jitter buffer's two or three frames, with either codec
    assert sum(level(f) for f in heard) == pytest.approx(5 * 8000, rel=0.03)


@pytest.mark.parametrize("codec, step", [("118", SAMPLES), ("0", SAMPLES // 2)])
async def test_keys_have_their_length_with_either_codec(codec, step):
    pbx, call = await calling(codec)
    assert call.dtmf("5#")
    for _ in range(40):
        call.write(SILENCE)
    await asyncio.sleep(0.05)
    keys = [d for d in pbx.media if d[1] & 0x7F == 101]
    assert [struct.unpack(">H", d[14:16])[0] for d in keys] == [160, 320, 480, 640, 800, 960, 1120, 1280, 1280, 1280, 1280] * 2
    at = [struct.unpack(">I", d[4:8])[0] for d in pbx.media]
    begun = sorted({struct.unpack(">I", d[4:8])[0] for d in keys})
    assert begun[1] - begun[0] == 16 * step  # 11 packets and a pause of 5, in the time of the audio
    assert at == sorted(at) or max(at) - min(at) > 2 ** 31  # the PBX takes no key that is older than the last one


async def test_a_running_call_keeps_its_codec():
    pbx, call = await calling("118", "0")
    ok = await pbx.again(call, "0", "118", cseq=5)
    assert ok.status == 200 and codecs_in(ok.body) == ["118", "101"]
    assert codecs_in((await pbx.again(call, cseq=6)).body) == ["118", "101"]  # it asks for an offer
    ok = await pbx.again(call, "0", cseq=7)
    assert ok.status == 200 and codecs_in(ok.body) == ["0", "101"]  # nothing else is left
    ok = await pbx.again(call, "118", "0", cseq=8)
    assert codecs_in(ok.body) == ["0", "101"]
    x = tones(*LOW)
    await talk(call, x)
    assert set(pbx.sound()) == {0}


@pytest.mark.parametrize("lines", [
    "m=audio {port} RTP/AVP 0 97 101\r\na=rtpmap:97 L16/8000",  # another rate
    "m=audio {port} RTP/AVP 0 97 101\r\na=rtpmap:97 L16/16000/2",  # stereo
    "m=audio {port} RTP/AVP 0 101\r\na=rtpmap:97 L16/16000",  # described, but not on offer
    "m=audio {port} RTP/AVP 0 300 101\r\na=rtpmap:300 L16/16000"])  # no such number
async def test_what_is_not_our_l16(lines):
    pbx = await Exchange("0").start()
    port = pbx.rtp.get_extra_info("sockname")[1]
    pbx.sdp = lambda *a: f"v=0\r\nc=IN IP4 127.0.0.1\r\n{lines.format(port=port)}\r\na=rtpmap:0 PCMU/8000\r\na=rtpmap:101 telephone-event/8000\r\n"
    phone = SipPhone(f"127.0.0.1:{pbx.port}", "ai", PASSWORD)
    await phone.start()
    call = await phone.dial("0312345678")
    await asyncio.wait_for(call.answered.wait(), 3)
    await talk(call, tones(1000, seconds=0.1))
    assert set(pbx.sound()) == {0}


async def test_early_sound_in_another_codec_than_the_call():
    pbx, call = await calling("118", "0", picked_up=False, answer=0)
    for codec, status in (("0", "183 Session Progress"), ("118", "200 OK")):
        pbx.reply(pbx.invite, status, f"Contact: <sip:pbx@127.0.0.1:{pbx.port}>\r\nContent-Type: application/sdp\r\n", pbx.sdp(codec))
        await asyncio.wait_for((call.early if status[0] == "1" else call.answered).wait(), 3)
        pbx.media.clear()
        x = tones(1000, seconds=0.3)
        heard = await talk(call, x)
        assert set(pbx.sound()) == {int(codec)} and abs(strength(heard[-len(x) - 5 * FRAME:-5 * FRAME], 1000)) < 1


@pytest.mark.parametrize("offer, answer", [(["118", "0"], ["118", "101"]), (["0"], ["0", "101"]), (["97", "0", "96"], ["97", "96"]), (["101", "0", "96"], ["101", "96"])])
async def test_a_call_that_comes_in_gets_one_codec(offer, answer):
    pbx = await Exchange().start()
    phone, lines = SipPhone(f"127.0.0.1:{pbx.port}", "ai", PASSWORD), []
    await phone.start()
    phone.answers = "hedy", lines.append
    names = {"0": "PCMU/8000", "96": "telephone-event/8000"}
    port = pbx.rtp.get_extra_info("sockname")[1]
    listed = offer if "96" in offer else [*offer, "101"]
    body = f"v=0\r\nc=IN IP4 127.0.0.1\r\nm=audio {port} RTP/AVP {' '.join(listed)}\r\n" + "".join(
        f"a=rtpmap:{c} {'telephone-event/8000' if c not in offer else names.get(c, 'L16/16000')}\r\n" for c in listed)
    pbx.t.sendto((f"INVITE sip:ai@127.0.0.1 SIP/2.0\r\nVia: SIP/2.0/UDP 127.0.0.1:{pbx.port};branch=z9hG4bKin\r\nFrom: \"H\" <sip:hedy@pbx>;tag=h\r\nTo: <sip:ai@pbx>\r\n"
                  f"Call-ID: in\r\nCSeq: 1 INVITE\r\nContact: <sip:pbx@127.0.0.1:{pbx.port}>\r\nContent-Length: {len(body)}\r\n\r\n{body}").encode(), pbx.phone)
    ok = await pbx.wait(lambda m: m.status == 200 and m.get("call-id") == "in")
    assert codecs_in(ok.body) == answer and ok.body.count("a=rtpmap:") == 2
    pbx.request("ACK", "in", '"H" <sip:hedy@pbx>;tag=h', ok.get("to"))
    await talk(lines[0], tones(1000, seconds=0.1))
    assert set(pbx.sound()) == {int(answer[0])}


@pytest.mark.parametrize("number", [118, 97])
async def test_it_is_understood_by_its_own_number_and_by_ours(number):
    """The one who receives a stream chooses its numbers, and the PBX may have another one for L16 and for keys."""
    pbx, call = await calling("97", "96")
    x = frames(tones(1000, seconds=0.2))
    for i, f in enumerate(x):
        pbx.rtp.sendto(struct.pack(">BBHII", 0x80, number, i, i * SAMPLES, 7) + swap(f), ("127.0.0.1", call.rtp.port))
    for i, key in enumerate((101, 96)):
        pbx.rtp.sendto(struct.pack(">BBHII", 0x80, key, 50 + i, 90000 + i, 7) + bytes([3 + i, 0x8A, 0, 160]), ("127.0.0.1", call.rtp.port))
    await asyncio.sleep(0.05)
    assert b"".join(call.read() for _ in x) == b"".join(x) and call.pressed() == "34"


async def test_a_lost_packet_of_a_narrow_line_leaves_no_edge():
    pbx, call = await calling("0")
    x = [compress(f) for f in frames(tones(1000, rate=8000, seconds=0.2), SAMPLES)]
    for i, f in enumerate(x):
        if i != 5:
            pbx.rtp.sendto(struct.pack(">BBHII", 0x80, 0, i, i * 160, 7) + f, ("127.0.0.1", call.rtp.port))
    await asyncio.sleep(0.05)
    x[5] = b"\xff" * 160
    assert b"".join(call.read() for _ in x) == from_narrow()(expand(b"".join(x)))


async def test_an_exchange_without_a_common_codec():
    pbx, call = await calling("0")
    body = pbx.sdp("0").replace("RTP/AVP 0 ", "RTP/AVP 8 ")
    pbx.sdp = lambda *a: body
    assert (await pbx.again(call, "8")).status == 488
    x = tones(*LOW)
    await talk(call, x)
    assert set(pbx.sound()) == {0} and not call.ended.done()  # it goes on as it was


async def test_the_exchange_changes_between_its_codecs():
    """It may use any codec that was agreed on, and for an announcement it does."""
    pbx, call = await calling("118", "0")
    dest, seq, heard = ("127.0.0.1", call.rtp.port), 0, b""
    tone = {118: [swap(f) for f in frames(tones(1000))], 0: [compress(f) for f in frames(tones(1000, rate=8000), SAMPLES)]}
    for number in (118, 0, 118, 0):
        for payload in tone[number]:
            pbx.rtp.sendto(struct.pack(">BBHII", 0x80, number, seq, seq * 160, 7) + payload, dest)
            seq += 1
            await asyncio.sleep(0.001)
            heard += call.read()
    loud = [level(f) for f in frames(heard)][4:-2]
    assert min(loud) > 0.6 * max(loud) and call.rtp._jitter.lost == 0


# ---- the model ----


async def session(detoured: bool, gain: float = 1.0):
    c = Client()
    live = Live(c, {"audio": {"output": {"voice": "v"}}}, print, gain, detour="192.0.2.1:7792" if detoured else "", home=not detoured)
    await live.start()
    return live, c.made[0][1]


@pytest.mark.parametrize("detoured, wire, rate", [(False, "audio/pcm", RATE), (True, "audio/pcmu", 8000)])
async def test_the_model_gets_and_gives_what_the_way_can_carry(detoured, wire, rate):
    live, conn = await session(detoured)
    assert conn.sent[0]["session"]["audio"] == {"output": {"voice": "v"}, "format": {"type": wire, "rate": rate}}
    kept = LOW if detoured else LOW + HIGH
    for f in frames(tones(*LOW, *HIGH)):
        live.audio(f)
    await asyncio.sleep(0.02)
    sent = b"".join(base64.b64decode(e["audio"]) for e in conn.sent if e["type"] == "session.input_audio.append")
    sent = expand(sent) if detoured else sent
    assert all(abs(strength(sent, f, rate)) < 0.3 for f in kept)
    if detoured:
        assert all(strength(sent, 8000 - f, rate) < -38 for f in HIGH)
    voice = compress(tones(*kept, rate=rate)) if detoured else tones(*kept)
    for i in range(0, len(voice), 1001):  # cut anywhere, also within a sample
        conn.events.put_nowait({"type": "session.output_audio.delta", "delta": base64.b64encode(voice[i:i + 1001]).decode()})
    await asyncio.sleep(0.05)
    said = b"".join(live.play.get(trim=False) for _ in range(25))
    assert said == (from_narrow()(expand(voice)) if detoured else voice)  # as if it had come in one piece
    assert all(abs(strength(said, f)) < 0.3 for f in kept) and (not detoured or all(strength(said, 8000 - f) < -38 for f in LOW))
    live.closing = True


async def test_a_quiet_voice_is_made_louder_without_wrapping():
    live, conn = await session(False, gain=4.0)
    conn.events.put_nowait({"type": "session.output_audio.delta", "delta": base64.b64encode(linear([100, -9000] * SAMPLES)).decode()})
    await asyncio.sleep(0.02)
    assert live.play.get() == linear([400, -32768] * (SAMPLES // 2))
    live.closing = True


async def test_the_transcription_gets_24_khz():
    """It takes linear samples at no other rate."""
    got, asked = [], []

    class Session:
        def __init__(self):
            self.realtime = self.session = self.input_audio_buffer = self

        def connect(self, **kw):
            return self

        async def __aenter__(self):
            return self

        async def __aexit__(self, *_):
            pass

        async def update(self, session):
            asked.append(session["audio"]["input"]["format"])

        async def append(self, audio):
            got.append(base64.b64decode(audio))

        async def commit(self):
            got.append(None)

        def __aiter__(self):
            return self

        async def __anext__(self):
            await asyncio.sleep(9)
    ears = Ears(Session(), "m", print)
    x = tones(*LOW, *HIGH)
    for f in frames(x) + [SILENCE] * PAUSE:
        ears.hear(f)
    await asyncio.sleep(0.2)
    await ears.close()
    assert asked == [{"type": "audio/pcm", "rate": 24000}] and got[-1] is None and got.count(None) == 1
    sent = b"".join(got[:-1])
    assert len(sent) == 3 * (len(x) + PAUSE * FRAME) // 2
    assert all(abs(strength(sent[:3 * len(x) // 2], f, 24000)) < 0.3 for f in LOW + HIGH)
