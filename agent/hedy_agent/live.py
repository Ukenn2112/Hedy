"""One GPT-Live session over WebSocket, with linear audio at 16 kHz both ways, or G.711 where the way is narrow."""

from __future__ import annotations

import asyncio
import base64
import json
import logging
import ssl
import time
from collections.abc import Callable
from functools import cache

from openai import AsyncOpenAI

from .audio import FRAME, RATE, SILENCE, compress, expand, from_narrow, level, louder, to_narrow

log = logging.getLogger("hedy.live")
START_TIMEOUT = 15
APPEND_TOKENS = 420  # the limit is 500
AUDIO_TIMEOUT = 4.0  # the model streams even its silence, so a gap means a dead connection
DOUBT = 0.8  # after such a gap, see whether the home line still reaches the model
ANSWERS = 1.0  # how long the model's host may take for that
DETOUR_BATCH = 5  # frames in one message on the detour: a slow line, and each message has its overhead
WIDE, NARROW = {"type": "audio/pcm", "rate": RATE}, {"type": "audio/pcmu", "rate": 8000}  # 340 and 85 kbit/s each way, in Base64


def chunks(text: str) -> list[str]:
    """Split by a cautious token estimate: one per non-ASCII character, one per three others."""
    out, start, cost = [], 0, 0.0
    for i, c in enumerate(text):
        cost += 1 if ord(c) > 127 else 1 / 3
        if cost > APPEND_TOKENS:
            out.append(text[start:i])
            start, cost = i, 1.0
    return out + [text[start:]]


class LiveError(RuntimeError):
    pass


class Unreachable(LiveError):
    """No connection, rather than a refusal: worth another try."""


@cache
def _tls() -> ssl.SSLContext:
    return ssl.create_default_context()


def model_host(client: AsyncOpenAI) -> str:
    return f"{client.base_url.host}:{client.base_url.port or 443}"


async def reachable(name: str, host: str, port: int, limit: float = ANSWERS) -> bool:
    """Does `name` answer at this address? With TLS, for a proxy on the way may accept any connection by itself."""
    try:
        async with asyncio.timeout(limit):
            _, w = await asyncio.open_connection(host, port, ssl=_tls(), server_hostname=name)
        w.transport.abort()
        return True
    except (OSError, TimeoutError):  # also a certificate that is not theirs
        return False


class Playback:
    """The model's audio, one frame at a time.

    The model streams continuously, pauses included, and a little faster than real time. Played
    as is, any head start would stay as a delay for the rest of the call, so while there is a
    backlog, pauses longer than PAUSE are cut short.
    """

    PAUSE, TARGET, QUIET = 8, 4, 60.0

    def __init__(self) -> None:
        self._buf = bytearray()
        self._quiet_run = 0
        self.max_depth = 0

    @property
    def depth(self) -> int:
        return len(self._buf) // FRAME

    def put(self, data: bytes) -> None:
        self._buf += data
        self.max_depth = max(self.max_depth, self.depth)

    @classmethod
    def is_loud(cls, frame: bytes) -> bool:
        return level(frame) >= cls.QUIET

    def loud(self) -> bool:
        """Is the next frame speech?"""
        return self.depth > 0 and self.is_loud(self.at(0))

    def at(self, n: int) -> bytes:
        return bytes(self._buf[n * FRAME:(n + 1) * FRAME])

    def clear(self) -> None:
        self._buf.clear()

    def get(self, trim: bool = True) -> bytes:
        while len(self._buf) >= FRAME:
            frame = bytes(self._buf[:FRAME])
            del self._buf[:FRAME]
            if self.is_loud(frame):
                self._quiet_run = 0
                return frame
            self._quiet_run += 1
            if not trim or self._quiet_run <= self.PAUSE or self.depth <= self.TARGET:
                return frame
        return SILENCE


