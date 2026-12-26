"""Sound as this program handles it, 20 ms at a time in 16-bit linear samples at 16 kHz, and the clock shared by every line.

That is what a wideband line and the model have. Where the other end knows only G.711 at 8 kHz, the sound is converted on the way in and out
(`Resampler`, `expand`, `compress`), so that nothing in between depends on the codec of a call."""

from __future__ import annotations

import asyncio
import bisect
import math
import operator
import struct
import time
from array import array
from collections import deque
from pathlib import Path

RATE = 16000
FRAME_S = 0.02
SAMPLES = 320  # in 20 ms
FRAME = 2 * SAMPLES  # bytes, little-endian
SILENCE = bytes(FRAME)


def _decode(b: int) -> int:
    b = ~b & 0xFF
    v = (((b & 0x0F) << 3) + 0x84) << ((b >> 4) & 7)
    return 0x84 - v if b & 0x80 else v - 0x84


ULAW = [_decode(b) for b in range(256)]
_RINGBACK = [tuple([f(2 * math.pi * hz * i / RATE) for i in range(SAMPLES)] for f in (math.cos, math.sin)) for hz in (350, 400, 450, 500)]


_CODES = sorted(range(256), key=lambda c: ULAW[c])
_STEPS = [(ULAW[a] + ULAW[b]) / 2 for a, b in zip(_CODES, _CODES[1:])]
_ENCODE = bytes(_CODES[bisect.bisect(_STEPS, v)] for v in range(-32768, 32768, 4))


def linear(samples) -> bytes:
    """Numbers as 16-bit samples, cut off where they do not fit."""
    return array("h", [-32768 if v < -32768 else 32767 if v > 32767 else v for v in samples]).tobytes()


def expand(data: bytes) -> bytes:
    """G.711 mu-law to linear samples, at the rate it has."""
    return array("h", map(ULAW.__getitem__, data)).tobytes()


def compress(frame: bytes) -> bytes:
    """Linear samples to G.711 mu-law, at the rate they have."""
    return bytes([_ENCODE[(v + 32768) >> 2] for v in memoryview(frame).cast("h")])


def swap(data: bytes) -> bytes:
    """Between the byte order of this program and that of RTP (L16)."""
    samples = array("h", data)
    samples.byteswap()
    return samples.tobytes()


