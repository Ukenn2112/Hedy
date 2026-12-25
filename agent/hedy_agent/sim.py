"""A line whose other end is a second live model playing the callee. No phone is involved."""

from __future__ import annotations

import asyncio
import time

from openai import AsyncOpenAI

from .audio import level
from .brief import Brief
from .config import Config
from .live import Live, Playback

PERSONA = """You are the person who answers the phone at: {callee}. Someone calls you; you are not an assistant and not an AI, you play this role to the end.
Speak {language}, like staff on a real phone in the middle of work: short turns, one or two sentences, everyday spoken language, a filler now and then while you check the book. Pick up with the usual greeting that names the business.
Known about the place: {background}
Invent what staff would know (free slots, prices, rules) and stay consistent. Ask what such a place normally asks before agreeing. {extra}
When the caller says goodbye, say a short goodbye too and nothing more.
Notes from the application are private; act on them without mentioning them.

Backchannel policy: a single soft word where the caller finishes a sentence, not more.
Interruption policy: a short はい or ええ from the caller only means that they are listening: finish your sentence and do not start it again. Stop only when they say something with content. If you both start together, let the caller go first. Say each thing once.
Delegation policy: never delegate."""


class SimLine:
    def __init__(self, cfg: Config, client: AsyncOpenAI, brief: Brief, extra: str = "", voice: str = "harema", early: float = 0):
        self.ringing, self.early, self.answered = asyncio.Event(), asyncio.Event(), asyncio.Event()
        self._early = early  # seconds that it speaks before the call counts as answered
        self.ended: asyncio.Future = asyncio.get_running_loop().create_future()
        self._bye_at: float | None = None
        self._live = Live(client, {
            "model": cfg.live_model, "store": False,
            "instructions": PERSONA.format(callee=brief.callee, language=brief.language, extra=extra,
                                           background="; ".join(brief.background) or "nothing in particular"),
            "audio": {"format": {"type": "audio/pcmu", "rate": 8000}, "output": {"voice": voice}},
            "triggers": [{"type": "decisions", "event_type": "session.output_transcript.delta", "decisions": {"questions": [
                {"type": "predicate", "name": "goodbye", "instructions": "Are the assistant's latest words a final goodbye that ends the phone call?"}]}}],
        }, self._on_event)

    async def dial(self) -> SimLine:
        await self._live.start()
        self.ringing.set()
        self._pickup = asyncio.get_running_loop().call_later(1.5, self._answer)
        return self

    def _answer(self) -> None:
        self._live.play = Playback()
        if self._early:
            self.early.set()
            asyncio.get_running_loop().call_later(self._early, self.answered.set)
        else:
            self.answered.set()
        self._live.tell("The phone rings and you pick it up. Greet now.")

    def _on_event(self, d: dict) -> None:
        if d["type"] == "decision.event":
            p = d["event"]["decision"]["answers"][0]["probability"]
            self._bye_at = time.monotonic() if p > 0.8 else None

    def read(self) -> bytes:
        frame = self._live.play.get()
        now = time.monotonic()
        if self._bye_at and level(frame) >= Playback.QUIET:
            self._bye_at = now
        if not self.ended.done() and (self._live.lost.done() or self._bye_at and now - self._bye_at > 6):
            self.ended.set_result("remote")
        return frame

    def write(self, frame: bytes) -> None:
        if self._bye_at and level(frame) >= Playback.QUIET:
            self._bye_at = time.monotonic()  # the caller is still talking
        self._live.audio(frame)

    def dtmf(self, digits: str) -> bool:
        self._live.tell(f"The caller pressed {' '.join(digits)} on the keypad. Go on accordingly.")
        return True

    async def hangup(self) -> bool:
        self._pickup.cancel()
        if not self.ended.done():
            self.ended.set_result("local")
        await self._live.close()
        return True
