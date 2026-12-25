"""The voices the owner can choose from, each with a recorded sample to listen to.

GPT-Live has two Japanese voices of its own. The others are made from a description. Such a voice
belongs to the OpenAI project that made it and never comes out the same twice, so every
installation makes its own once and keeps the ids and the samples next to its other data.
"""

from __future__ import annotations

import array
import asyncio
import base64
import io
import itertools
import json
import math
import shutil
import wave
from dataclasses import dataclass
from pathlib import Path

from openai import AsyncOpenAI

from .config import DATA, Config, private

RATE = 24000
STEP = RATE // 10 * 2  # bytes in 100 ms
LOUD = 300
SPEECH = 3500  # how loud GPT-Live's own voices speak (RMS)
LINE = ("もしもし、お忙しいところすみません。田中さんの代わりにお電話してます、AIアシスタントなんですけれども。"
        "あ、そうなんですね、ありがとうございます。それでは、12月26日の土曜日、夜の8時から4名で、お願いできますでしょうか。"
        "はい、よろしくお願いいたします。失礼いたします。")


@dataclass(frozen=True)
class Voice:
    key: str
    gender: str
    about: str
    prompt: str = ""  # empty: `key` is one of GPT-Live's own voices


_NATIVE = "A native speaker of standard Tokyo Japanese on an ordinary phone call. "
VOICES = [
    Voice("shida", "m", "man, GPT-Live's own"),
    Voice("harema", "f", "woman, GPT-Live's own"),
    Voice("misaki", "f", "woman in her 30s, calm and warm", _NATIVE + "A woman in her mid 30s. Warm, slightly low mid-range pitch, smooth and clear timbre, soft vocal effort. "
          "Calm and considerate, unhurried but not slow, natural conversational intonation, never like an announcer."),
    Voice("yui", "f", "woman in her 20s, bright and friendly", _NATIVE + "A woman in her mid 20s. Bright, slightly high pitch, clear and light timbre, a smile in the voice. "
          "Friendly and lively at an easy medium pace, natural conversational intonation, never shrill or cartoonish."),
    Voice("kenji", "m", "man in his 40s, low and composed", _NATIVE + "A man in his mid 40s. Low pitch, rich and smooth timbre with a little texture, moderate vocal effort. "
          "Composed, trustworthy and polite at a relaxed medium pace, natural conversational intonation, never like a narrator."),
    Voice("sota", "m", "man in his 20s, light and easygoing", _NATIVE + "A man in his late 20s. Mid-range pitch, clean and light timbre, relaxed vocal effort. "
          "Fresh, easygoing and polite at a medium pace, natural conversational intonation, never like a commercial."),
]
KEYS = {v.key: v for v in VOICES}


def _made() -> dict[str, dict]:
    path = DATA / "voices.json"
    return json.loads(path.read_text()) if path.exists() else {}


def sample_path(key: str) -> Path:
    return DATA / "voices" / f"{key}.wav"


def session(key: str) -> tuple[str | dict, str, float]:
    """The voice for a session, what its instructions must say about it, and how much to amplify it."""
    voice = KEYS.get(key)
    if voice is None or not voice.prompt:
        return key, "", 1.0  # any other GPT-Live voice may be named as well
    made = _made().get(key)
    if made is None:
        raise ValueError(f"the voice {key} has not been made yet; run `hedy-agent voices`")
    return {"id": made["id"]}, f"\n\nYour voice: {made['prompt']}", made.get("gain", 1.0)


def _note(key: str, **more) -> None:
    # No await between reading and writing: several voices are made at once.
    made = _made()
    private(DATA / "voices.json", json.dumps(made | {key: made.get(key, {}) | more}, ensure_ascii=False, indent=1))


async def make(client: AsyncOpenAI, voice: Voice) -> None:
    made = await client.audio.voices.create(type="prompt", name=f"hedy-{voice.key}", prompt=voice.prompt, script_hint=LINE, model="auto")
    _note(voice.key, id=made.id, prompt=voice.prompt)


