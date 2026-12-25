"""hedy-agent: plan a call, then place it (or rehearse it) while you follow along."""

from __future__ import annotations

import argparse
import asyncio
import json
import logging
import signal
import sys
import termios
import time
from datetime import datetime
from pathlib import Path

from openai import AsyncOpenAI, OpenAIError
from prompt_toolkit import PromptSession
from prompt_toolkit.formatted_text import FormattedText
from prompt_toolkit.patch_stdout import patch_stdout
from prompt_toolkit.shortcuts import print_formatted_text

from . import config, profile, text, voices
from .audio import Recorder
from .brief import Brief, check_number, in_turn, this_way
from .call import Call
from .config import DATA, Config, private
from .desk import Desk
from .gateway import Gateway, Pairing
from .live import model_host
from .profile import Changes, Profile, agrees
from .sim import SimLine
from .sip import SipError, SipPhone

HELP = """During the call, type and press Enter:
  text          answer the open question, or add something for the assistant to work in
  /1 /2 /3      answer it with the suggestion of that number
  /say text     have it said to the callee now
  /keys 12#     press keys
  /bye          say goodbye and end the call
  /hang         hang up at once"""
WHO = {"person": "person", "menu": "phone menu", "voicemail": "voicemail", "hold": "on hold", "announcement": "recording"}


def show(*parts: tuple[str, str]) -> None:
    print_formatted_text(FormattedText([*parts]))


def show_brief(b: Brief) -> None:
    show(("bold", f"\n{b.callee}"), ("", f"  {b.number or '(no number)'}  [{b.number_source or 'unknown source'}]  {b.language}"))
    show(("", b.objective))
    for title, items in (("How to get through", in_turn(b.ways)), ("To find out", b.ask), ("May tell them", b.facts), ("Needs your OK first", b.limits + b.needs_ok), ("Background", b.background)):
        if items:
            show(("ansicyan", f"{title}:"))
            for i in items:
                show(("", f"  · {i}"))
    if b.likely_questions:
        show(("ansicyan", "They may ask:"))
        for q in b.likely_questions:
            show(("", f"  · {q.question}  → "), ("" if q.answer else "ansiyellow", q.answer or "?"))
    show(("ansicyan", "Opening: "), ("", b.opening))


def show_profile(me: Profile) -> None:
    show(("ansicyan", "Name told to callees: "), ("", me.name or "?"), ("ansicyan", "   Callback: "), ("", me.callback or "?"))
    show(("ansicyan", "Voice: "), ("", me.voice), ("ansicyan", "   Your language: "), ("", me.language))
    for i in me.items:
        show(("", f"  · {i.label}: {i.value}"), ("ansiyellow", "  (asks you each time)" if i.ask_first else ""))


async def remember(cfg: Config, client: AsyncOpenAI, me: Profile, said: str, ui: PromptSession) -> Profile:
    """Work out what is worth keeping and keep it, if the owner agrees."""
    try:
        c: Changes = await text.learn(cfg, client, me, said)
    except (OpenAIError, RuntimeError, ValueError) as e:
        show(("ansired", f"Could not work out what to remember: {e}"))
        return me
    if c.refused:
        show(("ansiyellow", "Not stored, too sensitive: " + ", ".join(c.refused)))
    if not c:
        return me
    show(("bold", "\nRemember this for later calls?"))
    old = {i.label: i.value for i in me.items} | {"Name": me.name, "Callback number": me.callback}
    new = [("Name", c.name, False), ("Callback number", c.callback, False)] + [(i.label, i.value, i.ask_first) for i in c.items]
    for label, value, ask_first in new:
        if value:
            show(("", f"  · {label}: " + (f"{old[label]} → " if old.get(label) else "") + value), ("ansiyellow", "  (asks you each time)" if ask_first else ""))
    for label in c.forget:
        show(("", f"  · forget {label}"))
    if not await agreed(ui, "y to keep it > "):
        return me
    me = profile.load().updated(c)  # another terminal may have changed it meanwhile
    profile.save(me)
    return me


async def agreed(ui: PromptSession, question: str) -> bool:
    if sys.stdin.isatty():
        termios.tcflush(sys.stdin, termios.TCIFLUSH)  # what was typed before the question is not the answer to it
    return agrees(await ui.prompt_async(question))


