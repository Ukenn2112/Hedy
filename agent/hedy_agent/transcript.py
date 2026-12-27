"""Transcript deltas joined into short segments, each translated as soon as it is complete."""

from __future__ import annotations

import asyncio
import logging
import re
from collections.abc import Awaitable, Callable
from dataclasses import dataclass

log = logging.getLogger("hedy.transcript")
GAP = 1.2  # seconds without new words that end a segment
_END = re.compile(r"[。！？!?]\s*$|[a-zà-ÿ]{2,}\.\s*$", re.I)
_CJK = "\u3000-\u30ff\u4e00-\u9fff\uff00-\uffef"
_CJK_SPACE = re.compile(f"(?<=[{_CJK}]) +| +(?=[{_CJK}])")
_CLAUSE = re.compile(r"[、，,；;]\s*$")
CLAUSE_LEN = 24  # translate a long turn clause by clause instead of waiting for its end
_SPLIT = re.compile(r"(?<=[。！？!?、，])")


@dataclass
class Segment:
    id: int
    side: str  # "callee", "assistant" or "owner"
    text: str
    start_ms: int
    translation: str = ""


class Transcript:
    def __init__(self, emit: Callable[[dict], None], translate: Callable[[str, list[Segment]], Awaitable[str]] | None):
        self._emit, self._translate = emit, translate
        self._open: dict[str, Segment] = {}
        self._last: dict[str, float] = {}
        self._jobs: set[asyncio.Task] = set()
        self._n = 0
        self._under: dict[str, int] = {}  # the line of a side that somebody else began to speak into,
        self._crossed: dict[str, tuple[int, int]] = {}  # with which line, and how long it was by then
        self.segments: list[Segment] = []

    def repeats(self, side: str, size: int = 24, back: int = 200) -> bool:
        """Whether the latest words of a side are ones that it has said shortly before, as a recording in a loop does."""
        said = "".join(s.text for s in [*self.segments, *([self._open[side]] if side in self._open else [])] if s.side == side)
        said = re.sub(r"[\W_]+", "", said)[-back:]
        return len(said) >= 2 * size and said[-size:] in said[:-size]

    def since(self, side: str) -> str:
        """What a side has said since anybody else began their latest line."""
        lines = sorted([*self.segments, *self._open.values()], key=lambda s: s.id)
        after = max((s.id for s in lines if s.side != side), default=0)
        crossed, size = self._crossed.get(side, (0, 0))
        if crossed == after:  # their line was not finished then
            lines = [Segment(after + 1, side, s.text[size:], 0) if s.id == self._under.get(side) else s for s in lines]
        return "".join(s.text for s in lines if s.side == side and s.id > after)

    @property
    def mark(self) -> int:
        """The place in the conversation that `dialogue` starts from; a line that is still being spoken comes after it."""
        return min((s.id for s in self._open.values()), default=self._n + 1) - 1

    def dialogue(self, mark: int, limit: int = 8) -> list[tuple[str, str]]:
        """What the callee and the assistant have said since then, up to the latest words of the callee."""
        lines = [(s.side, s.text) for s in sorted([*self.segments, *self._open.values()], key=lambda s: s.id) if s.id > mark and s.side != "owner" and s.text.strip()]
        while lines and lines[-1][0] != "callee":
            lines.pop()
        return lines[-limit:]

    def add(self, side: str, delta: str, start_ms: int, now: float) -> None:
        for piece in filter(None, _SPLIT.split(delta)):
            seg = self._open.get(side)
            if seg is None:
                if not piece.strip(" 。、，.,!?！？-\n"):
                    continue
                self._n += 1
                for s in self._open.values():
                    self._under[s.side], self._crossed[s.side] = s.id, (self._n, len(s.text))
                seg = self._open[side] = Segment(self._n, side, "", start_ms)
            seg.text += piece
            self._last[side] = now
            size = len(seg.text.strip())
            if size >= 4 and _END.search(seg.text) or size >= CLAUSE_LEN and _CLAUSE.search(seg.text):
                self._close(side)
            else:
                self._emit({"type": "partial", "id": seg.id, "side": side, "text": seg.text.strip()})

    def tick(self, now: float) -> None:
        for side in [s for s in self._open if now - self._last[s] >= GAP]:
            self._close(side)

    def _close(self, side: str) -> None:
        seg = self._open.pop(side)
        seg.text = _CJK_SPACE.sub("", seg.text.strip()).lstrip("、，,-").lstrip()
        self.segments.append(seg)
        self._emit({"type": "text", "id": seg.id, "side": side, "text": seg.text, "start": round(seg.start_ms / 1000, 1)})
        if self._translate:
            job = asyncio.create_task(self._run(seg, self.segments[-7:-1]))
            self._jobs.add(job)
            job.add_done_callback(self._jobs.discard)

    async def _run(self, seg: Segment, context: list[Segment]) -> None:
        try:
            seg.translation = await asyncio.wait_for(self._translate(seg.text, context), 15)
        except Exception as e:
            log.warning("translation failed: %s", e)
            self._emit({"type": "translation", "id": seg.id, "text": "", "error": str(e) or type(e).__name__})
        else:
            self._emit({"type": "translation", "id": seg.id, "text": seg.translation})

    def flush(self) -> None:
        for side in list(self._open):
            self._close(side)

    async def finish(self) -> None:
        self.flush()
        if self._jobs:
            await asyncio.wait(set(self._jobs), timeout=15)

    def history(self, limit: int = 60) -> list[dict]:
        """For resuming a lost session."""
        roles = {"callee": ("user", "input_text"), "assistant": ("assistant", "output_text"), "owner": ("user", "input_text")}
        return [{"type": "message", "role": roles[s.side][0], "content": [{"type": roles[s.side][1], "text": f"[The owner, talking with the callee in person:] {s.text}" if s.side == "owner" else s.text}]}
                for s in sorted(self.segments, key=lambda s: s.id)[-limit:]]
