"""Independent Python implementation of the Hedy app side (protocol v1).

Used by the gateway tests: it checks tests/vectors.json against the
`cryptography` package and drives a real gateway over TCP/UDP.
"""

from __future__ import annotations

import base64
import ctypes
import ctypes.util
import hashlib
import hmac
import json
import os
import socket
import struct
import time
import urllib.parse

from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
from cryptography.hazmat.primitives import serialization


def b64d(s: str) -> bytes:
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


def b64e(b: bytes) -> str:
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


def hkdf_extract(salt: bytes, ikm: bytes) -> bytes:
    return hmac.new(salt, ikm, hashlib.sha256).digest()


def hkdf_expand(prk: bytes, info: bytes, length: int) -> bytes:
    out, t, i = b"", b"", 1
    while len(out) < length:
        t = hmac.new(prk, t + info + bytes([i]), hashlib.sha256).digest()
        out += t
        i += 1
    return out[:length]


def pub_of(priv: bytes) -> bytes:
    return X25519PrivateKey.from_private_bytes(priv).public_key().public_bytes(
        serialization.Encoding.Raw, serialization.PublicFormat.Raw)


def derive(psk: bytes, client_hello: bytes, eph_s: bytes, rand_s: bytes, shared: bytes):
    th = hashlib.sha256(client_hello + eph_s + rand_s).digest()
    okm = hkdf_expand(hkdf_extract(psk, shared), b"hedy v1 control" + th, 96)
    k_c2s, k_s2c, k_confirm = okm[:32], okm[32:64], okm[64:]
    confirm = hmac.new(k_confirm, b"server" + th, hashlib.sha256).digest()[:16]
    return th, k_c2s, k_s2c, k_confirm, confirm


def control_nonce(counter: int) -> bytes:
    return b"\0\0\0\0" + struct.pack("<Q", counter)


def media_nonce(direction: int, seq: int) -> bytes:
    return struct.pack(">I", direction) + b"\0\0\0\0" + struct.pack(">I", seq)


def push_key(psk: bytes) -> bytes:
    return hkdf_expand(hkdf_extract(b"hedy push", psk), b"hedy v1 push", 32)


# ---- Opus via ctypes (libopus from Homebrew or the system) ----
class Opus:
    def __init__(self, rate: int = 16000):
        path = ctypes.util.find_library("opus")
        for cand in (path, "/opt/homebrew/lib/libopus.dylib", "/usr/local/lib/libopus.dylib", "libopus.so.0"):
            if not cand:
                continue
            try:
                self.lib = ctypes.CDLL(cand)
                break
            except OSError:
                continue
        else:
            raise RuntimeError("libopus not found")
        err = ctypes.c_int()
        self.lib.opus_encoder_create.restype = ctypes.c_void_p
        self.lib.opus_decoder_create.restype = ctypes.c_void_p
        self.enc = self.lib.opus_encoder_create(rate, 1, 2048, ctypes.byref(err))  # VOIP
        self.dec = self.lib.opus_decoder_create(rate, 1, ctypes.byref(err))
        self.rate = rate
        self.frame = rate // 50

    def encode(self, pcm: list[int]) -> bytes:
        buf = (ctypes.c_int16 * self.frame)(*pcm)
        out = ctypes.create_string_buffer(400)
        n = self.lib.opus_encode(ctypes.c_void_p(self.enc), buf, self.frame, out, 400)
        if n < 0:
            raise RuntimeError(f"opus_encode {n}")
        return out.raw[:n]

    def decode(self, data: bytes) -> list[int]:
        out = (ctypes.c_int16 * self.frame)()
        n = self.lib.opus_decode(ctypes.c_void_p(self.dec), data, len(data), out, self.frame, 0)
        if n < 0:
            raise RuntimeError(f"opus_decode {n}")
        return list(out[:n])


class Pairing:
    def __init__(self, uri: str):
        u = urllib.parse.urlparse(uri)
        assert u.scheme == "hedy" and u.netloc == "pair", uri
        q = urllib.parse.parse_qs(u.query)
        self.gateway = b64d(q["gw"][0])
        self.name = q.get("name", [""])[0]
        self.device = b64d(q["device"][0])
        self.psk = b64d(q["psk"][0])
        self.direct = q.get("direct", [])
        self.relay = q.get("relay", [None])[0]


