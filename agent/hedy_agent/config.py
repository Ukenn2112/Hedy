"""Settings: ~/.config/hedy-agent/env (key=value, mode 0600), overridden by the environment."""

from __future__ import annotations

import os
import stat
import sys
from dataclasses import dataclass, field
from pathlib import Path

CONFIG = Path(os.environ.get("HEDY_AGENT_CONFIG", "~/.config/hedy-agent/env")).expanduser()
DATA = Path(os.environ.get("HEDY_AGENT_DATA", "~/.local/share/hedy-agent")).expanduser()


def private(path: Path, content: str | bytes) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    part = path.with_name(path.name + ".part")  # so that a crash cannot leave half a file
    part.touch(mode=0o600)
    part.write_bytes(content.encode() if isinstance(content, str) else content)
    return part.replace(path)


@dataclass
class Config:
    openai_api_key: str = field(default="", repr=False)
    sip_server: str = ""
    sip_user: str = ""
    sip_password: str = field(default="", repr=False)
    owner_phone: str = "hedy"  # the PBX extension that rings the owner's phone, to put them through
    speech_eagerness: str = "high"  # low, medium or high: how soon it speaks in a pause; `pace.py` sees to it that this is not too soon
    live_model: str = "gpt-live-1.2"
    backend_model: str = "gpt-6-luna"
    text_model: str = "gpt-6-luna"
    ears_model: str = "gpt-live-transcribe"  # writes down what the owner says on the line
    plan_model: str = "gpt-6.2-sol"
    max_minutes: float = 15.0
    hedy_pair: str = field(default="", repr=False)  # hedy://pair?… of this program on the gateway, for the app
    record: bool = False  # keep a recording of the calls placed from the app


def load() -> Config:
    values: dict[str, str] = {}
    if CONFIG.exists():
        if CONFIG.stat().st_mode & (stat.S_IRWXG | stat.S_IRWXO):
            print(f"warning: {CONFIG} is readable by others; run chmod 600", file=sys.stderr)
        for line in CONFIG.read_text().splitlines():
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, _, v = line.partition("=")
                values[k.strip().upper()] = v.strip().strip("'\"")
    cfg = Config()
    for name in cfg.__dataclass_fields__:
        v = os.environ.get(name.upper(), values.get(name.upper()))
        if v is not None:
            setattr(cfg, name, float(v) if name == "max_minutes" else v.lower() in ("1", "true", "yes") if name == "record" else v)
    return cfg
