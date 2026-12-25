"""G.711 mu-law helpers and the 20 ms clock shared by every line."""

from __future__ import annotations

import asyncio
import bisect
import math
import operator
import struct
import time
from collections import deque
from pathlib import Path

FRAME = 160  # 20 ms at 8 kHz, one byte per sample
FRAME_S = 0.02
SILENCE = b"\xff" * FRAME


def _decode(b: int) -> int:
    b = ~b & 0xFF
    v = (((b & 0x0F) << 3) + 0x84) << ((b >> 4) & 7)
    return 0x84 - v if b & 0x80 else v - 0x84


ULAW = [_decode(b) for b in range(256)]
_ABS = [abs(v) for v in ULAW]
_RINGBACK = [tuple([f(2 * math.pi * hz * i / 8000) for i in range(FRAME)] for f in (math.cos, math.sin)) for hz in (350, 400, 450, 500)]


_CODES = sorted(range(256), key=lambda c: ULAW[c])
_STEPS = [(ULAW[a] + ULAW[b]) / 2 for a, b in zip(_CODES, _CODES[1:])]
_ENCODE = bytes(_CODES[bisect.bisect(_STEPS, v)] for v in range(-32768, 32768, 4))


def mix(a: bytes, b: bytes) -> bytes:
    """Two frames as one, for somebody who listens to both sides."""
    if a == SILENCE or b == SILENCE:
        return b if a == SILENCE else a
    return bytes(_ENCODE[(max(-32768, min(32767, ULAW[x] + ULAW[y])) + 32768) >> 2] for x, y in zip(a, b))


def louder(gain: float) -> bytes:
    """A table for `frame.translate()` that amplifies mu-law audio."""
    return bytes(min(range(256), key=lambda c: abs(ULAW[c] - v * gain)) for v in ULAW)


def level(frame: bytes) -> float:
    """Mean absolute amplitude; speech is in the hundreds or more, silence near 0."""
    return sum(_ABS[b] for b in frame) / len(frame) if frame else 0.0


class Loudness:
    """Brings a faint voice up to where it is easy to follow, for a person who listens. Some extensions of an exchange arrive 20 dB below its menu."""

    WANTED, SOUND = 1500, 100  # mean amplitude of a voice; anything below is a pause
    OVER_NOISE = 6  # a voice is so much louder than the room behind it
    MOST = 8000  # beyond it the peaks are cut off
    STEPS = [bytes(_ENCODE[(max(-32768, min(32767, round(v * 2 ** (i / 4)))) + 32768) >> 2] for v in ULAW) for i in range(9)]  # up to 12 dB

    def __init__(self):
        self._voice, self._noise, self._step, self._since = 0.0, 0.0, 0, 0

    def __call__(self, frame: bytes) -> bytes:
        now = level(frame)
        self._noise = min(now, self._noise * 1.01 + 0.1)  # the quietest of the last seconds
        if now > max(self.SOUND, self.OVER_NOISE * self._noise):
            self._voice += (now - self._voice) * (0.02 if now > self._voice else 0.01) if self._voice else now
            wanted = min(len(self.STEPS) - 1, max(0, int(4 * math.log2(self.WANTED / self._voice))))
            self._since += 1
            if wanted < self._step:
                self._step, self._since = wanted, 0
            elif wanted > self._step + 1 and self._since >= 10:
                self._step, self._since = self._step + 1, 0
            while self._step and now * 2 ** (self._step / 4) > self.MOST:  # somebody loud after somebody faint
                self._step -= 1
        return frame.translate(self.STEPS[self._step]) if self._step else frame


class SpeechDetector:
    """Tells a recording that speaks before the call is answered from the ringback tone.

    Ringback is one or two steady tones between 350 and 500 Hz (400 in Japan, 440 + 480 in the US)."""

    NEED, WINDOW = 15, 100  # 0.3 s of other sound within 2 s

    def __init__(self):
        self._recent = deque(maxlen=self.WINDOW)

    def heard(self, frame: bytes) -> bool:
        self._recent.append(level(frame) > 250 and self._tone_share(frame) < 0.6)
        return sum(self._recent) >= self.NEED

    @staticmethod
    def _tone_share(frame: bytes) -> float:
        x = [ULAW[b] for b in frame]
        tones = sum(sum(map(operator.mul, x, c)) ** 2 + sum(map(operator.mul, x, s)) ** 2 for c, s in _RINGBACK)
        return 2 * tones / (len(x) * sum(v * v for v in x) or 1)


