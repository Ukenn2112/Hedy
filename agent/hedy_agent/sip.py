"""A small SIP phone: registers to a PBX over UDP and places calls (L16 at 16 kHz, or PCMU if the PBX has no more):
one to the callee, and one to the owner's own phone if they are to be put through.

It never answers: the PBX rings every phone on an incoming call, so this one declines with
480, which leaves the call to the others. Only packets from the PBX's address are accepted.
"""

from __future__ import annotations

import asyncio
import hashlib
import logging
import random
import re
import secrets
import socket
import struct
import time
from collections.abc import Callable
from dataclasses import dataclass, field

from .audio import FRAME, SAMPLES, SILENCE, JitterBuffer, compress, expand, from_narrow, swap, to_narrow

log = logging.getLogger("hedy.sip")
T1, T2, TIMEOUT = 0.5, 4.0, 32.0
L16, TE = 118, 101  # payload types: linear samples at 16 kHz, telephone-event
KEY_TICK = 160  # 20 ms: telephone-event counts at 8 kHz with any codec
COMPACT = {"v": "via", "f": "from", "t": "to", "i": "call-id", "m": "contact", "l": "content-length", "c": "content-type"}
REASONS = {486: "busy", 600: "busy", 603: "rejected", 403: "rejected", 404: "unreachable", 480: "unreachable",
           484: "unreachable", 408: "no-answer", 487: "cancelled", 503: "unreachable"}


class SipError(RuntimeError):
    pass


def token(n: int = 8) -> str:
    return secrets.token_hex(n)


def md5(s: str) -> str:
    return hashlib.md5(s.encode(), usedforsecurity=False).hexdigest()


@dataclass
class Message:
    first: str
    headers: list[tuple[str, str]]
    body: str = ""

    @classmethod
    def parse(cls, data: bytes) -> Message | None:
        head, sep, body = data.decode("utf-8", "replace").partition("\r\n\r\n")
        lines = re.sub(r"\r\n[ \t]+", " ", head).split("\r\n")
        if not sep or "SIP/2.0" not in lines[0]:
            return None
        headers = []
        for line in lines[1:]:
            name, colon, value = line.partition(":")
            if colon:
                name = name.strip().lower()
                headers.append((COMPACT.get(name, name), value.strip()))
        return cls(lines[0], headers, body)

    def all(self, name: str) -> list[str]:
        return [v for k, v in self.headers if k == name]

    def get(self, name: str) -> str:
        return next(iter(self.all(name)), "")

    @property
    def status(self) -> int:
        return int(self.first.split()[1]) if self.first.startswith("SIP/2.0 ") else 0

    @property
    def method(self) -> str:
        return self.get("cseq").split()[-1] if self.status else self.first.split()[0]

    @property
    def branch(self) -> str:
        return param(self.get("via"), "branch")


def param(header: str, name: str) -> str:
    m = re.search(rf";\s*{name}=([^;,\s>]+)", header, re.I)
    return m.group(1) if m else ""


def uri_of(header: str) -> str:
    header = re.sub(r'"(?:[^"\\]|\\.)*"', "", header)  # a display name can contain what looks like an address
    m = re.search(r"<([^>]+)>", header)
    return m.group(1) if m else header.split(";")[0].strip()


def digest(challenge: str, method: str, uri: str, user: str, password: str) -> str:
    p = {k.lower(): (q or v) for k, q, v in re.findall(r'(\w+)=(?:"([^"]*)"|([^\s,]+))', challenge)}
    if p.get("algorithm", "MD5").upper() != "MD5":
        raise SipError(f"unsupported digest algorithm {p['algorithm']}")
    realm, nonce = p.get("realm", ""), p.get("nonce", "")
    ha1, ha2 = md5(f"{user}:{realm}:{password}"), md5(f"{method}:{uri}")
    out = f'Digest username="{user}", realm="{realm}", nonce="{nonce}", uri="{uri}", algorithm=MD5'
    if "auth" in [q.strip() for q in p.get("qop", "").split(",")]:
        cnonce = token()
        out += f', qop=auth, nc=00000001, cnonce="{cnonce}", response="{md5(f"{ha1}:{nonce}:00000001:{cnonce}:auth:{ha2}")}"'
    else:
        out += f', response="{md5(f"{ha1}:{nonce}:{ha2}")}"'
    if "opaque" in p:
        out += f', opaque="{p["opaque"]}"'
    return out


