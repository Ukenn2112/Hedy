"""The SIP phone against a fake PBX on localhost: auth, call, audio, keys, and never answering."""

import asyncio
import re
import struct

import pytest

from hedy_agent.audio import FRAME, SAMPLES, SILENCE, FrameQueue, JitterBuffer, Recorder, compress, level, linear, mix
from hedy_agent.sip import Message, SipError, SipPhone, md5, param

PASSWORD = "s3cret;pw"
TONE = linear([20000] * 8 + [-20000] * 8) * (SAMPLES // 16)


class Pbx(asyncio.DatagramProtocol):
    def __init__(self, answer=200, drop_first=False):
        self.answer, self.drop_first = answer, drop_first
        self.seen, self.got, self.keys, self.rtp_in = [], asyncio.Queue(), [], 0

    async def start(self):
        loop = asyncio.get_running_loop()
        self.t, _ = await loop.create_datagram_endpoint(lambda: self, local_addr=("127.0.0.1", 0))
        pbx = self

        class Echo(asyncio.DatagramProtocol):
            def connection_made(self, t):
                self.t = t

            def datagram_received(self, d, a):
                pbx.rtp_in += 1
                if d[1] & 0x7F == 101:
                    pbx.keys.append(d[12:16])
                else:
                    self.t.sendto(d, a)

        self.rtp, _ = await loop.create_datagram_endpoint(Echo, local_addr=("127.0.0.1", 0))
        self.port = self.t.get_extra_info("sockname")[1]
        return self

    def sdp(self):
        port = self.rtp.get_extra_info("sockname")[1]
        return (f"v=0\r\no=p 1 1 IN IP4 127.0.0.1\r\ns=p\r\nc=IN IP4 127.0.0.1\r\nt=0 0\r\nm=audio {port} RTP/AVP 0 101\r\n"
                "a=rtpmap:0 PCMU/8000\r\na=rtpmap:101 telephone-event/8000\r\n")

    def reply(self, m, status, extra="", body=""):
        to = m.get("to") + ("" if "tag=" in m.get("to") or status == "100 Trying" else ";tag=pbx")
        self.t.sendto((f"SIP/2.0 {status}\r\nVia: {m.get('via')}\r\nFrom: {m.get('from')}\r\nTo: {to}\r\nCall-ID: {m.get('call-id')}\r\n"
                       f"CSeq: {m.get('cseq')}\r\n{extra}Content-Length: {len(body)}\r\n\r\n{body}").encode(), self.phone)

    def request(self, method, call_id="in1", frm="<sip:x@pbx>;tag=x", to="<sip:ai@pbx>", cseq=1):
        self.t.sendto((f"{method} sip:ai@127.0.0.1 SIP/2.0\r\nVia: SIP/2.0/UDP 127.0.0.1:{self.port};branch=z9hG4bK{method}{cseq}\r\n"
                       f"From: {frm}\r\nTo: {to}\r\nCall-ID: {call_id}\r\nCSeq: {cseq} {method}\r\nContent-Length: 0\r\n\r\n").encode(), self.phone)

    def authorized(self, m):
        p = dict(re.findall(r'(\w+)="?([^",]*)"?', m.get("authorization")))
        if not p:
            return False
        ha1, ha2 = md5(f"ai:pbx:{PASSWORD}"), md5(f"{m.method}:{p['uri']}")
        return p["response"] == md5(f"{ha1}:n1:{p['nc']}:{p['cnonce']}:auth:{ha2}")

    def datagram_received(self, data, addr):
        self.phone = addr
        m = Message.parse(data)
        self.seen.append(m)
        self.got.put_nowait(m)
        if m.status or m.method == "ACK":
            return
        if self.drop_first:
            self.drop_first = False
            return
        if m.method in ("REGISTER", "INVITE") and not self.authorized(m):
            return self.reply(m, "401 Unauthorized", 'WWW-Authenticate: Digest realm="pbx",nonce="n1",qop="auth",algorithm=MD5\r\n')
        if m.method == "INVITE":
            self.invite = m
            self.reply(m, "100 Trying")
            self.reply(m, "180 Ringing")
            if self.answer == 200:
                self.reply(m, "200 OK", f"Contact: <sip:pbx@127.0.0.1:{self.port}>\r\nContent-Type: application/sdp\r\n", self.sdp())
            elif self.answer:
                self.reply(m, f"{self.answer} No")
        elif m.method == "CANCEL":
            self.reply(m, "200 OK")
            self.reply(self.invite, "487 Request Terminated")
        else:
            self.reply(m, "200 OK", f"Contact: {m.get('contact')};expires=120\r\n")

    async def wait(self, test, timeout=3):
        async with asyncio.timeout(timeout):
            while True:
                m = await self.got.get()
                if test(m):
                    return m


async def setup(**kw):
    pbx = await Pbx(**kw).start()
    phone = SipPhone(f"127.0.0.1:{pbx.port}", "ai", PASSWORD)
    await phone.start()
    return pbx, phone


async def test_call_audio_keys_and_hangup():
    pbx, phone = await setup()
    call = await phone.dial("0312345678")
    await asyncio.wait_for(call.answered.wait(), 3)
    heard = []
    for i in range(60):
        call.write(TONE)
        if i == 20:
            assert call.dtmf("1#")
        await asyncio.sleep(0.005)
        heard.append(call.read())
    assert sum(level(f) > 1000 for f in heard) > 25
    events = {(k[0], struct.unpack(">H", k[2:])[0]) for k in pbx.keys if k[1] & 0x80}
    assert events == {(1, 1280), (11, 1280)}
    await call.hangup()
    assert await call.ended == "local"
    assert [m.method for m in pbx.seen if not m.status].count("BYE") == 1
    ack = next(m for m in pbx.seen if m.method == "ACK" and "tag=pbx" in m.get("to") and "pbx@" in m.first)
    assert ack.get("cseq").split()[0] == pbx.invite.get("cseq").split()[0]
    await phone.stop()


async def test_remote_hangup_and_second_call():
    pbx, phone = await setup()
    for _ in range(2):
        call = await phone.dial("0312345678")
        await asyncio.wait_for(call.answered.wait(), 3)
        with pytest.raises(SipError):
            await phone.dial("0312345678")
        pbx.request("BYE", call.call_id, "<sip:0312345678@pbx>;tag=pbx", f"<sip:ai@pbx>;tag={call.tag}")
        assert await asyncio.wait_for(call.ended, 3) == "remote"


@pytest.mark.parametrize("code,reason", [(486, "busy"), (404, "unreachable"), (603, "rejected")])
async def test_failures(code, reason):
    _, phone = await setup(answer=code)
    call = await phone.dial("0312345678")
    assert await asyncio.wait_for(call.ended, 3) == reason
    assert not phone.calls


async def test_cancel_while_ringing():
    pbx, phone = await setup(answer=0)
    call = await phone.dial("0312345678")
    await asyncio.wait_for(call.ringing.wait(), 3)
    await call.hangup()
    assert call.ended.result() == "cancelled"
    cancel = next(m for m in pbx.seen if m.method == "CANCEL")
    assert cancel.branch == pbx.invite.branch and "tag=" not in cancel.get("to")


async def test_incoming_calls_are_left_to_the_other_phones():
    pbx, phone = await setup()
    pbx.request("INVITE")
    r = await pbx.wait(lambda m: m.status and m.method == "INVITE")
    assert r.status == 480 and param(r.get("to"), "tag")
    pbx.request("OPTIONS", cseq=2)
    assert (await pbx.wait(lambda m: m.status and m.method == "OPTIONS")).status == 200


async def test_lost_register_is_retransmitted():
    pbx, _ = await setup(drop_first=True)
    assert [m.method for m in pbx.seen][:2] == ["REGISTER", "REGISTER"]


async def test_a_failed_start_and_an_unused_phone_leave_nothing_open():
    pbx = await Pbx().start()
    phone = SipPhone(f"127.0.0.1:{pbx.port}", "ai", "wrong")
    await phone.stop()
    with pytest.raises(SipError):
        await phone.start()
    assert phone._transport.is_closing()
    phone = SipPhone(f"127.0.0.1:{pbx.port}", "ai", "wrong")
    task = asyncio.create_task(phone.start())
    while phone._transport is None:
        await asyncio.sleep(0)
    task.cancel()
    await asyncio.gather(task, return_exceptions=True)
    assert phone._transport.is_closing()


async def test_wrong_password():
    pbx = await Pbx().start()
    with pytest.raises(SipError, match="401"):
        await SipPhone(f"127.0.0.1:{pbx.port}", "ai", "wrong").start()


def test_jitter_buffer_reorders_and_wraps():
    j = JitterBuffer(delay=3)
    for seq in (65534, 0, 65535, 1):
        j.put(seq, bytes([seq & 0xFF]))
    assert [j.get() for _ in range(5)] == [b"\xfe", b"\xff", b"\x00", b"\x01", None]
    j.put(1, b"late")
    for seq in (3, 5, 4):
        j.put(seq, bytes([seq]))
    assert [j.get() for _ in range(3)] == [b"\x03", b"\x04", b"\x05"]


def test_jitter_buffer_follows_a_restarted_sender_and_bursts():
    j = JitterBuffer(delay=1, limit=5)
    j.put(40000, b"a")
    assert j.get() == b"a"
    j.put(9, b"b")  # numbering went backwards by a lot
    assert j.get() == b"b"
    for seq in range(10, 30):
        j.put(seq, bytes([seq]))
    assert j.get() == bytes([25])
    j = JitterBuffer(delay=1)
    j.put(5, b"a")
    j.put(8, b"c")
    assert [j.get() for _ in range(4)] == [b"a", None, None, b"c"] and j.lost == 2


def test_recording_is_a_valid_private_stereo_wav(tmp_path):
    path = tmp_path / "calls" / "x.wav"
    r = Recorder(path)
    left, right = linear([1000, -9] * (SAMPLES // 2)), linear([-7000] * SAMPLES)
    r.write(left, right)
    r.close()
    raw = path.read_bytes()
    assert struct.unpack_from("<I", raw, 4)[0] == len(raw) - 8
    assert raw[-2 * SAMPLES::2] == compress(left) and raw[-2 * SAMPLES + 1::2] == compress(right) and raw[-2 * SAMPLES - 8 : -2 * SAMPLES - 4] == b"data"
    assert struct.unpack_from("<HHIIHH", raw, 20) == (7, 2, 16000, 32000, 2, 8)
    assert path.stat().st_mode & 0o077 == 0


def test_frame_queue_and_level():
    q = FrameQueue(limit=2)
    q.put(b"\x01" * 100)
    assert len(q) == 1 and q.get() == b"\x01" * 100 + bytes(FRAME - 100) and q.get() is None
    q.put(b"\x01" * FRAME + b"\x02" * FRAME * 2)
    assert q.get() == b"\x02" * FRAME
    assert level(SILENCE) == 0 and level(TONE) > 10000


class Awkward(Pbx):
    """Loses the first copy of the listed requests, and may answer a call that is being cancelled."""

    def __init__(self, lose=(), ring=True, answer_on_cancel=False, deaf_to=()):
        super().__init__(answer=0)
        self.lose, self.ring, self.answer_on_cancel, self.deaf_to = list(lose), ring, answer_on_cancel, deaf_to

    def datagram_received(self, data, addr):
        self.phone = addr
        m = Message.parse(data)
        if m.method in self.lose or m.method in self.deaf_to:
            self.seen.append(m)
            if m.method in self.lose:
                self.lose.remove(m.method)
            return
        if m.method == "INVITE" and self.authorized(m) and not self.ring:
            self.seen.append(m)
            self.invite = m
            return self.reply(m, "100 Trying")
        if m.method == "CANCEL" and self.answer_on_cancel:
            self.seen.append(m)
            self.reply(m, "200 OK")
            return self.pick_up()
        super().datagram_received(data, addr)

    def pick_up(self):
        self.reply(self.invite, "200 OK", f"Contact: <sip:pbx@127.0.0.1:{self.port}>\r\nContent-Type: application/sdp\r\n", self.sdp())

    def count(self, method):
        return sum(m.method == method and not m.status for m in self.seen)


async def awkward(**kw):
    pbx = await Awkward(**kw).start()
    phone = SipPhone(f"127.0.0.1:{pbx.port}", "ai", PASSWORD)
    await phone.start()
    return pbx, phone, await phone.dial("0312345678")


async def until(test):
    async with asyncio.timeout(3):
        while not test():
            await asyncio.sleep(0.01)


async def test_cancel_before_it_rings():
    pbx, phone, call = await awkward(ring=False)
    await until(lambda: call._proceeding)
    assert await call.hangup() and call.ended.result() == "cancelled" and pbx.count("CANCEL") == 1


async def test_lost_cancel_is_sent_again():
    pbx, phone, call = await awkward(lose=["CANCEL"])
    await asyncio.wait_for(call.ringing.wait(), 3)
    assert await call.hangup() and pbx.count("CANCEL") == 2


async def test_answer_crossing_the_cancel_is_hung_up_even_if_a_bye_is_lost():
    pbx, phone, call = await awkward(lose=["BYE"], answer_on_cancel=True)
    await asyncio.wait_for(call.ringing.wait(), 3)
    assert await call.hangup() and call.ended.result() == "cancelled" and pbx.count("BYE") == 2 and pbx.count("ACK") >= 1


async def test_unconfirmed_hangup_is_reported(monkeypatch):
    monkeypatch.setattr("hedy_agent.sip.TIMEOUT", 0.7)
    pbx, phone, call = await awkward(deaf_to=["BYE"])
    await asyncio.wait_for(call.ringing.wait(), 3)
    pbx.pick_up()
    await asyncio.wait_for(call.answered.wait(), 3)
    assert await call.hangup() is False
    assert len({m.branch for m in pbx.seen if m.method == "BYE"}) == 2


async def test_late_answer_to_a_call_given_up_is_hung_up():
    pbx, phone, call = await awkward()
    await asyncio.wait_for(call.ringing.wait(), 3)
    call._inviting.cancel()
    call._finish("cancelled")
    await asyncio.sleep(0.05)
    pbx.pick_up()
    await until(lambda: pbx.count("BYE") == 1)
    assert pbx.count("ACK") == 2  # one for the 401, one for the answer


async def test_stop_hangs_up_first():
    pbx, phone = await setup()
    call = await phone.dial("0312345678")
    await asyncio.wait_for(call.answered.wait(), 3)
    await phone.stop()
    order = [m.method for m in pbx.seen if not m.status]
    assert order.index("BYE") < len(order) - 1 and order[-1] == "REGISTER"


def test_jitter_buffer_sheds_a_standing_delay():
    j = JitterBuffer(delay=3)
    for seq in range(12):
        j.put(seq, SILENCE)
    for seq in range(12, 700):
        assert j.get() is not None
        j.put(seq, SILENCE)
    assert len(j._frames) <= 6 and j.lost == 0


async def test_the_owner_calls_in():
    pbx, phone = await setup()
    lines = []
    phone.answers = "hedy", lines.append

    def invite(frm, call_id, cseq=1):
        body = pbx.sdp()
        pbx.t.sendto((f"INVITE sip:ai@127.0.0.1 SIP/2.0\r\nVia: SIP/2.0/UDP 127.0.0.1:{pbx.port};branch=z9hG4bKin{call_id}\r\nFrom: {frm}\r\nTo: <sip:ai@pbx>\r\n"
                      f"Call-ID: {call_id}\r\nCSeq: {cseq} INVITE\r\nContact: <sip:pbx@127.0.0.1:{pbx.port}>\r\nContent-Length: {len(body)}\r\n\r\n{body}").encode(), pbx.phone)
    invite('"X" <sip:0312345678@pbx>;tag=x', "stranger")
    assert (await pbx.wait(lambda m: m.status >= 200 and m.get("call-id") == "stranger")).status == 480
    invite('"H" <sip:hedy@pbx>;tag=h', "owner")
    invite('"H" <sip:hedy@pbx>;tag=h', "owner")  # sent twice: one call
    ok = await pbx.wait(lambda m: m.status == 200 and m.get("call-id") == "owner")
    assert "tag=" in ok.get("to") and "m=audio" in ok.body
    again = await pbx.wait(lambda m: m.status == 200 and m.get("call-id") == "owner")  # our answer is repeated until it is confirmed
    assert again.get("to") == ok.get("to") and again.body == ok.body
    pbx.request("ACK", "owner", '"H" <sip:hedy@pbx>;tag=h', ok.get("to"))
    await asyncio.sleep(0.05)
    assert len(lines) == 1 and lines[0].answered.is_set() and lines[0]._ok == ""
    for _ in range(10):
        lines[0].write(TONE)
        await asyncio.sleep(0.01)
    assert level(lines[0].read()) + level(lines[0].read()) > 20000  # the echo of the exchange
    hanging = asyncio.create_task(lines[0].hangup())
    bye = await pbx.wait(lambda m: m.method == "BYE")
    assert bye.get("to") == '"H" <sip:hedy@pbx>;tag=h' and param(bye.get("from"), "tag") == param(ok.get("to"), "tag")
    assert await hanging and not phone.calls
    invite('"H" <sip:hedy@pbx>;tag=h2', "second")
    ok = await pbx.wait(lambda m: m.status == 200 and m.get("call-id") == "second")
    pbx.request("ACK", "second", '"H" <sip:hedy@pbx>;tag=h2', ok.get("to"))
    pbx.request("BYE", "second", '"H" <sip:hedy@pbx>;tag=h2', ok.get("to"), 2)
    assert await asyncio.wait_for(lines[1].ended, 1) == "remote"
    await phone.stop()


def test_two_sides_in_one_frame():
    a, b = linear([700, -30000] * (SAMPLES // 2)), linear([-9, -5000] * (SAMPLES // 2))
    assert mix(a, SILENCE) == a and mix(SILENCE, b) == b
    assert mix(a, b) == linear([691, -32768] * (SAMPLES // 2))  # no wrap-around


def invite(pbx, call_id, frm='"H" <sip:hedy@pbx>;tag=h'):
    body = pbx.sdp()
    pbx.t.sendto((f"INVITE sip:ai@127.0.0.1 SIP/2.0\r\nVia: SIP/2.0/UDP 127.0.0.1:{pbx.port};branch=z9hG4bKin{call_id}\r\nFrom: {frm}\r\nTo: <sip:ai@pbx>\r\n"
                  f"Call-ID: {call_id}\r\nCSeq: 1 INVITE\r\nContact: <sip:pbx@127.0.0.1:{pbx.port}>\r\nContent-Length: {len(body)}\r\n\r\n{body}").encode(), pbx.phone)


async def test_nobody_is_answered_and_then_forgotten_while_the_phone_is_given_up():
    pbx = await Pbx().start()
    phone, lines = SipPhone(f"127.0.0.1:{pbx.port}", "ai", PASSWORD), []
    await phone.start()
    phone.answers = "hedy", lines.append
    register, go = phone._register, asyncio.Event()

    async def slow(expires):
        await go.wait()
        return await register(expires)
    phone._register = slow
    invite(pbx, "before")  # on its way when the phone is given up
    await asyncio.sleep(0)
    stopping = asyncio.create_task(phone.stop())
    await asyncio.sleep(0.05)
    invite(pbx, "after")
    m = await pbx.wait(lambda m: m.status >= 200 and m.get("call-id") == "after")
    assert m.status == 480
    go.set()
    await stopping
    assert all(line.ended.done() for line in lines) and not phone.started
    await phone.stop()  # once more does no harm


async def test_the_owner_is_known_by_the_address_not_by_a_name():
    pbx, phone = await setup()
    lines = []
    phone.answers = "hedy", lines.append
    invite(pbx, "liar", '"<sip:hedy@pbx>" <sip:0312345678@pbx>;tag=x')
    assert (await pbx.wait(lambda m: m.status >= 200 and m.get("call-id") == "liar")).status == 480 and not lines
    invite(pbx, "odd", '"a \\" <sip:x@y>" <sip:hedy@pbx>;tag=x')
    assert (await pbx.wait(lambda m: m.status >= 200 and m.get("call-id") == "odd")).status == 200
    await phone.stop()


async def test_a_call_that_cannot_be_taken_is_refused(monkeypatch):
    pbx, phone = await setup()
    phone.answers = "hedy", lambda line: None

    async def full(*a, **k):
        raise OSError(24, "Too many open files")
    with monkeypatch.context() as m:
        m.setattr(asyncio.get_running_loop(), "create_datagram_endpoint", full)
        invite(pbx, "x1")
        assert (await pbx.wait(lambda m: m.status >= 200 and m.get("call-id") == "x1")).status == 500
    assert not phone.moved()
    await phone.stop()