async def prepare(cfg: Config, client: AsyncOpenAI, me: Profile, request: str, ui: PromptSession) -> tuple[Brief, list[str]]:
    """The finished brief, and those of the owner's answers that are worth remembering."""
    show(("ansibrightblack", "Thinking and looking things up…"))
    planner, lasting = text.Planner(cfg, client, me, request, profile.earlier_calls(me)), []
    b = await planner.start()
    while True:
        show_brief(b)
        answers = []
        if b.owner_questions:
            show(("bold", "\nQuestions for you"), ("ansibrightblack", "  (Enter to skip)"))
        for i, q in enumerate(b.owner_questions, 1):
            hint = f"  [{' / '.join(q.suggestions)}]" if q.suggestions else ""
            show(("ansiyellow", f"{i}. {q.question}{' *' if q.required else ''}"), ("ansibrightblack", f"  {q.why}{hint}"))
            if a := (await ui.prompt_async("   > ")).strip():
                answers.append(f"{q.question}: {a}")
                if q.lasting:
                    lasting.append(answers[-1])
        more = (await ui.prompt_async("\nAnything to change or add? (Enter if it is fine) > ")).strip()
        if more:
            answers.append(more)
        if not answers:
            return b, lasting
        show(("ansibrightblack", "Updating…"))
        b = await planner.answer("\n".join(answers))


async def consent(me: Profile, b: Brief, ui: PromptSession) -> tuple[Brief, list[str]]:
    """Ask for the locked items this call needs. The result is for one call and is not saved for another."""
    locked = me.locked()
    return profile.allow(me, b, [label for label in profile.needs(me, b)
                                 if await agreed(ui, f"May they be told your {label} on this call ({locked[label]})? y/N > ")])


class Screen:
    """Prints finished lines; what is being said right now is in the bottom bar."""

    def __init__(self) -> None:
        self.partial: dict[str, str] = {}
        self.state, self.who, self.since = "starting", "", None
        self.question: dict | None = None
        self.log: list[dict] = []
        self._sides: dict[int, str] = {}

    def __call__(self, e: dict) -> None:
        kind = e["type"]
        if kind != "partial":
            self.log.append({"at": round(time.time(), 2)} | e)
        match kind:
            case "partial":
                self.partial[e["side"]] = e["text"]
            case "text":
                self.partial.pop(e["side"], None)
                self._sides[e["id"]] = e["side"]
                callee = e["side"] == "callee"
                show(("ansigreen" if callee else "ansiblue", f"{'◀' if callee else '▶'} {e['text']}"))
            case "translation":
                mark = "◀" if self._sides.get(e["id"]) == "callee" else "▶"
                show(("ansibrightblack", f"  {mark} {e['text'] or '(translation failed)'}"))
            case "question":
                self.question = e
                hint = "".join(f"\n    /{n} {s}" for n, s in enumerate(e["suggestions"], 1))
                show(("bold ansiyellow", f"\a? {e['question']}{hint}"))
            case "question-timeout":
                self.question = None
                show(("ansiyellow", "  No answer in time; they are told you will call back."))
            case "owner":
                if e["kind"] == "answer" and self.question and e.get("question") == self.question["id"]:
                    self.question = None
            case "status":
                self.state = e["status"]
                if e["status"] == "connected" and self.since is None:
                    self.since = time.monotonic()
                show(("ansibrightblack", f"— {e['status']}" + (f": {e['reason']}, {e['seconds']:.0f} s" if "reason" in e else "")))
            case "who":
                self.who = e["who"]
                if e["who"] != "person":
                    show(("ansibrightblack", f"— {WHO.get(e['who'], e['who'])}"))
            case "keys":
                show(("ansibrightblack", f"— keys {e['digits']}" + ("" if e["ok"] else " could not be sent")))
            case "error":
                show(("ansired", f"— {e['message']}"))

    def bar(self) -> FormattedText:
        t = int(time.monotonic() - self.since) if self.since else 0
        parts = [("", f" {self.state} {t // 60}:{t % 60:02d}  {WHO.get(self.who, '')}  ")]
        for side, mark in (("callee", "◀"), ("assistant", "▶")):
            if self.partial.get(side):
                parts.append(("", f" {mark} {self.partial[side][-60:]}"))
        if self.question:
            parts.append(("bold", f"\n ? {self.question['question']}"))
        return FormattedText(parts)


async def owner_input(call: Call, ui: PromptSession, screen: Screen) -> None:
    # What is typed belongs to the question that was open when the typing began: a question that
    # comes up in the middle of a remark must not take the remark for its answer.
    about: int | None = None

    def typing(buffer) -> None:
        nonlocal about, empty
        if empty and buffer.text:
            about = screen.question["id"] if screen.question else None
        empty = not buffer.text

    empty = True
    ui.default_buffer.on_text_changed += typing
    while True:
        try:
            line = (await ui.prompt_async("> ", bottom_toolbar=screen.bar, refresh_interval=0.25)).strip()
        except (EOFError, KeyboardInterrupt):
            return call.hangup()
        command, _, rest = line.partition(" ")
        match command:
            case "":
                pass
            case "/hang":
                call.hangup()
            case "/bye":
                call.bye()
            case "/keys":
                call.keys(rest.strip())
            case "/1" | "/2" | "/3" if screen.question and int(command[1]) <= len(screen.question["suggestions"]):
                call.answer(screen.question["suggestions"][int(command[1]) - 1], screen.question["id"])
            case "/say" if rest.strip():
                call.say(rest.strip())
            case c if c.startswith("/"):
                show(("ansibrightblack", HELP))
            case _ if about is not None:
                call.answer(line, about)
            case _:
                call.steer(line)
                if screen.question:
                    show(("ansiyellow", "  Sent as a remark. Still waiting for your answer: " + screen.question["question"]))