class Live:
    """`on_event(dict)` gets every server event except audio, which goes to `play`.

    `detour` (host:port) is where the gateway passes connections on to the model's host over another line than
    this computer's (docs/protocol.md §9), if there is such a way. It is taken when the home line does not reach the model,
    or at once if that is known (`home=False`)."""

    HOME: dict = {}  # tests: another address for the home line's way to the model

    def __init__(self, client: AsyncOpenAI, session: dict, on_event: Callable[[dict], None], gain: float = 1.0, detour: str = "", within: float = START_TIMEOUT, home: bool = True):
        self._client, self._session, self._on_event = client, session, on_event
        self._gain = gain
        self._out: asyncio.Queue[dict] = asyncio.Queue(maxsize=500)
        self._tasks: list[asyncio.Task] = []
        self._finalized = asyncio.Event()
        self.closing = False
        self._cm = None
        self.lost: asyncio.Future[str] = asyncio.get_running_loop().create_future()
        self.play = Playback()
        self.seconds = 0.0
        self._heard = 0.0
        self._detour, self.detoured, self._within = detour, False, within
        self._try_home, self.home_dead = home, False
        self._doubting: asyncio.Task | None = None
        self._batch: list[bytes] = []
        self._rest = b""  # half a sample, if a piece of the model's sound ends with one
        self._up, self._down = from_narrow(), to_narrow()  # for the detour

    async def _home(self) -> bool:
        url = self._client.base_url
        return await reachable(url.host, self.HOME.get("host", url.host), self.HOME.get("port", url.port or 443))

    async def _way(self) -> dict:
        """Where to connect to. Only the address changes: it is the same TLS session with the model's host."""
        if not self._detour or self._try_home and await self._home():
            return self.HOME
        self.detoured = True
        log.warning("the home line does not reach the model; going through the gateway")
        host, _, port = self._detour.rpartition(":")
        return {"host": host, "port": int(port)}

    async def start(self) -> None:
        try:
            async with asyncio.timeout(self._within):
                way = await self._way()
                self._cm = self._client.live.connect(**({"websocket_connection_options": way} if way else {}))
                self._conn = await self._cm.__aenter__()
                audio = self._session.get("audio", {}) | {"format": NARROW if self.detoured else WIDE}  # a mobile line may not carry more
                await self._conn.send({"type": "session.start", "event_id": "start", "session": self._session | {"audio": audio}})
                async for event in self._conn:
                    d = event.model_dump()
                    if d["type"] == "session.started":
                        break
                    if d["type"] == "error":
                        raise LiveError(d["error"]["message"])
                else:
                    raise LiveError("the session closed before it started")
        except TimeoutError:
            await self._leave()
            raise Unreachable("the model did not answer in time") from None
        except BaseException as e:
            await self._leave()
            if isinstance(e, Exception) and not isinstance(e, LiveError):
                kind = Unreachable if isinstance(e, (OSError, EOFError)) or getattr(e, "status_code", 500) >= 500 else LiveError
                raise kind(f"{type(e).__name__}: {e}") from e
            raise
        self._heard = time.monotonic()
        self._tasks = [asyncio.create_task(self._receive()), asyncio.create_task(self._send())]

    async def _leave(self) -> None:
        if self._cm is None:
            return
        try:
            await self._cm.__aexit__(None, None, None)
        except Exception:
            log.debug("closing the socket failed", exc_info=True)

    def _fail(self, why: str) -> None:
        if not self.closing and not self.lost.done():
            self.lost.set_result(why)

    async def _receive(self) -> None:
        why = "connection closed"
        try:
            async for event in self._conn:
                d = event.model_dump()
                kind = d["type"]
                if kind == "session.output_audio.delta":
                    self._heard = time.monotonic()
                    self.play.put(self._decoded(base64.b64decode(d["delta"])))
                    continue
                if kind == "session.closed":
                    self.seconds = (d.get("usage") or {}).get("seconds") or self.seconds
                    why = f"session closed: {d.get('reason')}"
                    self._finalized.set()
                    break
                try:
                    self._on_event(d)
                except Exception:
                    log.exception("handling %s failed", kind)
        except Exception as e:
            why = f"{type(e).__name__}: {e}"
        self._fail(why)

    def _decoded(self, data: bytes) -> bytes:
        if self.detoured:
            data = self._up(expand(data))
        else:
            data = self._rest + data
            whole = len(data) & ~1
            data, self._rest = data[:whole], data[whole:]
        return data if self._gain == 1 else louder(data, self._gain)

    async def _send(self) -> None:
        try:
            while True:
                await self._conn.send(await self._out.get())
        except Exception as e:
            self._fail(f"{type(e).__name__}: {e}")

    def send(self, event: dict) -> None:
        try:
            self._out.put_nowait(event)
        except asyncio.QueueFull:
            self._fail("the connection stalled")

    def audio(self, frame: bytes) -> None:
        gap = time.monotonic() - self._heard
        if gap > AUDIO_TIMEOUT:
            self._fail("no audio from the model")
        elif gap > DOUBT and self._detour and not (self.detoured or self.lost.done()) and (self._doubting is None or self._doubting.done()):
            self._doubting = asyncio.create_task(self._doubt())
        self._batch.append(compress(self._down(frame)) if self.detoured else frame)
        if len(self._batch) >= (DETOUR_BATCH if self.detoured else 1):
            self.send({"type": "session.input_audio.append", "audio": base64.b64encode(b"".join(self._batch)).decode()})
            self._batch.clear()

    async def _doubt(self) -> None:
        if await self._home():
            await asyncio.sleep(1)  # it is the model that is slow: do not ask without a pause
        elif time.monotonic() - self._heard > DOUBT:
            self.home_dead = True
            self._fail("the home line is dead")

    def tell(self, content: str, *, channel: str = "instructions") -> None:
        """instructions: act on it (may interrupt speech). thinking: just know it."""
        *first, last = chunks(content)
        for i, part in enumerate(first, 1):
            self.send({"type": "session.thinking.append", "delegation_id": None, "content": f"[part {i} of a message, wait for the rest] {part}"})
        self.send({"type": f"session.{channel}.append", "delegation_id": None, "content": last})

    def delegate(self) -> None:
        """Start the backend without waiting for the live model to decide to."""
        self.send({"type": "response.create"})

    def tool_results(self, results: list[tuple[str, dict]]) -> None:
        for call_id, output in results:
            self.send({"type": "response.item.create", "item": {
                "type": "function_call_output", "call_id": call_id, "output": json.dumps(output, ensure_ascii=False)}})
        self.send({"type": "response.create"})

    async def close(self) -> None:
        if self.closing:
            return
        self.closing = True
        if not self.lost.done():
            self.send({"type": "session.close"})
            try:
                await asyncio.wait_for(self._finalized.wait(), 5)
            except TimeoutError:
                log.warning("the model session did not confirm its end")
        tasks = self._tasks + ([self._doubting] if self._doubting else [])
        for t in tasks:
            t.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        await self._leave()
