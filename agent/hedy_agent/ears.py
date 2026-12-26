"""Writes down what the owner says while they talk with the callee themselves."""

from __future__ import annotations

import asyncio
import base64
import logging
import re
from collections.abc import Callable

from openai import AsyncOpenAI

from .audio import RATE, Resampler, level
from .brief import Brief

log = logging.getLogger("hedy.ears")
LOUD = 250
PAUSE, LONG = 35, 750  # frames of 20 ms: a turn ends after a pause, or at the latest after 15 s
CODES = {"japanese": "ja", "english": "en", "chinese": "zh", "mandarin": "zh", "korean": "ko", "french": "fr", "german": "de", "spanish": "es", "italian": "it", "portuguese": "pt",
         "vietnamese": "vi", "thai": "th", "russian": "ru", "indonesian": "id"}


def hints(b: Brief) -> dict:
    """What helps to understand a few words spoken on a phone line: the language, the names and terms of this call."""
    codes = [code for name, code in CODES.items() if name in b.language.lower()]
    text = "\n".join([b.objective, b.callee, *b.facts, *b.ask, *b.background])
    terms = [p.strip() for p in re.split(r"[（）()、,/]", b.owner_name)] + re.findall(r"[「『“\"]([^「」『』“”\"\n]{2,30})[」』”\"]", text) + re.findall(r"[（(]([^（）()\n]{2,20})[）)]", text)
    if codes[:1] == ["ja"]:
        terms += ["お電話代わりました", "と申します"]
    found = {"prompt": f"One side of a phone call in {b.language}: a customer, {b.owner_name or 'the caller'}, talks with {b.callee}.", "keywords": [t for t in dict.fromkeys(terms) if 1 < len(t) <= 30][:40]}
    return found | ({"languages": codes[:1]} if codes else {})


class Ears:
    """`hear(frame)` takes 20 ms at a time; `on_words(text)` gets the words as they come.

    It is only a help for whoever reads along: if it fails, the call goes on without it."""

    def __init__(self, client: AsyncOpenAI, model: str, on_words: Callable[[str], None], about: dict | None = None):
        self._client, self._model, self._on_words, self._about = client, model, on_words, about or {}
        self._out: asyncio.Queue[bytes | None] = asyncio.Queue(maxsize=1500)
        self._quiet = self._length = 0  # frames since the last sound, and in this turn
        self._task = asyncio.create_task(self._run())

    def hear(self, frame: bytes) -> None:
        if self._task.done():
            return
        if level(frame) > LOUD:
            self._quiet, self._length = 0, max(self._length, 1)
        elif self._length:
            self._quiet += 1
        try:
            self._out.put_nowait(frame)
            if self._length:
                self._length += 1
                if self._quiet >= PAUSE or self._length >= LONG:
                    self._quiet = self._length = 0
                    self._out.put_nowait(None)
        except asyncio.QueueFull:
            self._task.cancel()

    async def _run(self) -> None:
        try:
            async with self._client.realtime.connect(extra_query={"intent": "transcription"}) as conn:
                await conn.session.update(session={"type": "transcription", "audio": {"input": {
                    "format": {"type": "audio/pcm", "rate": 24000}, "transcription": {"model": self._model} | self._about, "turn_detection": None}}})
                sending = asyncio.create_task(self._send(conn))
                try:
                    async for e in conn:
                        if e.type == "conversation.item.input_audio_transcription.delta":
                            self._on_words(e.delta)
                        elif e.type == "error":
                            log.warning("transcribing the owner: %s", e.error.message)
                finally:
                    sending.cancel()
                    await asyncio.gather(sending, return_exceptions=True)
        except Exception as e:
            log.warning("the owner's words are not written down: %r", e)

    async def _send(self, conn) -> None:
        up = Resampler(3, 2, RATE, 7900, 32)  # it takes linear samples at 24 kHz only
        while True:
            frames = [await self._out.get()]
            while frames[-1] is not None and len(frames) < 5:
                frames.append(await self._out.get())
            if audio := up(b"".join(f for f in frames if f)):
                await conn.input_audio_buffer.append(audio=base64.b64encode(audio).decode())
            if frames[-1] is None:
                await conn.input_audio_buffer.commit()

    async def close(self) -> None:
        if not self._task.done() and self._length:
            self._out.put_nowait(None)
            await asyncio.wait({self._task}, timeout=1.5)  # for the last words
        self._task.cancel()
        await asyncio.gather(self._task, return_exceptions=True)
