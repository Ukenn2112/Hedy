"""The connection to hedy-gateway, which passes `ai.` messages between this program and the app (docs/protocol.md)."""

from __future__ import annotations

import asyncio
import base64
import hashlib
import hmac
import json
import logging
import os
import struct
import time
import uuid
from collections.abc import Callable
from urllib.parse import parse_qs, urlparse

from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305

log = logging.getLogger("hedy.gateway")
PING_EVERY, DEAD_AFTER = 30.0, 75.0
PART = 9000  # bytes of JSON in one part: 12 000 as base64
MAX_WHOLE = 12000


def b64d(s: str) -> bytes:
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


def _hmac(key: bytes, data: bytes) -> bytes:
    return hmac.new(key, data, hashlib.sha256).digest()


class Pairing:
    def __init__(self, uri: str):
        u, q = urlparse(uri), parse_qs(urlparse(uri).query)
        if u.scheme != "hedy" or not {"device", "psk", "direct"} <= q.keys():
            raise ValueError("HEDY_PAIR is not a pairing address (hedy://pair?…) with a direct address")
        self.device, self.psk, self.direct = b64d(q["device"][0]), b64d(q["psk"][0]), q["direct"]


class Channel:
    """One encrypted control session (protocol §2)."""

    def __init__(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter):
        self._r, self._w = reader, writer
        self._rx = self._tx = 0

    @classmethod
    async def open(cls, pairing: Pairing, address: str) -> Channel:
        host, _, port = address.rpartition(":")
        self = cls(*await asyncio.open_connection(host.strip("[]"), int(port)))
        try:
            own = X25519PrivateKey.generate()
            hello = b"HDY1\x01" + pairing.device + own.public_key().public_bytes_raw() + os.urandom(16)
            self._frame(hello)
            answer = await self._read()
            if len(answer) != 69 or answer[:5] != b"HDY1\x02":
                raise ConnectionError("not a Hedy gateway")
            shared = own.exchange(X25519PublicKey.from_public_bytes(answer[5:37]))
            th = hashlib.sha256(hello + answer[5:53]).digest()
            prk, blocks = _hmac(pairing.psk, shared), [b""]
            for i in (1, 2, 3):  # HKDF-Expand to 96 bytes
                blocks.append(_hmac(prk, blocks[-1] + b"hedy v1 control" + th + bytes([i])))
            if not hmac.compare_digest(_hmac(blocks[3], b"server" + th)[:16], answer[53:]):
                raise ConnectionError("the gateway could not prove who it is")
            self._seal, self._unseal = ChaCha20Poly1305(blocks[1]), ChaCha20Poly1305(blocks[2])
        except BaseException:
            self.close()
            raise
        return self

    def _frame(self, data: bytes) -> None:
        self._w.write(struct.pack(">H", len(data)) + data)

    async def _read(self) -> bytes:
        return await self._r.readexactly(struct.unpack(">H", await self._r.readexactly(2))[0])

    def send(self, message: dict) -> None:
        self._frame(self._seal.encrypt(struct.pack("<4xQ", self._tx), json.dumps(message, ensure_ascii=False, separators=(",", ":")).encode(), None))
        self._tx += 1

    async def receive(self) -> dict:
        plain = self._unseal.decrypt(struct.pack("<4xQ", self._rx), await self._read(), None)
        self._rx += 1
        return json.loads(plain)

    async def drain(self) -> None:
        await self._w.drain()

    def close(self) -> None:
        self._w.close()


def parts(message: dict) -> list[dict]:
    """A long message in pieces that fit a frame."""
    whole = json.dumps(message, ensure_ascii=False, separators=(",", ":")).encode()
    if len(whole) <= MAX_WHOLE:
        return [message]
    pieces, name = [whole[i:i + PART] for i in range(0, len(whole), PART)], uuid.uuid4().hex
    to = {"device": message["device"]} if "device" in message else {}
    return [{"t": "ai.part", "id": name, "n": n, "of": len(pieces), "data": base64.urlsafe_b64encode(p).rstrip(b"=").decode()} | to
            for n, p in enumerate(pieces)]