class Resampler:
    """Another sample rate, `up`/`down` times the old one, for a stream that comes in pieces of any length: the joints are not heard and no
    sample is gained or lost. `cutoff` in Hz: what is above it is taken out, for at the lower rate it would come back as another tone."""

    ONE = 1 << 15

    def __init__(self, up: int, down: int, rate: int, cutoff: float, taps: int):
        """`rate`: of the input. `taps`: how many input samples make an output sample. The delay is half of them."""
        n, middle, beta = taps * up, (taps * up - 1) / 2, 5.65  # a Kaiser window, 60 dB
        def bessel(x: float) -> float:
            return sum(((x / 2) ** k / math.factorial(k)) ** 2 for k in range(25))
        def tap(i: int) -> float:
            x = 2 * math.pi * cutoff / (rate * up) * (i - middle)
            return (math.sin(x) / x if x else 1.0) * bessel(beta * math.sqrt(1 - ((i - middle) / (middle + 1)) ** 2))
        self._up, self._down, self._taps, self._bank = up, down, taps, []
        for phase in range(up):  # for each place that an output sample can have between two input samples
            part = [tap(i) for i in range(phase, n, up)][::-1]
            whole = [round(v / sum(part) * self.ONE) for v in part]
            whole[whole.index(max(whole))] += self.ONE - sum(whole)  # a constant stays exactly what it is
            self._bank.append(whole)
        self.reset()

    def reset(self) -> None:
        self._tail, self._at = array("h", bytes(2 * (self._taps - 1))), 0

    def __call__(self, data: bytes) -> bytes:
        x, up, down, taps, bank, half = self._tail + array("h", data), self._up, self._down, self._taps, self._bank, self.ONE >> 1
        end = (len(x) - taps + 1) * up
        steps = range(self._at, end, down)
        if any(x):
            out = linear([(math.sumprod(bank[p % up], x[p // up:p // up + taps]) + half) >> 15 for p in steps])
        else:
            out = bytes(2 * len(steps))  # a pause costs nothing
        self._at += len(steps) * down - end
        self._tail = x[len(x) - taps + 1:]
        return out


def from_narrow() -> Resampler:
    """8 kHz to ours, 2 ms later."""
    return Resampler(2, 1, RATE // 2, 4000, 32)


def to_narrow() -> Resampler:
    """Ours to 8 kHz, 2.5 ms later."""
    return Resampler(1, 2, RATE, 3700, 80)


def mix(a: bytes, b: bytes) -> bytes:
    """Two frames as one, for somebody who listens to both sides."""
    if a == SILENCE or b == SILENCE:
        return b if a == SILENCE else a
    return linear(map(operator.add, memoryview(a).cast("h"), memoryview(b).cast("h")))


def louder(data: bytes, gain: float) -> bytes:
    return linear([round(v * gain) for v in memoryview(data).cast("h")])


def level(frame: bytes) -> float:
    """Mean absolute amplitude; speech is in the hundreds or more, silence near 0. Each two neighbours count as one: that leaves out most of
    what only a wideband line carries, hiss above all, so the same sound has the same level with either codec."""
    x = memoryview(frame).cast("h").tolist()
    return sum(map(abs, map(operator.add, x[::2], x[1::2]))) / len(x) if x else 0.0


class Loudness:
    """Brings a faint voice up to where it is easy to follow, for a person who listens. Some extensions of an exchange arrive 20 dB below its menu."""

    WANTED, SOUND = 1500, 100  # mean amplitude of a voice; anything below is a pause
    OVER_NOISE = 6  # a voice is so much louder than the room behind it
    MOST = 8000  # beyond it the peaks are cut off
    STEPS = 8  # of 1.5 dB: up to 12 dB

    def __init__(self):
        self._voice, self._noise, self._step, self._since = 0.0, 0.0, 0, 0

    def __call__(self, frame: bytes) -> bytes:
        now = level(frame)
        self._noise = min(now, self._noise * 1.01 + 0.1)  # the quietest of the last seconds
        if now > max(self.SOUND, self.OVER_NOISE * self._noise):
            self._voice += (now - self._voice) * (0.02 if now > self._voice else 0.01) if self._voice else now
            wanted = min(self.STEPS, max(0, int(4 * math.log2(self.WANTED / self._voice))))
            self._since += 1
            if wanted < self._step:
                self._step, self._since = wanted, 0
            elif wanted > self._step + 1 and self._since >= 10:
                self._step, self._since = self._step + 1, 0
            while self._step and now * 2 ** (self._step / 4) > self.MOST:  # somebody loud after somebody faint
                self._step -= 1
        return louder(frame, 2 ** (self._step / 4)) if self._step else frame


class Handset:
    """Takes the boom out of the model's voice. Measured against people on the same line, it has some 8 dB too much below 300 Hz,
    as a voice does that never went through a telephone. The rest is raised a little, so that it stays as loud."""

    CORNER, CUT, RAISE = 300, -8.0, 2.0  # Hz, dB, dB

    def __init__(self):
        a, w = 10 ** (self.CUT / 40), 2 * math.pi * self.CORNER / RATE  # a low shelf, after the Audio EQ Cookbook
        c, k = math.cos(w), 2 * math.sqrt(a) * math.sin(w) / math.sqrt(2)
        a0 = (a + 1) + (a - 1) * c + k
        gain = 10 ** (self.RAISE / 20) / a0
        self._b = a * ((a + 1) - (a - 1) * c + k) * gain, 2 * a * ((a - 1) - (a + 1) * c) * gain, a * ((a + 1) - (a - 1) * c - k) * gain
        self._a = -2 * ((a - 1) + (a + 1) * c) / a0, ((a + 1) + (a - 1) * c - k) / a0
        self._z = 0.0, 0.0

    def __call__(self, frame: bytes) -> bytes:
        (z1, z2), (b0, b1, b2), (a1, a2) = self._z, self._b, self._a
        if frame == SILENCE and abs(z1) + abs(z2) < 8:
            self._z = 0.0, 0.0
            return frame
        out = []
        for x in memoryview(frame).cast("h"):
            y = b0 * x + z1
            z1, z2 = b1 * x - a1 * y + z2, b2 * x - a2 * y
            out.append(round(y))
        self._z = z1, z2
        return linear(out)


class SpeechDetector:
    """Tells a recording that speaks before the call is answered from the ringback tone.

    Ringback is one or two steady tones between 350 and 500 Hz (400 in Japan, 440 + 480 in the US)."""

    NEED, WINDOW = 15, 100  # 0.3 s of other sound within 2 s

    def __init__(self):
        self._recent = deque(maxlen=self.WINDOW)

    def heard(self, frame: bytes) -> bool:
        self._recent.append(level(frame) > 250 and not self.is_tone(frame))
        return sum(self._recent) >= self.NEED

    @classmethod
    def is_tone(cls, frame: bytes) -> bool:
        return cls._tone_share(frame) >= 0.6

    @staticmethod
    def _tone_share(frame: bytes) -> float:
        x = memoryview(frame).cast("h").tolist()
        tones = sum(math.sumprod(x, c) ** 2 + math.sumprod(x, s) ** 2 for c, s in _RINGBACK)
        return 2 * tones / (len(x) * math.sumprod(x, x) or 1)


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
        return frame.ljust(FRAME, b"\0")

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
    """Stereo mu-law WAV at 16 kHz: the other party on the left, the assistant on the right."""

    def __init__(self, path: Path):
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        self._f = open(path, "wb")
        path.chmod(0o600)
        self._n = 0
        self._header()

    def _header(self) -> None:
        self._f.seek(0)
        self._f.write(
            b"RIFF" + struct.pack("<I", 50 + self._n) + b"WAVEfmt " + struct.pack("<IHHIIHHH", 18, 7, 2, RATE, 2 * RATE, 2, 8, 0)
            + b"fact" + struct.pack("<II", 4, self._n // 2) + b"data" + struct.pack("<I", self._n)
        )

    def write(self, left: bytes, right: bytes) -> None:
        out = bytearray(len(left))
        out[0::2] = compress(left)
        out[1::2] = compress(right)
        self._f.write(out)
        self._n += len(out)

    def close(self) -> None:
        self._header()
        self._f.close()


class JitterBuffer:
    """Frames of linear samples reordered by the sequence number of their packets, with a small fixed delay."""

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