class Client:
    """Control session. transport: "direct" (TCP to the first direct address) or "relay"."""

    def __init__(self, pairing: Pairing, host: str | None = None, port: int | None = None, transport: str = "direct"):
        self.p = pairing
        self.transport = transport
        self.buf = b""
        self.tx = self.rx = 0
        if transport == "relay":
            from websockets.sync.client import connect
            url = pairing.relay.replace("https://", "wss://").rstrip("/") + "/v1/app/" + b64e(pairing.gateway)
            self.ws = connect(url, open_timeout=15, max_size=1 << 20)
            self.host = None
        else:
            if host is None:
                h, _, prt = pairing.direct[0].rpartition(":")
                host, port = h.strip("[]"), int(prt)
            self.host, self.port = host, port
            self.sock = socket.create_connection((host, port), timeout=10)
        self._handshake()

    def _write_frame(self, f: bytes):
        if self.transport == "relay":
            self.ws.send(f)
        else:
            self.sock.sendall(struct.pack(">H", len(f)) + f)

    def _read_frame(self, timeout: float | None) -> bytes | None:
        if self.transport == "relay":
            try:
                m = self.ws.recv(timeout=timeout)
            except TimeoutError:
                return None
            if isinstance(m, str):
                return self._read_frame(timeout)
            return m
        return self._read_frame_tcp(timeout)

    def _read_frame_tcp(self, timeout: float | None) -> bytes | None:
        self.sock.settimeout(timeout)
        while True:
            if len(self.buf) >= 2:
                n = struct.unpack(">H", self.buf[:2])[0]
                if len(self.buf) >= 2 + n:
                    f = self.buf[2:2 + n]
                    self.buf = self.buf[2 + n:]
                    return f
            try:
                d = self.sock.recv(65536)
            except socket.timeout:
                return None
            if not d:
                raise ConnectionError("closed by gateway")
            self.buf += d

    def _handshake(self):
        priv = X25519PrivateKey.generate()
        eph_c = priv.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
        ch = b"HDY1\x01" + self.p.device + eph_c + os.urandom(16)
        self._write_frame(ch)
        sh = self._read_frame(10)
        assert sh and len(sh) == 69 and sh[:5] == b"HDY1\x02", sh
        eph_s, rand_s, confirm = sh[5:37], sh[37:53], sh[53:69]
        shared = priv.exchange(X25519PublicKey.from_public_bytes(eph_s))
        _, self.kc2s, self.ks2c, _, want = derive(self.p.psk, ch, eph_s, rand_s, shared)
        assert hmac.compare_digest(want, confirm), "server confirm mismatch"

    def send(self, msg: dict):
        pt = json.dumps(msg, separators=(",", ":")).encode()
        ct = ChaCha20Poly1305(self.kc2s).encrypt(control_nonce(self.tx), pt, None)
        self.tx += 1
        self._write_frame(ct)

    def recv(self, timeout: float | None = 10) -> dict | None:
        f = self._read_frame(timeout)
        if f is None:
            return None
        pt = ChaCha20Poly1305(self.ks2c).decrypt(control_nonce(self.rx), f, None)
        self.rx += 1
        return json.loads(pt)

    def wait(self, t: str, timeout: float = 10, **match) -> dict:
        end = time.time() + timeout
        while time.time() < end:
            m = self.recv(max(0.05, end - time.time()))
            if m is None:
                continue
            if m.get("t") == t and all(m.get(k) == v for k, v in match.items()):
                return m
        raise TimeoutError(f"no {t} {match}")

    def close(self):
        if self.transport == "relay":
            self.ws.close()
        else:
            self.sock.close()


VOICE = 0xB8  # the priority that voice packets carry (DSCP EF)


def want_tos(sock) -> set:
    """A set for the priorities that arrive at `sock`."""
    if sock.family == socket.AF_INET:
        sock.setsockopt(socket.IPPROTO_IP, socket.IP_RECVTOS, 1)
    return set()


def recv_tos(sock, n=2000):
    d, extra, _, addr = sock.recvmsg(n, 64)
    return d, addr, next((v[0] for level, kind, v in extra if level == socket.IPPROTO_IP and kind in (socket.IP_TOS, socket.IP_RECVTOS)), None)


class Media:
    def __init__(self, host: str, media: dict):
        self.key = b64d(media["key"])
        self.session = media["session"]
        self.addr = (host, media["port"])
        self.sock = socket.socket(socket.AF_INET6 if ":" in host else socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.settimeout(0.002)
        self.tos = want_tos(self.sock)
        self.seq = 0
        self.rx_seen = set()
        self.aead = ChaCha20Poly1305(self.key)

    def send(self, ptype: int, plaintext: bytes):
        self.seq += 1
        hdr = struct.pack(">BII", ptype, self.session, self.seq)
        self.sock.sendto(hdr + self.aead.encrypt(media_nonce(0, self.seq), plaintext, hdr), self.addr)

    def send_audio(self, ts: int, opus: bytes):
        self.send(1, struct.pack(">IB", ts, 0) + opus)

    def recv_all(self):
        out = []
        while True:
            try:
                if isinstance(self.sock, socket.socket):
                    d, _, tos = recv_tos(self.sock)
                    self.tos.add(tos)
                else:
                    d, _ = self.sock.recvfrom(2000)
            except (socket.timeout, BlockingIOError):
                return out
            ptype, session, seq = struct.unpack(">BII", d[:9])
            if session != self.session or seq in self.rx_seen:
                continue
            pt = self.aead.decrypt(media_nonce(1, seq), d[9:], d[:9])
            self.rx_seen.add(seq)
            out.append((ptype, pt))