class Joiner:
    """Puts messages that came in parts together again."""

    def __init__(self):
        self._parts: dict[tuple, list[str]] = {}

    def add(self, m: dict) -> dict | None:
        if m.get("t") != "ai.part":
            return m
        key = (m.get("device"), m["id"])
        if m["n"] == 0:
            self._parts[key] = []
            while len(self._parts) > 4:
                del self._parts[next(iter(self._parts))]
        got = self._parts.get(key)
        if got is None or m["n"] != len(got) or m["of"] > 20:  # one was lost
            self._parts.pop(key, None)
            return None
        got.append(m["data"])
        if len(got) < m["of"]:
            return None
        del self._parts[key]
        whole = json.loads(b"".join(map(b64d, got)))
        return whole | ({"device": m["device"]} if "device" in m else {})


class Gateway:
    """Stays connected. Messages that cannot be sent are dropped, for the app asks for the state again when it is
    back. Only pushes wait, because they are for a phone that is not connected."""

    def __init__(self, pairing: Pairing, on_message: Callable[[dict], None], model_host: str = ""):
        """`model_host` (host:port) is where the model is: the gateway is asked for a way there over its own lines."""
        self._pairing, self._on_message, self._model_host = pairing, on_message, model_host
        self.detour = ""  # host:port of that way, "" if it has none
        self._channel: Channel | None = None
        self._waiting: dict[str, tuple[float, dict]] = {}  # the latest push of each call, and until when it is of use

    def send(self, message: dict) -> None:
        if self._channel:
            for m in parts(message):
                self._channel.send(m)
        elif message["t"] == "ai.push":
            self._waiting[message["id"]] = time.monotonic() + (80 if message["kind"] == "question" else 86400), message

    async def run(self) -> None:
        wait = 1.0
        while True:
            for address in self._pairing.direct:
                try:
                    async with asyncio.timeout(10):
                        channel = await Channel.open(self._pairing, address)
                except Exception as e:  # a wrong key shows as a closed connection
                    log.warning("cannot connect to the gateway at %s: %s", address, str(e) or type(e).__name__)
                    continue
                log.warning("connected to the gateway at %s", address)
                since = time.monotonic()
                try:
                    await self._stay(channel, address.rpartition(":")[0])
                except Exception as e:
                    log.warning("connection to the gateway lost: %s", str(e) or type(e).__name__)
                finally:
                    self._channel = None
                    channel.close()
                if time.monotonic() - since > 60:  # not when another assistant keeps taking our place
                    wait = 1.0
                break
            await asyncio.sleep(wait)
            wait = min(wait * 2, 60.0)

    async def _stay(self, channel: Channel, host: str) -> None:
        channel.send({"t": "hello", "app": "hedy-agent", "wants": ["agent"]} | ({"forward": self._model_host} if self._model_host else {}))
        self._channel = channel
        for until, message in self._waiting.values():
            if time.monotonic() < until:
                self.send(message)
        self._waiting.clear()

        async def ping() -> None:
            while True:
                await asyncio.sleep(PING_EVERY)
                channel.send({"t": "ping", "n": 0})
                await channel.drain()

        pinging, joiner = asyncio.create_task(ping()), Joiner()
        try:
            while True:
                async with asyncio.timeout(DEAD_AFTER):
                    m = await channel.receive()
                if m.get("t") == "forward":
                    self.detour = f"{host}:{int(m['port'])}"
                    log.warning("the gateway has a way to the model at %s", self.detour)
                if str(m.get("t", "")).startswith("ai."):
                    try:
                        if whole := joiner.add(m):
                            self._on_message(whole)
                    except Exception:
                        log.exception("handling %s failed", m["t"])
        finally:
            pinging.cancel()