async def place(cfg: Config, client: AsyncOpenAI, me: Profile, b: Brief, dial, ui: PromptSession, record: bool, number: str = "") -> None:
    """`number` is empty for a rehearsal."""
    b, released = await consent(me, b, ui)
    b = b.model_copy(update={"ways": this_way(b.ways, 1)})
    stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
    screen = Screen()
    call = Call(cfg, client, me, b, dial, screen, text.translator(cfg, client, me, b),
                Recorder(DATA / "calls" / f"{stamp}.wav") if record else None)
    show(("ansibrightblack", HELP))
    path, result = DATA / "calls" / f"{stamp}.json", {"reason": "interrupted", "live_seconds": 0}
    # Closing the terminal or stopping the program must end the call, not leave it up.
    loop, signals = asyncio.get_running_loop(), (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
    for s in signals:
        loop.add_signal_handler(s, call.hangup)
    with patch_stdout(raw=True):
        typing = asyncio.create_task(owner_input(call, ui, screen))
        try:
            result = await call.run()
        finally:
            saved = {"rehearsal": not number, "number": number, "released": released + call.released, "brief": b.model_dump(), "result": result, "events": screen.log}
            private(path, json.dumps(saved, ensure_ascii=False, indent=1))
            typing.cancel()
            await asyncio.gather(typing, return_exceptions=True)
            for s in signals:
                loop.remove_signal_handler(s)
    if call.transcript.segments:
        owner = [e for e in screen.log if e["type"] == "owner"]
        try:
            o = await text.summarize(cfg, client, me, b, call.transcript.segments, result, owner)
        except (OpenAIError, RuntimeError, ValueError) as e:
            show(("ansired", f"No summary ({e}). The transcript is saved: {path}"))
            return
        private(path, json.dumps(saved | {"outcome": o.model_dump()}, ensure_ascii=False, indent=1))
        show(("bold", f"\n[{o.status}] {o.summary}"))
        for title, items in (("Answers", o.answers), ("Agreed", o.agreed), ("For you to do", o.follow_ups)):
            if items:
                show(("ansicyan", f"{title}:"))
                for i in items:
                    show(("", f"  · {i}"))
        if o.about_owner and number:
            await remember(cfg, client, me, "\n".join(o.about_owner), ui)
    show(("ansibrightblack", f"\n{path}  (voice model: {result['live_seconds'] / 60:.1f} min)"))


async def main_async(args: argparse.Namespace) -> None:
    cfg = config.load()
    if args.command == "check":
        phone = await sip_phone(cfg)
        await phone.stop()
        print(f"registered as {cfg.sip_user} at {cfg.sip_server}")
        return
    if not cfg.openai_api_key:
        sys.exit(f"OPENAI_API_KEY is not set; put it in {config.CONFIG}")
    client = AsyncOpenAI(api_key=cfg.openai_api_key)
    if args.command == "serve":
        return await serve(cfg, client)
    ui, me = PromptSession(), profile.load()
    if args.command == "me":
        if args.said:
            me = await remember(cfg, client, me, " ".join(args.said), ui)
        return show_profile(me)
    if args.command == "voices":
        return await choose_voice(cfg, client, me, args.choice)
    if args.brief:
        b = Brief.model_validate_json(args.brief.read_text())
        show_brief(b)
    else:
        request = " ".join(args.request) or (await ui.prompt_async("What is the call about? > ")).strip()
        if not request:
            return
        if not me.name:
            show(("bold", "First, tell the assistant about yourself."), ("", " How should it name you to the people it calls? A number they may call back? "
                  "Anything shops tend to ask: allergies, preferences, how many you usually are."))
            if said := (await ui.prompt_async("(Enter to skip) > ")).strip():
                me = await remember(cfg, client, me, said, ui)
        b, lasting = await prepare(cfg, client, me, request, ui)
        path = private(DATA / "briefs" / f"{datetime.now():%Y%m%d-%H%M%S}.json", b.model_dump_json(indent=1))
        show(("ansibrightblack", f"Saved: {path}"))
        if lasting:
            me = await remember(cfg, client, me, "\n".join(lasting), ui)
    if args.command == "plan":
        return
    if args.command == "rehearse":
        other = "shida" if me.voice == "harema" else "harema"  # two different voices, to tell them apart
        return await place(cfg, client, me, b, SimLine(cfg, client, b, args.callee, other).dial, ui, args.record)

    number, warning = check_number(args.number or b.number or await ui.prompt_async("Number to call > "))
    phone = await sip_phone(cfg)
    try:
        if warning:
            show(("ansiyellow", warning))
        show(("bold", f"\nCall {b.callee} at {number}? "), ("ansibrightblack", f"(number from: {'you' if args.number or not b.number else b.number_source or 'unknown source'})"))
        if (await ui.prompt_async("Type yes to call > ")).strip().lower() not in ("yes", "y", "是", "はい"):
            return
        await place(cfg, client, me, b, lambda: phone.dial(number), ui, args.record, number)
    finally:
        await phone.stop()


async def serve(cfg: Config, client: AsyncOpenAI) -> None:
    """Work for the Hedy app until stopped."""
    if not cfg.hedy_pair:
        sys.exit(f"HEDY_PAIR is not set; make a pairing on the gateway (`hedy-gateway pair --name Assistant`) and put it in {config.CONFIG}")
    desk = Desk(cfg, client, lambda m: gateway.send(m))
    gateway = Gateway(Pairing(cfg.hedy_pair), desk.on_message, model_host(client))
    desk.detour = lambda: gateway.detour
    stop, loop = asyncio.Event(), asyncio.get_running_loop()
    for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        loop.add_signal_handler(s, stop.set)
    desk.resume()
    work = [asyncio.create_task(w) for w in (gateway.run(), desk.watch_phone(), desk.make_voices())]
    await stop.wait()
    await desk.close()
    for w in work:
        w.cancel()
    await asyncio.gather(*work, return_exceptions=True)


async def choose_voice(cfg: Config, client: AsyncOpenAI, me: Profile, choice: str) -> None:
    if choice and choice not in voices.KEYS:
        raise ValueError(f"no voice {choice}; there are {', '.join(voices.KEYS)}")
    show(("ansibrightblack", "Recording the samples that are missing…"))
    failed = await voices.prepare(cfg, client)
    if choice and choice not in failed:
        me = profile.load().model_copy(update={"voice": choice})
        profile.save(me)
    for v in voices.VOICES:
        show(("bold" if v.key == me.voice else "", f"{'*' if v.key == me.voice else ' '} {v.key:8}{v.about:40}"),
             ("ansired", failed[v.key]) if v.key in failed else ("ansibrightblack", str(voices.sample_path(v.key))))


async def sip_phone(cfg: Config) -> SipPhone:
    if not (cfg.sip_server and cfg.sip_user and cfg.sip_password):
        sys.exit(f"SIP_SERVER, SIP_USER and SIP_PASSWORD are not set; put them in {config.CONFIG}")
    phone = SipPhone(cfg.sip_server, cfg.sip_user, cfg.sip_password)
    await phone.start()
    return phone


def main() -> None:
    p = argparse.ArgumentParser(prog="hedy-agent", description=__doc__)
    p.add_argument("-v", "--verbose", action="store_true")
    sub = p.add_subparsers(dest="command", required=True)
    for name, about in (("call", "plan and place a call"), ("rehearse", "the same against a simulated callee; no phone involved"), ("plan", "only write the brief")):
        c = sub.add_parser(name, help=about)
        c.add_argument("request", nargs="*", help="what the call is for, in your own words")
        c.add_argument("--brief", type=Path, help="use a saved brief instead of planning")
        c.add_argument("--record", action="store_true", help="keep a stereo recording")
        if name == "call":
            c.add_argument("--number", help="dial this number instead of the one in the brief")
        if name == "rehearse":
            c.add_argument("--callee", default="", help="how the simulated callee should behave")
    m = sub.add_parser("me", help="what the assistant knows about you; add to it or correct it in your own words")
    m.add_argument("said", nargs="*")
    v = sub.add_parser("voices", help="list the voices with a sample of each, or choose one")
    v.add_argument("choice", nargs="?", default="")
    sub.add_parser("check", help="test the SIP account")
    sub.add_parser("serve", help="work for the Hedy app until stopped")
    args = p.parse_args()
    # Only our own logs: at debug level the libraries print the API key.
    logging.basicConfig(level=logging.ERROR, format="%(asctime)s %(name)s: %(message)s" if args.command == "serve" else "%(name)s: %(message)s")
    logging.getLogger("hedy").setLevel(logging.DEBUG if args.verbose else logging.WARNING if args.command == "serve" else logging.ERROR)
    try:
        asyncio.run(main_async(args))
    except (KeyboardInterrupt, EOFError):
        sys.exit(130)
    except (SipError, OpenAIError, RuntimeError, ValueError) as e:
        sys.exit(f"hedy-agent: {e}")