class FrameQueue:
    """Bytes in, 20 ms frames out. `limit` drops the oldest audio to stay in real time."""

    def __init__(self, limit: int | None = None):
        self._buf = bytearray()
        self._limit = limit * FRAME if limit else None

    def put(self, data: bytes) -> None:
        self._buf += data
        if self._limit and len(self._buf) > self._limit:
            del self._buf[: len(self._buf) - self._limit]

    def get(self) -> bytes | None:
        if not self._buf:
            return None
        frame = bytes(self._buf[:FRAME])
        del self._buf[:FRAME]
        return frame.ljust(FRAME, b"\xff")

    def clear(self) -> None:
        self._buf.clear()

    def __len__(self) -> int:
        return (len(self._buf) + FRAME - 1) // FRAME


async def ticks():
    """Yield every 20 ms without drift. After a long stall, skip ahead instead of bursting."""
    due = time.monotonic()
    while True:
        yield
        due += FRAME_S
        delay = due - time.monotonic()
        if delay < -0.2:
            due = time.monotonic()
            delay = 0
        await asyncio.sleep(max(0.0, delay))


class Recorder:
    """Stereo mu-law WAV: the other party on the left, the assistant on the right."""

    def __init__(self, path: Path):
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        self._f = open(path, "wb")
        path.chmod(0o600)
        self._n = 0
        self._header()

    def _header(self) -> None:
        self._f.seek(0)
        self._f.write(
            b"RIFF" + struct.pack("<I", 50 + self._n) + b"WAVEfmt " + struct.pack("<IHHIIHHH", 18, 7, 2, 8000, 16000, 2, 8, 0)
            + b"fact" + struct.pack("<II", 4, self._n // 2) + b"data" + struct.pack("<I", self._n)
        )

    def write(self, left: bytes, right: bytes) -> None:
        out = bytearray(2 * len(left))
        out[0::2] = left
        out[1::2] = right
        self._f.write(out)
        self._n += len(out)

    def close(self) -> None:
        self._header()
        self._f.close()


class JitterBuffer:
    """RTP payloads reordered by sequence number, with a small fixed delay."""

    WINDOW = 200  # packets; a bigger jump either way means the sender restarted its numbering

    def __init__(self, delay: int = 3, limit: int = 15):
        self._delay, self._limit = delay, limit
        self.lost = 0
        self._deep = 0
        self.reset()

    def reset(self) -> None:
        self._frames: dict[int, bytes] = {}
        self._next: int | None = None
        self._filling, self._started = True, False

    def _ahead(self, seq: int) -> int:
        """Packets from the next one due: negative if its turn has passed."""
        return ((seq - self._next + 0x8000) & 0xFFFF) - 0x8000

    def put(self, seq: int, payload: bytes) -> None:
        if self._next is None:
            self._next = seq
        elif abs(self._ahead(seq)) > self.WINDOW:
            self.reset()
            self._next = seq
        elif self._ahead(seq) < 0:
            if not self._filling or self._started:
                return  # too late
            self._next = seq  # the very first packets arrived out of order
        self._frames[seq] = payload

    def get(self) -> bytes | None:
        if self._filling:
            if len(self._frames) < self._delay:
                return None
            self._filling, self._started = False, True
            self._next = min(self._frames, key=self._ahead)
        if not self._frames:
            self._filling = True  # ran dry: build up the delay again
            return None
        while len(self._frames) > self._limit:  # a burst: drop to stay in real time
            self._frames.pop(self._next, None)
            self._next = (self._next + 1) & 0xFFFF
        # A stall followed by a burst leaves a standing delay. Shed it a frame at a time, in a pause if one comes.
        self._deep = self._deep + 1 if len(self._frames) > self._delay + 2 else 0
        if self._deep > 50 and (self._deep > 150 or level(self._frames.get(self._next, SILENCE)) < 60):
            self._frames.pop(self._next, None)
            self._next = (self._next + 1) & 0xFFFF
            self._deep = 45
        frame = self._frames.pop(self._next, None)
        if frame is None:
            self.lost += 1
        self._next = (self._next + 1) & 0xFFFF
        return frame