class Rtp(asyncio.DatagramProtocol):
    """One stream each way, L16 at 16 kHz or PCMU. The caller clocks both directions, one frame every 20 ms, and need not know the codec."""

    def __init__(self, peer_ip: str):
        self._peer_ip = peer_ip
        self._dest: tuple[str, int] | None = None
        self.te: int | None = None  # the PBX's payload types
        self.l16: int | None = None  # None: PCMU
        self._jitter = JitterBuffer()  # of frames at the rate they came with
        self._up, self._down, self._narrow = from_narrow(), to_narrow(), False
        self._seq, self._ts, self._ssrc = random.getrandbits(15), random.getrandbits(31), random.getrandbits(32)
        self._digits: asyncio.Queue[str] = asyncio.Queue()
        self._dtmf: list[tuple[bytes, bool]] = []
        self._gap = 0
        self._source = b""
        self._event = b""  # timestamp of the latest key heard; all packets of one key press share it
        self._pressed: list[str] = []
        self.received = 0
        self.wrote = 0.0  # when something was sent last

    def connection_made(self, transport):
        self._transport = transport
        self.port = transport.get_extra_info("sockname")[1]

    def aim(self, ip: str, port: int, te: int | None, l16: int | None = None) -> None:
        self._dest, self.te, self.l16 = (ip, port), te, l16

    def datagram_received(self, data, addr):
        if self._dest is None or addr[0] not in (self._dest[0], self._peer_ip) or len(data) < 13 or data[0] >> 6 != 2:
            return
        start = 12 + 4 * (data[0] & 0x0F)
        if data[0] & 0x10 and len(data) >= start + 4:
            start += 4 + 4 * struct.unpack_from(">H", data, start + 2)[0]
        end = len(data) - (data[-1] if data[0] & 0x20 else 0)
        kind = data[1] & 0x7F  # by our number, as it should be, or by the PBX's own
        wide = self.l16 is not None and kind in (L16, self.l16) and kind != self.te
        key = self.te is not None and kind in (TE, self.te) and not wide
        if key and end - start >= 4 and data[start] < 12:
            if data[4:8] != self._event:
                self._event = data[4:8]
                self._pressed.append("0123456789*#"[data[start]])
        elif (wide or kind == 0) and end > start:
            self.received += 1
            if data[8:12] != self._source:  # a new stream, e.g. early media giving way to the answer
                self._source = data[8:12]
                self._jitter.reset()
            if wide:
                frame = swap(data[start:end - (end - start) % 2])[:FRAME].ljust(FRAME, b"\0")
            else:
                frame = expand(data[start:end])[:FRAME // 2].ljust(FRAME // 2, b"\0")
            self._jitter.put(struct.unpack_from(">H", data, 2)[0], frame)

    @property
    def can_dtmf(self) -> bool:
        return self.te is not None

    def read(self) -> bytes:
        frame = self._jitter.get()
        if frame is not None:
            if self._narrow and len(frame) == FRAME:
                self._up.reset()
            self._narrow = len(frame) < FRAME
        if self._narrow:
            return self._up(frame or SILENCE[:FRAME // 2])
        return frame or SILENCE

    def pressed(self) -> str:
        """The keys pressed at the other end since the last time."""
        digits, self._pressed = "".join(self._pressed), []
        return digits

    def dtmf(self, digits: str) -> None:
        for d in digits:
            self._digits.put_nowait(d)

    def write(self, frame: bytes) -> None:
        """Send one frame. Queued key presses take the place of audio while they last."""
        self.wrote = time.monotonic()
        if not self._dtmf and self._gap == 0 and not self._digits.empty():
            code = "0123456789*#".index(self._digits.get_nowait())
            steps = [(struct.pack(">BBH", code, 10, KEY_TICK * (i + 1)), i == 0) for i in range(8)]
            steps += [(struct.pack(">BBH", code, 0x80 | 10, KEY_TICK * 8), False)] * 3
            self._dtmf, self._event_ts = steps, self._ts
        if self._dtmf:
            payload, marker = self._dtmf.pop(0)
            self._send(self.te or TE, payload, self._event_ts, marker)
            if not self._dtmf:
                self._gap = 5  # 100 ms between keys
        else:
            self._gap = max(0, self._gap - 1)
            if self.l16 is None:
                self._send(0, compress(self._down(frame)), self._ts, False)
            else:
                self._send(self.l16, swap(frame), self._ts, False)
        self._ts = (self._ts + (SAMPLES // 2 if self.l16 is None else SAMPLES)) & 0xFFFFFFFF

    def _send(self, pt: int, payload: bytes, ts: int, marker: bool) -> None:
        if self._dest:
            head = struct.pack(">BBHII", 0x80, pt | (0x80 if marker else 0), self._seq, ts, self._ssrc)
            self._transport.sendto(head + payload, self._dest)
        self._seq = (self._seq + 1) & 0xFFFF

    def close(self) -> None:
        self._transport.close()


UNANSWERED_MAX = 1500  # 0570 numbers play their menu and keep the queue before the answer


@dataclass
class SipCall:
    """A call, usually an outgoing one. `ringing`, `early` (there is sound before the answer) and `answered` are events;
    `ended` resolves to the reason."""

    phone: SipPhone
    to: str
    rtp: Rtp
    call_id: str = field(default_factory=lambda: token(12))
    tag: str = field(default_factory=token)
    ringing: asyncio.Event = field(default_factory=asyncio.Event)
    early: asyncio.Event = field(default_factory=asyncio.Event)
    answered: asyncio.Event = field(default_factory=asyncio.Event)
    ended: asyncio.Future = field(default_factory=lambda: asyncio.get_running_loop().create_future())
    _confirmed: bool = True
    _cseq: int = 1
    _to_header: str = ""
    _target: str = ""
    _routes: list[str] = field(default_factory=list)
    _invite: str = ""
    _ack: str = ""
    _cancelled: bool = False
    _proceeding: bool = False  # any 1xx: from here on a CANCEL is allowed, and needed
    _canceling: asyncio.Task | None = None
    _inviting: asyncio.Task | None = None
    _ok: str = ""  # incoming: our answer, until its receipt is confirmed
    _ok_for: str = ""

    def read(self) -> bytes:
        return self.rtp.read()

    def write(self, frame: bytes) -> None:
        self.rtp.write(frame)

    def pressed(self) -> str:
        return self.rtp.pressed()

    def dtmf(self, digits: str) -> bool:
        if not self.rtp.can_dtmf:
            return False
        self.rtp.dtmf(digits)
        return True

    def _finish(self, reason: str) -> None:
        if not self.ended.done():
            self.ended.set_result(reason)
            self.rtp.close()
            self.phone.calls.pop(self.call_id, None)

    async def hangup(self) -> bool:
        """End the call. False if the PBX never confirmed it, so the call may still be up."""
        if self.answered.is_set():
            if self.ended.done():
                return self._confirmed
            bye = self._request("BYE")
            self._finish("local")
            self._confirmed = await self._bye(bye)
        elif self._inviting and not self._inviting.done():
            self._cancelled = True
            if self._proceeding:
                self._send_cancel()
            # The INVITE ends in 487, or in 200 if they answered just then, which is hung up there.
            await asyncio.wait({self._inviting}, timeout=2 * TIMEOUT)
            if not self._inviting.done():
                self._confirmed = False
            self._finish("cancelled")
        return self._confirmed

    async def _bye(self, bye: str) -> bool:
        for _ in range(2):
            r = await self.phone.transact(bye)
            if r is not None:
                return r.status < 300 or r.status in (408, 481)
            self._cseq += 1  # a new transaction
            m = Message.parse(bye.encode())
            bye = bye.replace(m.branch, "z9hG4bK" + token()).replace(f"CSeq: {m.get('cseq')}", f"CSeq: {self._cseq} BYE")
        log.error("the PBX did not confirm the hang-up of call %s", self.call_id)
        return False

    def _send_cancel(self) -> None:
        if self._canceling is None:
            self._canceling = asyncio.create_task(self.phone.transact(self._cancel()))

    def _request(self, method: str, cseq: int | None = None, branch: str | None = None) -> str:
        if cseq is None:
            self._cseq += 1
            cseq = self._cseq
        return self.phone.build(method, self._target or self.phone.uri(self.to), self.call_id, cseq, self.tag,
                                self._to_header or f"<{self.phone.uri(self.to)}>", branch=branch, routes=self._routes)

    def _cancel(self) -> str:
        sent = Message.parse(self._invite.encode())
        return self.phone.build("CANCEL", self.phone.uri(self.to), self.call_id, int(sent.get("cseq").split()[0]), self.tag,
                                f"<{self.phone.uri(self.to)}>", branch=sent.branch)

    async def run_invite(self) -> None:
        auth, tries = "", 0
        try:
            while True:
                extra = (f"{auth}\r\n" if auth else "") + "Content-Type: application/sdp\r\n"
                self._invite = self.phone.build("INVITE", self.phone.uri(self.to), self.call_id, self._cseq, self.tag,
                                                f"<{self.phone.uri(self.to)}>", extra=extra, body=self.phone.sdp(self.rtp.port))
                r = await self.phone.transact(self._invite, on_provisional=self._provisional, patience=UNANSWERED_MAX)
                if r is None:
                    if self._proceeding:
                        self._send_cancel()
                        self._confirmed = await self._canceling is not None
                    return self._finish("cancelled" if self._cancelled else "no-answer")
                if r.status >= 300:
                    sent = Message.parse(self._invite.encode())
                    self.phone.send(self.phone.build("ACK", self.phone.uri(self.to), self.call_id, self._cseq, self.tag,
                                                     r.get("to"), branch=sent.branch))
                if r.status in (401, 407) and tries == 0 and not self._cancelled:
                    tries += 1
                    auth = self.phone.authorization(r, "INVITE", self.phone.uri(self.to))
                    self._cseq += 1
                    self._proceeding = False
                    continue
                break
            if r.status >= 300:
                log.info("call failed: %s", r.first)
                return self._finish("cancelled" if self._cancelled else REASONS.get(r.status, f"failed ({r.status})"))
            self._to_header, self._target = r.get("to"), uri_of(r.get("contact")) or self.phone.uri(self.to)
            self._routes = [x.strip() for v in r.all("record-route") for x in v.split(",")][::-1]
            self._ack = self._request("ACK", cseq=self._cseq)
            self.phone.send(self._ack)
            if self._cancelled or not self._apply_sdp(r.body):
                reason = "cancelled" if self._cancelled else "failed (no common codec)"
                self._confirmed = await self._bye(self._request("BYE"))
                return self._finish(reason)
            self.answered.set()
        except Exception as e:
            log.exception("INVITE failed")
            if self._proceeding and not self.answered.is_set():
                self._send_cancel()
                await self._canceling
            self._finish(f"failed ({e})")

    def _provisional(self, r: Message) -> None:
        self._proceeding = True
        if r.status > 100:
            if self._apply_sdp(r.body):
                self.early.set()
            self.ringing.set()
        if self._cancelled:
            self._send_cancel()

    def _apply_sdp(self, body: str, running: bool = False) -> bool:
        """Settle for one codec of the PBX: L16 if it is there, but a call that runs keeps the one it has. False if there is none for us."""
        def number(codec: str) -> int | None:
            found = re.findall(rf"^a=rtpmap:(\d+) {codec}\s*$", body, re.M | re.I)
            return next((int(n) for n in found if n in listed and 96 <= int(n) <= 127), None)
        ip = re.search(r"^c=IN IP4 (\S+)", body, re.M)
        media = re.search(r"^m=audio (\d+) RTP/AVP ([\d ]+)", body, re.M)
        if not ip or not media or media[1] == "0":
            return False
        listed = media[2].split()
        l16 = number("L16/16000(?:/1)?")
        if "0" not in listed and l16 is None:
            return False
        if running and self.rtp.l16 is None and "0" in listed:
            l16 = None
        self.rtp.aim(ip[1], int(media[1]), number("telephone-event/8000(?:/1)?"), l16)
        return True

    def _sdp(self) -> str:
        """Ours, with the codec in use."""
        return self.phone.sdp(self.rtp.port, self.rtp.l16, self.rtp.l16 is None, self.rtp.te)

    def on_request(self, m: Message, addr) -> None:
        if m.method == "BYE":
            self.phone.reply(m, 200, "OK", addr)
            self._finish("remote")
        elif m.method == "INVITE" and m.get("cseq") == self._ok_for:
            if self._ok:
                self.phone.send(self._ok, addr)  # our answer was lost
        elif m.method == "ACK":
            self._ok = ""
        elif m.method in ("INVITE", "UPDATE"):  # session refresh or a new media address
            if m.body and not self._apply_sdp(m.body, running=True):
                self.phone.reply(m, 488, "Not Acceptable Here", addr)
                return
            body = self._sdp() if m.body or m.method == "INVITE" else ""
            self.phone.reply(m, 200, "OK", addr, body=body)
        else:
            self.phone.reply(m, 200, "OK", addr)

    async def confirm(self, addr) -> None:
        """Repeat the answer to an incoming call until the caller confirms it."""
        for wait in (0.5, 1, 2, 4, 4):
            await asyncio.sleep(wait)
            if not self._ok or self.ended.done():
                return
            self.phone.send(self._ok, addr)
        await self.hangup()


class SipPhone(asyncio.DatagramProtocol):
    def __init__(self, server: str, user: str, password: str):
        host, _, port = server.partition(":")
        self._host, self._port = host, int(port or 5060)
        self._user, self._password = user, password
        self._pending: dict[tuple[str, str], asyncio.Queue[Message]] = {}
        self._reg_id, self._reg_tag, self._reg_seq = token(12), token(), 0
        self._refresh: asyncio.Task | None = None
        self._stray: set[asyncio.Task] = set()
        self._transport: asyncio.DatagramTransport | None = None
        self.calls: dict[str, SipCall] = {}
        # Whose calls are answered, and what is told of each. Those of anybody else are left to the other phones.
        self.answers: tuple[str, Callable[[SipCall], None]] | None = None
        self._arriving: dict[str, asyncio.Task] = {}

    @property
    def started(self) -> bool:
        return self._transport is not None and not self._transport.is_closing()

    def moved(self) -> bool:
        """This computer has another address now, so that nothing reaches the phone any more."""
        probe = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            probe.connect(self._server)
            return probe.getsockname()[0] != self.ip
        except OSError:
            return False  # no network at all: nothing to be gained by starting anew
        finally:
            probe.close()

    async def start(self) -> None:
        loop = asyncio.get_running_loop()
        infos = await loop.getaddrinfo(self._host, self._port, family=socket.AF_INET, type=socket.SOCK_DGRAM)
        self._server = infos[0][4]
        probe = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            probe.connect(self._server)
            self.ip = probe.getsockname()[0]
        finally:
            probe.close()
        self._transport, _ = await loop.create_datagram_endpoint(lambda: self, local_addr=(self.ip, 0))
        self.port = self._transport.get_extra_info("sockname")[1]
        try:
            self._refresh = asyncio.create_task(self._keep_registered(await self._register(300)))
        except BaseException:
            self._transport.close()
            raise

    async def stop(self) -> None:
        self.answers = None
        if not self.started:
            if self._refresh:
                self._refresh.cancel()
            return
        try:
            if self._arriving:  # one that is just being answered has to be hung up too
                await asyncio.gather(*self._arriving.values(), return_exceptions=True)
            await asyncio.gather(*(c.hangup() for c in list(self.calls.values())))
            if self._stray:
                await asyncio.wait(set(self._stray), timeout=TIMEOUT)
            if self._refresh:
                self._refresh.cancel()
                await asyncio.wait_for(self._register(0), 3)
        except (SipError, TimeoutError):
            pass
        finally:
            if self._refresh:
                self._refresh.cancel()
            self._transport.close()

    async def _register(self, expires: int) -> int:
        uri, auth = f"sip:{self._host}", ""
        for _ in range(2):
            self._reg_seq += 1
            me = f"<sip:{self._user}@{self._host}>"
            r = await self.transact(self.build("REGISTER", uri, self._reg_id, self._reg_seq, self._reg_tag, me,
                                               extra=(f"{auth}\r\n" if auth else "") + f"Expires: {expires}\r\n"))
            if r is None:
                raise SipError(f"no answer from the PBX at {self._host}:{self._port}")
            if r.status == 200:
                granted = param(r.get("contact"), "expires") or r.get("expires")
                return int(granted) if granted.isdigit() else expires
            if r.status not in (401, 407) or auth:
                break
            auth = self.authorization(r, "REGISTER", uri)
        raise SipError(f"registration failed: {r.first.removeprefix('SIP/2.0 ')}")

    async def _keep_registered(self, granted: int) -> None:
        while True:
            await asyncio.sleep(max(20, granted / 2))
            try:
                granted = await self._register(300)
            except SipError as e:
                log.warning("%s", e)
                granted = 40

    async def dial(self, number: str) -> SipCall:
        if any(c.to == number for c in self.calls.values()):
            raise SipError("a call to this number is already in progress")
        _, rtp = await asyncio.get_running_loop().create_datagram_endpoint(lambda: Rtp(self._server[0]), local_addr=(self.ip, 0))
        call = SipCall(self, number, rtp)
        self.calls[call.call_id] = call
        call._inviting = asyncio.create_task(call.run_invite())
        return call

    async def _take(self, m: Message, user: str, addr) -> None:
        """Answer a call."""
        self.reply(m, 100, "Trying", addr)
        try:
            _, rtp = await asyncio.get_running_loop().create_datagram_endpoint(lambda: Rtp(self._server[0]), local_addr=(self.ip, 0))
        except OSError as e:
            log.warning("cannot take a call: %r", e)
            return self.reply(m, 500, "Server Internal Error", addr)
        if self.answers is None:  # given up meanwhile
            rtp.close()
            return self.reply(m, 480, "Temporarily Unavailable", addr)
        call = SipCall(self, user, rtp, call_id=m.get("call-id"), tag=self._tag(m))
        if not call._apply_sdp(m.body):
            rtp.close()
            return self.reply(m, 488, "Not Acceptable Here", addr)
        call._to_header, call._target = m.get("from"), uri_of(m.get("contact")) or self.uri(user)
        call._routes = [x.strip() for v in m.all("record-route") for x in v.split(",")]
        self.calls[call.call_id] = call
        call._ok_for, call._ok = m.get("cseq"), self.reply(m, 200, "OK", addr, body=call._sdp())
        call._inviting = asyncio.create_task(call.confirm(addr))
        call.answered.set()
        self.answers[1](call)

    # ---- messages ----

    def _tag(self, m: Message) -> str:
        return md5(m.get("call-id") + self._reg_tag)[:12]

    def uri(self, user: str) -> str:
        return f"sip:{user}@{self._host}" + ("" if self._port == 5060 else f":{self._port}")

    def sdp(self, port: int, l16: int | None = L16, pcmu: bool = True, te: int | None = TE) -> str:
        codecs = [(l16, "L16/16000"), (0 if pcmu else None, "PCMU/8000"), (te, "telephone-event/8000")]
        codecs = [(n, c) for n, c in codecs if n is not None]
        return (f"v=0\r\no=hedy {random.getrandbits(31)} 1 IN IP4 {self.ip}\r\ns=hedy\r\nc=IN IP4 {self.ip}\r\nt=0 0\r\n"
                f"m=audio {port} RTP/AVP {' '.join(str(n) for n, _ in codecs)}\r\n" + "".join(f"a=rtpmap:{n} {c}\r\n" for n, c in codecs)
                + (f"a=fmtp:{te} 0-15\r\n" if te is not None else "") + "a=ptime:20\r\na=sendrecv\r\n")

    def authorization(self, r: Message, method: str, uri: str) -> str:
        proxy = r.status == 407
        challenge = r.get("proxy-authenticate" if proxy else "www-authenticate")
        return ("Proxy-Authorization: " if proxy else "Authorization: ") + digest(challenge, method, uri, self._user, self._password)

    def build(self, method, uri, call_id, cseq, tag, to, *, branch=None, extra="", body="", routes=()) -> str:
        return (f"{method} {uri} SIP/2.0\r\nVia: SIP/2.0/UDP {self.ip}:{self.port};branch={branch or 'z9hG4bK' + token()};rport\r\n"
                f"Max-Forwards: 70\r\nFrom: <sip:{self._user}@{self._host}>;tag={tag}\r\nTo: {to}\r\nCall-ID: {call_id}\r\n"
                f"CSeq: {cseq} {method}\r\nContact: <sip:{self._user}@{self.ip}:{self.port}>\r\n"
                + "".join(f"Route: {r}\r\n" for r in routes)
                + f"User-Agent: hedy-agent\r\nAllow: INVITE, ACK, CANCEL, BYE, OPTIONS, UPDATE\r\n{extra}"
                f"Content-Length: {len(body.encode())}\r\n\r\n{body}")

    def send(self, message: str, addr=None) -> None:
        log.debug("> %s", message.split("\r\n", 1)[0])
        self._transport.sendto(message.encode(), addr or self._server)

    async def transact(self, request: str, *, on_provisional=None, patience: float = TIMEOUT) -> Message | None:
        """Send with retransmission; return the final response, or None on timeout."""
        m = Message.parse(request.encode())
        key = (m.branch, m.method)
        queue = self._pending[key] = asyncio.Queue()
        loop = asyncio.get_running_loop()
        deadline, wait, proceeding = loop.time() + TIMEOUT, T1, False
        try:
            self.send(request)
            while (left := deadline - loop.time()) > 0:
                try:
                    r = await asyncio.wait_for(queue.get(), left if proceeding else min(wait, left))
                except TimeoutError:
                    if not proceeding and loop.time() < deadline:
                        self.send(request)
                        wait = wait * 2 if m.method == "INVITE" else min(wait * 2, T2)
                    continue
                if r.status >= 200:
                    return r
                if not proceeding:
                    proceeding, deadline = True, loop.time() + patience
                if on_provisional:
                    on_provisional(r)
            return None
        finally:
            del self._pending[key]

    def reply(self, m: Message, code: int, reason: str, addr, body: str = "") -> str:
        to = m.get("to")
        if "tag=" not in to:
            to += f";tag={self._tag(m)}"
        out = f"SIP/2.0 {code} {reason}\r\n" + "".join(f"Via: {v}\r\n" for v in m.all("via"))
        out += f"From: {m.get('from')}\r\nTo: {to}\r\nCall-ID: {m.get('call-id')}\r\nCSeq: {m.get('cseq')}\r\n"
        out += f"Contact: <sip:{self._user}@{self.ip}:{self.port}>\r\nAllow: INVITE, ACK, CANCEL, BYE, OPTIONS, UPDATE\r\n"
        out += "Content-Type: application/sdp\r\n" if body else ""
        out += f"Content-Length: {len(body.encode())}\r\n\r\n{body}"
        self.send(out, addr)
        return out

    def datagram_received(self, data, addr):
        if addr[0] != self._server[0] or not (m := Message.parse(data)):
            return
        try:
            self._dispatch(m, addr)
        except Exception:
            log.exception("bad SIP message")

    def _drop_stray(self, m: Message) -> None:
        """Somebody answered a call that has been given up here: accept it and hang up."""
        target = uri_of(m.get("contact"))
        cseq, tag = int(m.get("cseq").split()[0]), param(m.get("from"), "tag")
        routes = [x.strip() for v in m.all("record-route") for x in v.split(",")][::-1]
        self.send(self.build("ACK", target, m.get("call-id"), cseq, tag, m.get("to"), routes=routes))
        job = asyncio.create_task(self.transact(self.build("BYE", target, m.get("call-id"), cseq + 1, tag, m.get("to"), routes=routes)))
        self._stray.add(job)
        job.add_done_callback(self._stray.discard)

    def _dispatch(self, m: Message, addr) -> None:
        log.debug("< %s", m.first)
        call = self.calls.get(m.get("call-id"))
        if m.status:
            if queue := self._pending.get((m.branch, m.method)):
                queue.put_nowait(m)
            elif call and m.method == "INVITE" and 200 <= m.status < 300 and call._ack:
                self.send(call._ack)  # our ACK was lost
            elif m.method == "INVITE" and 200 <= m.status < 300:
                self._drop_stray(m)
        elif call:
            call.on_request(m, addr)
        elif m.method == "INVITE":
            user, name = re.sub(r"^sips?:|@.*$", "", uri_of(m.get("from"))), m.get("call-id")
            if self.answers is None or user != self.answers[0]:
                self.reply(m, 480, "Temporarily Unavailable", addr)
            elif name not in self._arriving:
                self._arriving[name] = task = asyncio.create_task(self._take(m, user, addr))
                task.add_done_callback(lambda t: self._arriving.pop(name, None))
        elif m.method in ("OPTIONS", "NOTIFY", "MESSAGE", "CANCEL"):
            self.reply(m, 200, "OK", addr)  # an SMS forwarded to every phone is accepted and dropped
        elif m.method != "ACK":
            self.reply(m, 481, "Call Does Not Exist", addr)