async def record(cfg: Config, client: AsyncOpenAI, key: str) -> Path:
    """Have the voice say LINE and keep it. Takes as long as the speech does."""
    name, about, _ = session(key)
    audio, spoke, quiet = bytearray(), False, 0
    say = f"Say this now: {LINE}"
    async with asyncio.timeout(60), client.live.connect() as live:
        await live.send({"type": "session.start", "session": {
            "model": cfg.live_model, "store": False,
            "instructions": "You record a sample of your voice as the caller on a phone call. Say the given Japanese text once, word for word, the way "
                            "a warm, capable person says it on the phone. Say nothing before or after it. Never delegate." + about,
            "audio": {"format": {"type": "audio/pcm", "rate": RATE}, "output": {"voice": name}},
            "input": [{"type": "message", "role": "developer", "content": [{"type": "input_text", "text": say}]}]}})

        async def silence() -> None:  # the session's clock is the audio it is sent
            for n in itertools.count():
                if n == 40 and not spoke:  # now and then it does not start by itself
                    await live.send({"type": "session.instructions.append", "delegation_id": None, "content": say})
                await live.send({"type": "session.input_audio.append", "audio": base64.b64encode(bytes(STEP)).decode()})
                await asyncio.sleep(0.1)

        feed = None
        try:
            async for event in live:
                if event.type == "session.started":
                    feed = asyncio.create_task(silence())
                elif event.type == "error":
                    raise RuntimeError(f"recording {key}: {event.error.message}")
                elif event.type == "session.output_audio.delta":
                    piece = base64.b64decode(event.delta)
                    if max(map(abs, memoryview(piece).cast("h")), default=0) > LOUD:
                        spoke, quiet = True, 0
                    else:
                        quiet += len(piece)
                    if spoke:
                        audio += piece
                    if spoke and quiet > 2.5 * RATE * 2:
                        break
        finally:
            if feed:
                feed.cancel()
                await asyncio.gather(feed, return_exceptions=True)
    if quiet <= 2.5 * RATE * 2:
        raise RuntimeError(f"recording {key}: the session ended before the sample did")
    return keep(key, bytes(audio[:len(audio) - quiet + RATE // 2]))


def keep(key: str, pcm: bytes) -> Path:
    """Save the sample. Voices made from a description come out up to 11 dB quieter than GPT-Live's own: note what makes up for it."""
    samples = memoryview(pcm).cast("h")
    frames = [math.sqrt(sum(v * v for v in samples[i:i + 480]) / 480) for i in range(0, len(samples) - 480, 480)]
    speech = [f for f in frames if f > max(frames) / 20]
    gain = min(4.0, max(1.0, SPEECH / math.sqrt(sum(f * f for f in speech) / len(speech))))
    if KEYS[key].prompt:
        _note(key, gain=round(gain, 2))
        pcm = array.array("h", (max(-32768, min(32767, round(v * gain))) for v in samples)).tobytes()
    out = io.BytesIO()
    with wave.open(out, "wb") as w:
        w.setparams((1, 2, RATE, 0, "NONE", ""))
        w.writeframes(pcm)
    return private(sample_path(key), out.getvalue())


async def prepare(cfg: Config, client: AsyncOpenAI) -> dict[str, str]:
    """Make and record whatever is missing. Returns what went wrong, by voice."""
    async def one(voice: Voice) -> None:
        if voice.prompt and voice.key not in _made():
            await make(client, voice)
        if not sample_path(voice.key).exists():
            await record(cfg, client, voice.key)
    results = await asyncio.gather(*(one(v) for v in VOICES), return_exceptions=True)
    return {v.key: f"{type(r).__name__}: {r}" for v, r in zip(VOICES, results) if isinstance(r, Exception)}


_compacting = asyncio.Lock()


async def compact(key: str) -> bytes:
    """The sample as AAC, small enough to send to the app."""
    async with _compacting:
        return await _compact(key)


async def _compact(key: str) -> bytes:
    source = sample_path(key)
    small = source.with_suffix(".m4a")
    if not small.exists() or small.stat().st_mtime < source.stat().st_mtime:
        command = ["afconvert", "-f", "m4af", "-d", "aac", "-b", "48000"] if shutil.which("afconvert") else ["ffmpeg", "-v", "error", "-y", "-i"]
        part = small.with_name(f".{small.name}")
        arguments = [*command, str(source), str(part)] if command[0] == "afconvert" else [*command, str(source), "-b:a", "48k", "-f", "mp4", str(part)]
        process = await asyncio.create_subprocess_exec(*arguments, stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.PIPE)
        _, problem = await process.communicate()
        if process.returncode:
            raise RuntimeError(problem.decode(errors="replace")[-200:])
        part.replace(small)
    return small.read_bytes()


def b64(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()
