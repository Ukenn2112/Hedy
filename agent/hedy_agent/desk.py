"""The assistant behind the app: keeps every call, from the first request to the summary, and the owner's profile.

The app only shows what is here and sends what the owner wants (docs/protocol.md §9). One file per call in
DATA/calls holds all of it, so that a restart loses nothing but a call in progress.
"""

from __future__ import annotations

import asyncio
import hashlib
import itertools
import json
import logging
import re
import time
import uuid
from collections.abc import Callable, Iterable
from datetime import datetime
from pathlib import Path

from openai import AsyncOpenAI

from . import lessons, profile, prompts, text, voices
from .audio import SILENCE, Recorder, ticks
from .brief import Brief, Way, check_number, in_turn, this_way
from .call import ANSWER_TIMEOUT, Call
from .config import DATA, Config, private
from .profile import Changes, Item, Profile
from .rules import PERSON_SURE
from .sim import SimLine
from .sip import SipError, SipPhone
from .transcript import Segment

log = logging.getLogger("hedy.desk")
MAX_TEXT = 4000
SHOWN = 50  # calls in the list
PHONE_CHECK = 300.0
BUSY = ("planning", "calling", "summing")
# Calling again by itself. Japanese rules for terminals (端末設備等規則 §32-11, automatic redialing over VoLTE): at
# most three more calls within three minutes of the first; after three minutes the next counts as a new first call.
WINDOW, WINDOW_CALLS = 180, 4
REST, REST_FAILED, REST_MAX = 2, 10, 3600  # a busy line is called again at once: whoever waits is overtaken
MAX_SERIES = 10 * 3600
MAX_LIVE = 2 * 3600  # seconds of the voice model, which is what costs money, before the owner is asked again
DECIDE, CHECK_EVERY = 60, 10  # after so many busy calls in a row, think again whether it still makes sense
MENU_RUNS = 4
CHOOSE = 600  # for the owner to say whether to go on
CHOICE = {"chinese": ("要一直重拨，直到打通吗？", "一直打，直到打通", "不打了"),
          "japanese": ("つながるまで、かけ直し続けますか？", "つながるまでかける", "もうかけない"),
          "": ("Keep calling until it gets through?", "Keep calling until it gets through", "Stop calling")}
FINAL = ("owner", "interrupted", "cancelled", "finished", "voicemail", "failed: internal error")
KEPT = 5  # earlier calls of a job that are kept in full


LONG_NUMBER = re.compile(r"\d(?:[\s、,，.\-－–]*\d){4,}")
TYPING = {"owner": 15.0, "assistant": 6.0}  # between two keys of one number; a person looks it up
HELD_SURE = 2.0  # “please hold, I will put you through” is short, but a recording is taken for a person for less than that
READ_BACK = re.compile(r"\d+月\d+日|\d(?:[\s、,・.-]*\d){2,}")  # not the 1 of “press 1”


def earliest(starts: list[float]) -> float:
    """When the next call may be placed after calls at these times."""
    window: list[float] = []
    for t in starts:
        window = [*window, t] if window and t - window[0] <= WINDOW else [t]
    return window[0] + WINDOW + 10 if len(window) >= WINDOW_CALLS else 0.0


def spells(events: list[dict]) -> list[tuple[float, float, str]]:
    """Who was on the line from when to when."""
    changes = [(e["at"], e["who"]) for e in events if e["type"] == "who"]
    last = max((e["at"] for e in events), default=0.0)
    return [(at, changes[n + 1][0] if n + 1 < len(changes) else last, who) for n, (at, who) in enumerate(changes)]


def with_people(events: list[dict]) -> list[tuple[float, float]]:
    """When what was heard may have been said by a person: also while they have the caller wait, up to the next recording
    for certain. A recording that is taken for a person for a moment does not count."""
    found: list[list] = []
    for at, until, who in spells(events):
        spoken = who == "hold" and found and any(e["type"] == "text" and e["side"] == "assistant" and found[-1][0] <= e["at"] <= at for e in events)
        if who == "person" or who == "hold" and found and found[-1][1] == at and (at - found[-1][0] >= HELD_SURE or spoken):
            if found and found[-1][1] == at:
                found[-1][1] = until
            else:
                found.append([at, until])
    end = max((e["at"] for e in events), default=0.0)
    return [(a, z) for a, z in found if z - a >= PERSON_SURE or z == end]


def way(events: list[dict], own: Iterable[str] = ()) -> str:
    """How a call got through the menu: up to the last key and what came right after it, or its first minute if none
    was pressed, and how it went on. Nothing that a person said, and nothing of the owner's (`own`: names, and any text
    with their numbers)."""
    own = [o for o in own if o] + [e["text"] for e in events if e["type"] == "owner" and re.search(r"\d", e.get("text", ""))]
    names = [o for o in own if len(o) > 1 and not re.search(r"\d", o)]
    # A birthday on file as 4月12日 is typed as 0412.
    numbers = [n for o in own for n in ("".join(re.findall(r"\d+", o)), "".join(d.zfill(2) for d in re.findall(r"\d+", o))) if len(n) > 3]
    taken = next((n for n, e in enumerate(events) if e["type"] == "handover" and e["state"] == "talking"), None)
    end = [e for e in events if e["type"] == "status" and e["status"] == "ended"][-1:]
    events = events[:taken]  # what the owner says and types in person is not about the menu
    start = next((e["at"] for e in events if e["type"] == "status" and e["status"] == "connected"), None)
    if start is None:
        return ""
    keys = [n for n, e in enumerate(events) if e["type"] == "keys" and e["ok"]]
    people, runs = with_people(events), _typed_runs(events)
    out, secret = [], False
    for n, e in enumerate(events):
        if e["type"] == "who":
            continue
        if keys and n > keys[-1] and (e["at"] - events[keys[-1]]["at"] > 20 or e.get("side") in ("assistant", "owner")) or not keys and e["at"] - start > 60:
            break
        if e["type"] == "keys":
            typed = runs.get(n, "")
            secret = len(typed) > 4 or len(typed) == 4 and (e.get("by") == "owner" or any(typed in n for n in numbers))
            if secret:
                e = e | {"digits": "(a number of the owner)"}
        if e["type"] == "text":
            # The first words of a person come before it is known that this is one.
            if e["side"] in ("assistant", "owner") or any(a - 4 < e["at"] <= z for a, z in people) or any(name in e["text"] for name in names):
                continue
            e = e | {"text": (READ_BACK if secret else LONG_NUMBER).sub("(a number)", e["text"])}  # it reads back what was typed
        if e not in end and not (e["type"] == "keys" and secret and out and out[-1]["type"] == "keys" and out[-1]["digits"] == e["digits"]):
            out.append(e)
    since = events[keys[-1]]["at"] if keys else start
    person = any(who == "person" and until - max(at, since) >= PERSON_SURE for at, until, who in spells(events))
    if not person and not any(e["type"] in ("text", "keys") for e in out):
        return ""  # nothing to learn from
    told = story(out)
    if len(told) > 2500:
        told = told[:900] + "\n…\n" + told[-1500:]
    return told + ("\nthen a person was on the line" if person else "") + "".join(f"\nthe call ended: {e['reason']}" for e in end)


def _typed_runs(events: list[dict]) -> dict[int, str]:
    """For each key press the digits of the whole run it belongs to, with nothing heard in between: only so a number that
    is typed key by key shows as one."""
    runs: list[list[int]] = []
    fresh = True
    for n, e in enumerate(events):
        if e["type"] == "text":
            fresh = True
        elif e["type"] == "keys" and e["ok"]:
            if fresh or events[runs[-1][-1]].get("by") != e.get("by") or e["at"] - events[runs[-1][-1]]["at"] > TYPING.get(e.get("by"), 6.0):
                runs.append([])
            runs[-1].append(n)
            fresh = False
    return {n: re.sub(r"\D", "", "".join(events[k]["digits"] for k in run)) for run in runs for n in run}


def story(events: list[dict]) -> str:
    """What was heard and pressed in a call, with the seconds."""
    start = next((e["at"] for e in events if e["type"] == "status" and e["status"] == "connected"), None)
    if start is None:
        return ""
    out = []
    for e in events:
        what = (({"callee": "heard: ", "owner": "the owner took the line and said: "}.get(e["side"], "the assistant said: ")) + e["text"] if e["type"] == "text"
                else f"pressed {e['digits']}" if e["type"] == "keys" and e["ok"] else f"the call ended: {e['reason']}" if e["type"] == "status" and e["status"] == "ended" else "")
        if what:
            out.append(f"{e['at'] - start:.0f} s {what}")
    return "\n".join(out)


class Refused(Exception):
    """The owner asked for something that cannot be done; the message is for them."""


class Job:
    def __init__(self, job: str, request: str):
        self.id, self.at, self.request = job, time.time(), request
        self.phase, self.error, self.rehearsal = "planning", "", False
        self.brief: Brief | None = None
        self.planner: text.Planner | None = None
        self.plan_state: dict = {}
        self.dialed, self.released = "", []
        self.phone: SipPhone | None = None  # for all calls of a series
        self.listener = None  # the owner's line, if they are listening
        self.listen = ""  # what the app has to call for that
        self.line, self.who, self.since = "", "", None
        self.question: dict | None = None
        self.handover: dict | None = None  # the owner is being put through, or is on the line
        self.notes: list[dict] = []
        self.lines: dict[int, dict] = {}
        self.result: dict | None = None
        self.outcome: dict | None = None
        self.log: list[dict] = []  # everything that happened in the call, for finding out what went wrong
        self.call: Call | None = None
        self.tries: list[dict] = []  # the calls before the present one: at, reason, why, events
        self.starts: list[float] = []  # when this series of calls was placed
        self.next: float | None = None  # when it will be tried again
        self.why = ""  # what stood in the way last time
        self.reached: bool | None = None  # was anybody talked to? None: not known
        self.added: list[str] = []  # what the owner added in this series
        self.halt = asyncio.Event()
        self.goes_on, self.terms, self.live = False, [], 0.0  # did the owner say to go on, on what terms, and the model's seconds since
        self.chosen: set[int] = set()  # the questions about it that are settled
        self.closed = False  # the owner has said that nothing is left to call about
        self.sound = ""  # the name of the file with the recording
        self.taught: list[str] = []  # the ids of the lessons that the assistant had in this call
        self.review: dict | None = None  # how it did
        self.remark: dict | None = None  # what the owner has said about a call, until it is learned: at, text, rehearsal
        self.broken_off = False  # by a stop of this program
        self.choice: asyncio.Future | None = None  # the owner's answer to that
        self.task: asyncio.Task | None = None
        self.path = DATA / "calls" / f"{datetime.now():%Y%m%d-%H%M%S}-{job[:8]}.json"

    # `rehearsal`, `number`, `released`, `brief` and `outcome` are what profile.earlier_calls() reads.
    def save(self) -> None:
        private(self.path, json.dumps({
            "job": self.id, "at": self.at, "request": self.request, "phase": self.phase, "error": self.error, "rehearsal": self.rehearsal or not self.dialed,
            "number": self.dialed, "released": self.released, "brief": self.brief and self.brief.model_dump(),
            "plan": self.planner.state() if self.planner else self.plan_state, "since": self.since, "notes": self.notes,
            "lines": list(self.lines.values()), "result": self.result, "events": self.log,
            "tries": self.tries, "starts": self.starts, "reached": self.reached, "closed": self.closed,
            "sound": self.sound, "taught": self.taught, "review": self.review, "remark": self.remark,
        } | ({"outcome": self.outcome} if self.outcome else {}), ensure_ascii=False, indent=1))

    @classmethod
    def load(cls, path: Path) -> Job | None:
        d = json.loads(path.read_text())
        if "job" not in d:
            return None  # from the terminal program
        self = cls(d["job"], d["request"])
        self.path, self.at, self.phase, self.error, self.dialed = path, d["at"], d["phase"], d["error"], d["number"]
        self.rehearsal = d["rehearsal"] and d["phase"] in ("calling", "summing", "done")
        self.released, self.notes, self.result, self.outcome = d["released"], d["notes"], d["result"], d.get("outcome")
        self.brief = Brief.model_validate(d["brief"]) if d["brief"] else None
        self.plan_state, self.since, self.log = d["plan"], d["since"], d["events"]
        self.lines = {line["id"]: line for line in d["lines"]}
        self.tries, self.starts, self.reached = d.get("tries", []), d.get("starts", []), d.get("reached")
        self.closed = d.get("closed", False)
        self.sound, self.taught, self.review = d.get("sound", ""), d.get("taught", []), d.get("review")
        self.remark = d.get("remark")
        if self.phase == "calling":
            self.phase, self.result, self.broken_off = "summing", {"reason": "interrupted", "seconds": 0}, True
        if self.phase == "summing" and not self.lines:
            self.phase = "done"
        elif self.phase == "done" and self.lines and not self.outcome and time.time() - self.at < 86400:
            self.phase, self.error = "summing", ""  # it failed; try again
        elif self.phase == "planning":
            self.phase, self.error = "failed", "interrupted"
        return self

    @property
    def repeatable(self) -> bool:
        """Over, but nobody was talked to, or not everything is settled: the owner can change the plan and call again."""
        return self.phase == "done" and self.brief is not None and not self.closed and (
            self.rehearsal or not self.lines or self.reached is False or bool(self.outcome) and self.outcome["status"] != "done")

    def set_aside(self) -> None:
        """Make room for the next call, but keep what this one was like."""
        if self.starts and not self.rehearsal:
            self.tries.append(self.record())
            for old in self.tries[:-KEPT]:
                old["events"] = []
        self.since, self.who, self.question, self.lines, self.log, self.notes = None, "", None, {}, [], []
        self.sound, self.taught, self.review = "", [], None
        self.reached = self.handover = None

    def record(self) -> dict:
        """All that is to be kept of the present call."""
        return {"at": self.starts[-1], "reason": self.result["reason"] if self.result else "", "why": self.why, "events": self.log, "since": self.since,
                "result": self.result, "reached": self.reached, "number": self.dialed, "notes": self.notes, "brief": self.brief and self.brief.model_dump(),
                "sound": self.sound, "taught": self.taught, "review": self.review, "rehearsal": self.rehearsal} \
            | ({"outcome": self.outcome} if self.outcome else {}) | ({"released": list(self.released)} if self.released else {})

    def spoken(self) -> dict | None:
        """The latest real call in which the assistant and somebody else talked."""
        calls = [self.record()] if self.phase == "done" and self.starts and not self.rehearsal else []
        return next((t for t in calls + self.tries[::-1] if t.get("reached") is not False and {"callee", "assistant"} <= {e.get("side") for e in t["events"] if e["type"] == "text"}), None)

    def judge(self, at: float, review: dict, anew: bool) -> bool:
        """Put the review where the call is by now. `anew`: also in place of another one."""
        if self.starts and self.starts[-1] == at and not self.rehearsal and (anew or not self.review):
            self.review = review
            return True
        for t in self.tries:
            if t["at"] == at and (anew or not t.get("review")):
                t["review"] = review
                return True
        return False

    def heard_by(self, line) -> None:
        """The owner listens on this line, through all calls of the series."""
        self.listener, old = line, self.listener
        if self.call:
            self.call.listen(line)
        if old is not None and not old.ended.done():
            asyncio.get_running_loop().create_task(old.hangup())

    @property
    def listening(self) -> bool:
        return self.listener is not None and not self.listener.ended.done()

    def past(self) -> list[str]:
        """What earlier calls for this request have settled and left open."""
        calls = [t for t in self.tries if t.get("outcome")]
        if self.outcome and self.starts and not self.rehearsal:
            calls.append({"at": self.starts[-1], "outcome": self.outcome, "released": self.released})
        return [f"An earlier call about this, {time.strftime('%Y-%m-%d %H:%M', time.localtime(t['at']))}: " +
                (f"it ended “{t['outcome']['status']}”. The details are not shown: they contain something the owner allowed for that call only." if t.get("released") else t["outcome"]["summary"]
                + "".join(f" Already agreed, do not ask for it again: {a}" for a in t["outcome"]["agreed"])
                + "".join(f" Still open: {a}" for a in t["outcome"]["follow_ups"])) for t in calls[-3:]]

    def stop(self) -> None:
        """The owner does not want it tried again."""
        self.halt.set()

    def recording(self) -> Path:
        """A new file: the job may have been called before, also in an earlier series."""
        return next(p for n in itertools.count(1) if not (p := self.path.with_suffix(f".{n}.wav")).exists())

    def reopen(self) -> None:
        self.set_aside()
        self.starts, self.next, self.why, self.reached, self.added = [], None, "", None, []
        self.goes_on, self.terms, self.live = False, [], 0.0
        self.phase, self.error, self.rehearsal, self.dialed, self.released = "ready", "", False, "", []
        self.line, self.result, self.outcome = "", None, None

    def settle(self) -> None:
        """The owner says that nothing is left to call about: back to how the last real call left it, for good."""
        t = self.tries.pop()
        self.phase, self.error, self.rehearsal, self.closed = "done", "", False, True
        self.starts, self.since, self.why, self.log = [t["at"]], t.get("since"), t["why"], t["events"]
        self.brief = Brief.model_validate(t["brief"]) if t.get("brief") else self.brief
        self.dialed, self.released, self.notes = t.get("number") or self.brief.number, t.get("released", []), t.get("notes", [])
        self.sound, self.taught, self.review = t.get("sound", ""), t.get("taught", []), t.get("review")
        self.result, self.reached = t.get("result") or {"reason": t["reason"], "seconds": 0}, t.get("reached")
        self.outcome = t["outcome"] | {"status": "done"} if t.get("outcome") else None
        self.lines = {}
        for e in self.log:
            self.write_down(e)

    def write_down(self, e: dict) -> dict | None:
        """The line that this event begins or completes."""
        if e["type"] == "text":
            self.lines[e["id"]] = {"id": e["id"], "side": e["side"], "text": e["text"], "at": round(e["at"] - (self.since or e["at"]), 1)}
        elif e["type"] == "translation" and e["id"] in self.lines:
            self.lines[e["id"]]["translation"] = e["text"]
        else:
            return None
        return self.lines[e["id"]]

    def remove(self) -> None:
        for path in (self.path, *self.path.parent.glob(self.path.stem + "*.wav")):
            path.unlink(missing_ok=True)

    def card(self) -> dict:
        b, o = self.brief, self.outcome or {}
        return {"job": self.id, "at": int(self.at), "phase": self.phase, "callee": b.callee if b else "", "number": self.dialed or (b.number if b else ""),
                "request": self.request[:200], "status": o.get("status", ""), "summary": o.get("summary", ""), "rehearsal": self.rehearsal,
                "reason": self.result["reason"] if self.result else ""}

    def consent(self, me: Profile) -> list[dict]:
        return [{"label": label, "value": me.locked()[label]} for label in profile.needs(me, self.brief)]

    def whole(self, me: Profile) -> dict:
        m = {"t": "ai.job", "job": self.id, "at": int(self.at), "request": self.request, "rehearsal": self.rehearsal, "phase": self.phase}
        if self.error:
            m["error"] = self.error
        if b := self.brief:
            m["brief"] = b.model_dump(exclude={"needs_ok", "voicemail", "scene", "owner_name", "ways"})
            m["brief"]["ask"] = in_turn(b.ways) + b.ask
            m["consent"] = self.consent(me)
            try:
                m["warning"] = check_number(b.number)[1] if b.number else ""
            except ValueError as e:
                m["warning"] = str(e)
        if self.phase == "calling":
            m |= {"line": self.line, "who": self.who, "question": self.question, "tries": len(self.starts)}
            if self.handover:
                m["handover"] = self.handover
            if self.listen:
                m |= {"listen": self.listen, "listening": self.listening}
            if self.line == "waiting":
                m |= {"next": self.next and int(self.next), "why": self.why}
        if self.repeatable:
            m["again"] = True
        if self.since:
            m["since"] = int(self.since)
        if self.notes:
            m["notes"] = self.notes
        if self.result:
            m["result"] = {"reason": self.result["reason"], "seconds": self.result["seconds"], "unconfirmed": not self.result.get("hangup_confirmed", True)}
        if self.outcome:
            m["outcome"] = {k: v for k, v in self.outcome.items() if k != "about_owner"}
        if self.review and self.phase == "done":
            m["review"] = {k: v for k, v in self.review.items() if k in ("good", "bad", "seconds", "share", "after")}
        return {k: v for k, v in m.items() if v is not None}


class Desk:
    """`send(dict)` reaches one app if the message names a `device`, else all of them."""

    def __init__(self, cfg: Config, client: AsyncOpenAI, send: Callable[[dict], None]):
        self._cfg, self._client, self._send = cfg, client, send
        self.detour: Callable[[], str] = str  # the gateway's way to the model
        self.jobs: dict[str, Job] = {}
        self._changes: dict[str, Changes] = {}
        self._tasks: set[asyncio.Task] = set()
        self._phone_works = self._closing = False
        self._last_me = profile.load()
        self._registering = asyncio.Lock()  # one registration at a time: ending one can end the other
        for path in sorted((DATA / "calls").glob("*.json")):
            try:
                if job := Job.load(path):
                    self.jobs[job.id] = job
            except (ValueError, KeyError, TypeError):
                log.warning("cannot read %s", path)

    def _owner(self) -> Profile:
        """Read each time, because the terminal program can change it too."""
        try:
            self._last_me = profile.load()
        except (ValueError, OSError) as e:
            log.error("using the last profile: %s", e)
        return self._last_me

    # ---- what the app sends ----

    def on_message(self, m: dict) -> None:
        handler = getattr(self, "_on_" + str(m.get("t", ""))[3:], None)
        if handler is None or self._closing:
            return
        to = {"device": m["device"]} if "device" in m else {}
        try:
            if "before" in m and time.time() > float(m["before"]):  # it waited in a dead connection
                raise Refused("This arrived too late and was not done. Try again.")
            handler(m)
        except Refused as e:
            if job := self.jobs.get(str(m.get("job"))):  # the app may have shown something old
                self._send(job.whole(self._owner()) | to)
            self._error(str(e), m)
        except (KeyError, TypeError, ValueError, AttributeError) as e:
            log.warning("bad message %s: %s", m.get("t"), type(e).__name__)  # its text could quote something private
            self._error("The assistant did not understand the app. Is one of them out of date?", m)
        else:
            if "ref" in m:
                self._send({"t": "ai.ok", "ref": m["ref"]} | to)

    def _error(self, message: str, m: dict) -> None:
        self._send({"t": "ai.error", "message": message} | {k: m[k] for k in ("job", "ref", "device") if k in m})

    def _job(self, m: dict, *phases: str) -> Job:
        job = self.jobs.get(str(m["job"]))
        if job is None:
            raise Refused("This call no longer exists.")
        # A job that can be called again counts as "ready"; the caller reopens it, but only once nothing can be refused any more.
        if phases and job.phase not in phases and not ("ready" in phases and job.repeatable):
            raise Refused("This is not possible at this point of the call.")
        return job

    def _run(self, work) -> asyncio.Task:
        task = asyncio.create_task(work)
        self._tasks.add(task)
        task.add_done_callback(self._tasks.discard)
        return task

    def _on_sync(self, m: dict) -> None:
        to = {"device": m["device"]} if "device" in m else {}
        self._send(self._me() | to)
        self._send(self._list() | to)
        for job in self.jobs.values():
            if job.phase in BUSY:
                self._show(job, to)
        for name, c in self._changes.items():
            self._send(self._proposal(name, c) | to)

    def _on_open(self, m: dict) -> None:
        self._show(self._job(m), {"device": m["device"]} if "device" in m else {})

    def _show(self, job: Job, to: dict) -> None:
        self._send(job.whole(self._owner()) | to)
        self._send_lines(job, to)

    def _send_lines(self, job: Job, to: dict = {}) -> None:
        if job.lines:
            self._send({"t": "ai.lines", "job": job.id, "items": [job.lines[n] for n in sorted(job.lines)]} | to)

    def _on_new(self, m: dict) -> None:
        name, request = str(uuid.UUID(m["job"])), _text(m["request"])
        if name in self.jobs:
            return  # sent twice
        job = self.jobs[name] = Job(name, request)
        self._plan(job, [])

    def _on_answer(self, m: dict) -> None:
        job = self._job(m, "ready", "failed")
        said, lasting = [], []
        kept = {q.question for q in job.brief.owner_questions if q.lasting} if job.brief else set()
        for a in m.get("answers") or []:
            if answer := str(a["a"]).strip()[:MAX_TEXT]:
                said.append(f"{a['q']}: {answer}")
                if a["q"] in kept:
                    lasting.append(said[-1])
        if note := str(m.get("note") or "").strip()[:MAX_TEXT]:
            said.append(note)
        rehearsed = job.record() if job.phase == "done" and job.rehearsal and job.starts else None
        if job.repeatable:
            job.reopen()
        if said:
            self._planner(job).add("\n".join(said))
        elif job.phase == "ready":
            return self._changed(job)
        self._plan(job, lasting, rehearsed)

    def _on_number(self, m: dict) -> None:
        job = self._job(m, "ready")
        try:
            number, _ = check_number(str(m["number"]))
        except ValueError as e:
            raise Refused(str(e)) from None
        if job.repeatable:
            job.reopen()
        job.brief = job.brief.model_copy(update={"number": number, "number_source": "owner"})
        self._planner(job).set_number(number)
        self._changed(job)

    def _on_dial(self, m: dict) -> None:
        if any(j.phase == "calling" for j in self.jobs.values()):
            raise Refused("Another call is in progress.")
        me, allowed, rehearse, number = self._owner(), {str(a["label"]): str(a["value"]) for a in m.get("allow") or []}, bool(m.get("rehearse")), ""
        if not rehearse and "before" not in m:
            raise KeyError("before")  # it could be placed long after the owner gave up on it
        # A yes holds for what the owner saw.
        if any(me.locked().get(label) != value for label, value in allowed.items()):
            raise Refused("Something you allowed to be told has changed. Check it and call again.")
        job = self._job(m, "ready")
        if not rehearse:
            # The owner confirmed this number on the screen. Never dial any other one.
            if not job.brief.number or str(m["number"]) != job.brief.number:
                raise Refused("The number has changed. Check it and call again.")
            try:
                number, _ = check_number(job.brief.number)
            except ValueError as e:
                raise Refused(str(e)) from None
        told, released = profile.allow(me, job.brief.model_copy(update={"facts": job.brief.facts + job.past()}), list(allowed))
        if job.repeatable:
            job.reopen()
        job.halt, job.starts = asyncio.Event(), [time.time()]
        call = self._line(job, me, told, number)
        # From here on nothing may fail before the task runs: a job left in "calling" would block all others.
        job.phase, job.line, job.rehearsal, job.dialed, job.released, job.call = "calling", "starting", rehearse, number, released, call
        job.task = self._run(self._place(job, me, told))
        self._changed(job)

    def _on_delete(self, m: dict) -> None:
        job = self._job(m)
        if job.phase in ("calling", "summing"):
            raise Refused("The call is still going on.")
        if job.task:
            job.task.cancel()
        del self.jobs[job.id]
        job.remove()
        self._send(self._list())

    def _talking(self, m: dict) -> Call:
        call = self._job(m, "calling").call
        if call is None:
            raise Refused("No call is up right now. It will be tried again.")
        return call

    def _on_reply(self, m: dict) -> None:
        job, said, question = self._job(m, "calling"), _text(m["text"]), int(m["question"])
        if job.choice and not job.choice.done() and job.question and job.question["id"] == question:
            job.choice.set_result(said)
        elif question in job.chosen:
            raise Refused("This has been answered already.")
        else:
            self._talking(m).answer(said, question)

    def _on_steer(self, m: dict) -> None:
        job, said = self._job(m, "calling"), _text(m["text"])
        job.added.append(said)
        if job.call:
            job.call.steer(said)
        else:
            self._on_event(job, {"type": "owner", "kind": "steer", "text": said})

    def _on_say(self, m: dict) -> None:
        self._talking(m).say(_text(m["text"]))

    def _on_keys(self, m: dict) -> None:
        self._talking(m).keys(str(m["digits"]))

    def _on_takeover(self, m: dict) -> None:
        if wrong := self._talking(m).take_over():
            raise Refused(wrong)

    def _on_back(self, m: dict) -> None:
        self._talking(m).give_back()

    def _on_bye(self, m: dict) -> None:
        job = self._job(m, "calling")
        job.stop()
        if job.call:
            job.call.bye()

    def _on_hangup(self, m: dict) -> None:
        job = self._job(m, "calling")
        job.stop()
        if job.call:
            job.call.hangup()

    # ---- the owner's profile ----

    def _me(self) -> dict:
        me = self._owner()
        return {"t": "ai.me", **me.model_dump(), "phone": self._phone_works,
                "lessons": [{"id": x.id, "text": x.text, "used": x.used, "by": x.by} | ({"callee": x.callee} if x.number else {}) for x in lessons.load() if not x.off],
                "voices": [{"key": v.key, "about": v.about, "gender": v.gender} for v in voices.VOICES]}

    def _on_learn(self, m: dict) -> None:
        self._run(self._learn(_text(m["text"]), m))

    async def _learn(self, said: str, m: dict | None = None) -> None:
        """Propose what to remember. `m`: the owner asked for it and wants to hear even if there is nothing."""
        try:
            c = await text.learn(self._cfg, self._client, self._owner(), said)
        except Exception as e:
            log.warning("learning failed: %r", e)
            if m:
                self._error("That did not work. Try again.", m)
            return
        if c or m:
            name = uuid.uuid4().hex
            if c:
                self._changes[name] = c
                while len(self._changes) > 10:
                    del self._changes[next(iter(self._changes))]
            self._send(self._proposal(name, c) | ({"device": m["device"]} if m and "device" in m else {}))

    def _proposal(self, name: str, c: Changes) -> dict:
        me = self._owner()
        old = {i.label: i.value for i in me.items}
        items = [{"label": label, "old": before, "new": new, "ask_first": False} for label, before, new in
                 ((profile.NAME, me.name, c.name), (profile.CALLBACK, me.callback, c.callback)) if new]
        return {"t": "ai.changes", "id": name, "forget": c.forget, "refused": c.refused,
                "items": items + [{"label": i.label, "old": old.get(i.label, ""), "new": i.value, "ask_first": i.ask_first} for i in c.items]}

    def _on_keep(self, m: dict) -> None:
        c = self._changes.pop(str(m["id"]), None)
        if c is None and m["yes"] is True:
            raise Refused("These changes are out of date. Please say it again.")
        if m["yes"] is True:
            self._remember(self._owner().updated(c))
        else:
            self._send(self._me())

    def _remember(self, me: Profile) -> None:
        before = self._owner()
        profile.save(me)
        self._send(self._me())
        for job in self.jobs.values():  # they may need the owner's OK for other items now
            if job.phase == "ready" or job.repeatable and job.consent(me) != job.consent(before):
                self._send(job.whole(me))

    def _on_set(self, m: dict) -> None:
        me = self._owner()
        new = {k: str(m[k]).strip()[:200] for k in ("name", "callback", "language", "voice") if k in m}
        if new.get("voice", me.voice) not in voices.KEYS:
            raise Refused("There is no such voice.")
        if new.get("callback"):
            try:
                new["callback"] = check_number(new["callback"])[0]
            except ValueError as e:
                raise Refused(str(e)) from None
        me = me.model_copy(update=new)
        items, forget = [Item.model_validate(m["item"])] if m.get("item") else [], [str(m["forget"])] if m.get("forget") else []
        if any(map(profile.is_secret, items)):
            raise Refused("Passwords, codes, cards and ID numbers are not stored.")
        self._remember(me.updated(Changes(name="", callback="", items=items, forget=forget, refused=[])))

    def _on_sample(self, m: dict) -> None:
        async def work() -> None:
            to = {"t": "ai.sample", "voice": m["voice"]} | ({"device": m["device"]} if "device" in m else {})
            try:
                if m["voice"] not in voices.KEYS:
                    raise ValueError("there is no such voice")
                self._send(to | {"data": voices.b64(await voices.compact(m["voice"]))})
            except Exception as e:
                log.warning("sample of %s: %r", m["voice"], e)
                self._send(to | {"error": "This sample is not ready yet."})
        self._run(work())

    # ---- the work ----

    def _list(self) -> dict:
        """The newest calls, and any that is being worked on: the app takes one that is missing for gone."""
        newest = sorted(self.jobs.values(), key=lambda j: -j.at)
        return {"t": "ai.jobs", "items": [j.card() for n, j in enumerate(newest) if n < SHOWN or j.phase in BUSY]}

    def _changed(self, job: Job, *, listed: bool = True) -> None:
        """Keep and show it. `listed`: something that the list shows has changed too."""
        self._save(job)
        self._send(job.whole(self._owner()))
        if listed:
            self._send(self._list())

    def _save(self, job: Job) -> None:
        try:
            job.save()
        except OSError:
            log.exception("cannot save %s", job.path)

    def _planner(self, job: Job) -> text.Planner:
        me = self._owner()
        if job.planner is None:
            job.planner = text.Planner(self._cfg, self._client, me, job.request, profile.earlier_calls(me), job.plan_state)
        job.planner.me, job.planner.past = me, job.past()
        job.planner.lessons = [x.text for x in lessons.active(lessons.load(), job.brief.number if job.brief else "")]
        return job.planner

    def _plan(self, job: Job, lasting: list[str], rehearsed: dict | None = None) -> None:
        planner = self._planner(job)
        planner.manner, planner.rehearsed = "", rehearsed is not None
        job.phase, job.error = "planning", ""
        job.task = self._run(self._planning(job, planner, lasting, rehearsed))
        self._changed(job)

    async def _planning(self, job: Job, planner: text.Planner, lasting: list[str], rehearsed: dict | None) -> None:
        try:
            job.brief = await planner.start()
            if planner.settled and job.tries:
                job.settle()
                planner.brief = job.brief
            else:
                job.phase = "ready"
        except Exception as e:
            log.warning("planning failed: %r", e)
            job.phase, job.error = "failed", f"The preparation failed: {e}"[:300]
        if self.jobs.get(job.id) is not job:
            return  # deleted meanwhile
        self._changed(job)
        if job.closed:
            self._send_lines(job)  # the app has dropped them
        if planner.manner and (t := rehearsed or job.spoken()):
            self._take_to_heart(job, t, planner.manner)
        if lasting:
            await self._learn("\n".join(lasting))

    def _line(self, job: Job, me: Profile, told: Brief, number: str) -> Call:
        prepare, told = None, told.model_copy(update={"ways": this_way(told.ways, len(job.starts))})
        if job.phone is None:
            job.phone = SipPhone(self._cfg.sip_server, self._cfg.sip_user, self._cfg.sip_password)
            if self._cfg.owner_phone:
                job.phone.answers = self._cfg.owner_phone, lambda line: self._listens(job, line)
        phone = job.phone

        async def start() -> None:
            async with self._registering:
                if phone.started and phone.moved():
                    log.info("this computer has another address: the phone registers anew")
                    answers = phone.answers
                    try:
                        await asyncio.wait_for(phone.stop(), 3)  # nobody answers at the old address
                    except TimeoutError:
                        pass
                    phone.answers = answers
                if job.phone is phone and not phone.started:
                    await phone.start()
            if job.phone is not phone:  # the call was over sooner
                await phone.stop()
                raise SipError("the call is over")
            if self._cfg.owner_phone and not job.listen:
                job.listen = self._cfg.sip_user
                self._changed(job, listed=False)

        async def ring_owner():
            await start()
            return await phone.dial(self._cfg.owner_phone)

        if number:
            prepare = start

            async def dial():
                return await phone.dial(number)
        else:
            dial = SimLine(self._cfg, self._client, told, voice="shida" if me.voice == "harema" else "harema").dial
            if self._cfg.owner_phone:  # only the owner's side is a real phone; without it, it is still a rehearsal
                self._run(self._try(start))
        recorder = None
        if self._cfg.record:
            recorder = Recorder(path := job.recording())
            job.sound = path.name
        learned = lessons.active(lessons.load(), number or job.brief.number)
        job.taught = [x.id for x in learned]
        call = Call(self._cfg, self._client, me, told, dial, lambda e: self._on_event(job, e), text.translator(self._cfg, self._client, me, told),
                    recorder, prepare, earlier=self._earlier(number, told.ways), ring_owner=ring_owner if self._cfg.owner_phone else None,
                    prompter=text.prompter(self._cfg, self._client, me, told), detour=self.detour, learned=[x.how for x in learned])
        if job.listening:
            call.listen(job.listener)
        return call

    @staticmethod
    async def _try(work) -> None:
        try:
            await work()
        except Exception as e:
            log.warning("the owner cannot listen: %r", e)

    def _listens(self, job: Job, line) -> None:
        """The owner has called in, to hear what is said."""
        log.info("the owner listens")
        job.heard_by(line)
        line.ended.add_done_callback(lambda _: self._changed(job, listed=False) if job.phase == "calling" else None)
        self._run(self._keep_open(line))
        self._changed(job, listed=False)

    @staticmethod
    async def _keep_open(line) -> None:
        """Silence while there is no call to hear, such as between two of them."""
        ours = -1.0  # when the last frame from here was sent
        async for _ in ticks():
            if line.ended.done():
                return
            if line.rtp.wrote == ours or time.monotonic() - line.rtp.wrote > 0.1:  # every 20 ms, until a call sends something
                line.write(SILENCE)
                ours = line.rtp.wrote

    @staticmethod
    def _menus() -> dict[str, dict]:
        """By `_menu`: the last `runs` through it, and the `way` that was learned from them."""
        try:
            return {k: v if isinstance(v, dict) else {"runs": v, "way": ""} for k, v in json.loads((DATA / "menus.json").read_text()).items()}
        except (OSError, ValueError):
            return {}

    @staticmethod
    def _menu(number: str, ways: list[Way]) -> str:
        """Each way through the menu of a number is learned by itself: the keys of one would lead the other astray.
        Not under its words, which may name the owner and change with each plan."""
        return " ".join([number, *(hashlib.sha256((" ".join(w.keys.split()) or w.how).encode()).hexdigest()[:12] for w in ways)])

    def _earlier(self, number: str, ways: list[Way] = []) -> str:
        """The way through the menu of this number, which is probably the same now."""
        menu = self._menus().get(self._menu(number, ways))
        if not menu:
            return ""
        return menu["way"] + "\nThe latest call, not yet considered in this:\n" + menu["runs"][-1] if menu["way"] and menu.get("new") else menu["way"] or menu["runs"][-1]

    def _learn_menu(self, job: Job, told: Brief) -> None:
        ways = this_way(told.ways, len(job.starts))
        name = self._menu(job.dialed, ways)
        menu = self._menus().get(name)
        # Without a key it is only of interest where a menu is known: the way that was learned may be wrong.
        if not job.rehearsal and (menu or any(e["type"] == "keys" and e["ok"] for e in job.log)) and (found := way(job.log, self._own(job))):
            menu = menu or {"runs": [], "way": ""}
            menu["runs"], menu["new"] = [*menu["runs"], found][-MENU_RUNS:], True
            self._save_menu(name, menu)
            self._run(self._study_menu(name, "\n".join([told.objective, *(w.how for w in ways)]), menu["runs"]))

    def _own(self, job: Job) -> list[str]:
        """What must not get into the notes about a menu."""
        me, b = self._owner(), job.brief
        names = [w for n in (me.name, b.owner_name if b else "") for w in re.split(r"[\s（）()・,、]+", n)]
        told = me.told_freely() + ([*b.facts, *(q.answer for q in b.likely_questions)] if b else [])
        typed = [n for w in (b.ways if b else []) for n in re.findall(r"\d{4,}", w.how) if n not in w.keys.split()]
        return [*names, *typed, *me.locked().values(), *(t for t in told if re.search(r"\d", t))]  # without a number they are ordinary words

    async def _study_menu(self, number: str, goal: str, runs: list[str]) -> None:
        """Beside the redialing, which does not wait for it."""
        try:
            found = await asyncio.wait_for(text.menu(self._cfg, self._client, goal, runs), DECIDE)
        except Exception as e:
            log.warning("could not learn the menu: %r", e)
            return
        if (menu := self._menus().get(number)) and menu["runs"] == runs:
            self._save_menu(number, menu | {"way": found, "new": False})

    def _save_menu(self, number: str, menu: dict) -> None:
        try:
            private(DATA / "menus.json", json.dumps(self._menus() | {number: menu}, ensure_ascii=False, indent=1))
        except OSError:
            log.exception("cannot save the menu")

    async def _place(self, job: Job, me: Profile, told: Brief) -> None:
        try:
            said = await self._series(job, me, told)
        finally:  # the phone stays registered through all calls, so that the owner can go on listening
            phone, job.phone, job.listener, job.listen = job.phone, None, None, ""
            await asyncio.gather(asyncio.shield(phone.stop()), return_exceptions=True)
        await self._sum_up(job, me, told, said)

    async def _series(self, job: Job, me: Profile, told: Brief) -> list[Segment]:
        """Call, and again if need be. Returns what was said in the last one."""
        while True:
            call, result = job.call, {"reason": "failed: internal error", "seconds": 0}
            try:
                result = await call.run()
            except Exception:
                log.exception("the call failed")
            job.released += call.released
            job.result, job.call, job.question, job.handover = result | {"tries": len(job.starts)}, None, None, None
            job.live += result.get("live_seconds", 0)
            self._learn_menu(job, told)
            if not await self._again(job, me, told):
                break
            now = self._owner().locked()
            if any(now.get(label) != me.locked().get(label) for label in job.released):
                break  # the owner allowed something else than what is on file by now
            job.set_aside()
            job.starts.append(time.time())
            more = [f"The owner added: {a}" for a in job.added + job.terms] + [f"This is call number {len(job.starts)} in a row; the lines were busy before."]
            try:
                job.call = self._line(job, me, told.model_copy(update={"facts": told.facts + more}), job.dialed)
            except Exception:
                log.exception("the next call could not be prepared")
                break
            job.line = "starting"
            self._changed(job)
        return call.transcript.segments

    async def _again(self, job: Job, me: Profile, told: Brief) -> bool:
        """Wait for the moment to call again. False if that is not wanted, or not useful."""
        result = job.result
        if not result.get("answered", True):
            job.reached = False
        if job.rehearsal or job.halt.is_set() or result["reason"] in FINAL or not result.get("hangup_confirmed", True):
            return False
        if result.get("talked"):
            job.reached = True
            return False
        job.line, job.next = "waiting", None
        self._changed(job, listed=False)
        busy, over = result["reason"] == "busy", time.time() - job.starts[0] > MAX_SERIES
        if busy and job.goes_on and not job.terms and job.live <= MAX_LIVE and len(job.starts) % CHECK_EVERY and not over:
            log.info("call %d of %s was busy; again at once", len(job.starts), job.id[:8])
            wait = 0
        else:
            wait = await self._decide(job, me, told)
            if wait is not None and not over and (not job.goes_on or job.live > MAX_LIVE):
                said = await self._choose(job, me)
                job.goes_on, job.live = said is not None, 0.0
                if said:  # neither yes nor no
                    job.terms.append(said)
                    wait = await self._decide(job, me, told)
            if wait is None or over or not job.goes_on:
                return self._stopped(job)
        # A recording that was taken for something else than "busy" is no failed line: the decision counts.
        rest = REST if busy or wait == 0 and any(e["type"] == "text" and e["side"] == "callee" for e in job.log) else REST_FAILED
        job.next = max(time.time() + min(max(wait, rest), REST_MAX), earliest(job.starts))
        self._changed(job, listed=False)
        try:
            await asyncio.wait_for(job.halt.wait(), job.next - time.time())
        except TimeoutError:
            pass
        job.next = None
        self._stopped(job)
        return not job.halt.is_set()

    def _stopped(self, job: Job) -> bool:
        """Always False. Notes it if the owner or the end of the program ended the series."""
        if job.halt.is_set():
            job.result = job.result | {"reason": "interrupted" if self._closing else "owner"}
        return False

    async def _decide(self, job: Job, me: Profile, told: Brief) -> int | None:
        """In how many seconds to call again, or None."""
        past = [f"{datetime.fromtimestamp(t['at']):%H:%M:%S} {t['reason']}: {t['why']}" for t in job.tries if t["at"] >= job.starts[0]]
        then = told.model_copy(update={"ways": this_way(told.ways, len(job.starts) + 1)})
        try:
            r = await self._unless_stopped(job, text.redial(self._cfg, self._client, me, then, story(job.log), job.result, past, job.terms))
        except Exception as e:
            log.warning("could not decide whether to call again: %r", e)
            busy = job.result["reason"] == "busy"
            r = text.Redial(reached=bool(job.lines) and not busy, again=busy, wait_seconds=30, why="")
        if job.halt.is_set():
            return None
        job.reached, job.why = r.reached, r.why[:200]
        log.info("call %d of %s ended with %s; again: %s in %d s", len(job.starts), job.id[:8], job.result["reason"], r.again, r.wait_seconds)
        return max(r.wait_seconds, 0) if r.again and not r.reached else None

    async def _choose(self, job: Job, me: Profile) -> str | None:
        """Ask the owner whether to go on until it gets through: "" for yes, None for no or no answer, or what else they said."""
        ask, yes, no = next(v for k, v in CHOICE.items() if k in me.language.casefold())
        why = job.why.rstrip(" 。.")
        question = f"{why}. {ask}" if why and ask.isascii() else f"{why}。{ask}" if why else ask
        number = max([int(time.time()), *(e["id"] + 1 for e in job.log if e["type"] == "question")])
        job.choice = asyncio.get_running_loop().create_future()
        self._on_event(job, {"type": "question", "id": number, "question": question, "suggestions": [yes, no], "locked": "", "wait": CHOOSE})
        halt = asyncio.create_task(job.halt.wait())
        try:
            await asyncio.wait({job.choice, halt}, timeout=CHOOSE, return_when=asyncio.FIRST_COMPLETED)
            if not job.choice.done():
                self._on_event(job, {"type": "question-timeout", "id": number})
                return None
            said = job.choice.result()
            self._on_event(job, {"type": "owner", "kind": "answer", "text": said, "question": number})
            return "" if said in (yes, "继续", "继续打", "一直打", "重拨", "続けて") or profile.agrees(said) else None if said == no or profile.refuses(said) else said
        finally:
            halt.cancel()
            job.choice = None
            job.chosen.add(number)

    @staticmethod
    async def _unless_stopped(job: Job, work) -> text.Redial:
        task, halt = asyncio.ensure_future(work), asyncio.create_task(job.halt.wait())
        try:
            await asyncio.wait({task, halt}, timeout=DECIDE, return_when=asyncio.FIRST_COMPLETED)
            if not task.done():
                raise TimeoutError("stopped, or no answer in time")
            return task.result()
        finally:
            for t in (task, halt):
                t.cancel()
            await asyncio.gather(task, halt, return_exceptions=True)

    async def _sum_up(self, job: Job, me: Profile, told: Brief, said: list[Segment]) -> None:
        if said:
            told = told.model_copy(update={"ways": this_way(told.ways, len(job.starts))})
            job.phase = "summing"
            self._changed(job)
            try:
                job.outcome = (await text.summarize(self._cfg, self._client, me, told, said, job.result, job.notes)).model_dump()
            except Exception as e:
                log.warning("no summary: %r", e)
                job.error = "The summary failed; the transcript is complete."
        job.phase = "done"
        self._changed(job)
        # That the line may still be open matters more than what was said.
        open_line = not job.result.get("hangup_confirmed", True)
        self._push(job, "result", "unconfirmed" if open_line else (job.outcome or {}).get("summary") or job.result["reason"])
        if not job.rehearsal and (t := job.spoken()) and t["at"] == job.starts[-1]:
            self._run(self._look_back(job, t))
        if not job.rehearsal and job.outcome and job.outcome["about_owner"]:
            await self._learn("\n".join(job.outcome["about_owner"]))

    def _on_feedback(self, m: dict) -> None:
        job, said = self._job(m, "done"), _text(m["text"])
        if (t := job.record() if job.rehearsal and job.starts else job.spoken()) is None:
            raise Refused("Nobody talked with the assistant in this call, so there is nothing to learn from it.")
        self._take_to_heart(job, t, said, m)

    def _take_to_heart(self, job: Job, t: dict, said: str, m: dict = {}) -> None:
        """Learn from what the owner says about this call. Kept until that is done, also through a restart."""
        job.remark = {"at": t["at"], "text": said, "rehearsal": t.get("rehearsal", False)}
        self._save(job)
        self._run(self._look_back(job, t, said, m))

    def _on_unlearn(self, m: dict) -> None:
        try:
            self._learned([x.model_copy(update={"off": x.off or x.id == m["id"]}) for x in lessons.read()])
        except OSError as e:
            raise Refused("That could not be saved. Try again.") from e

    def _learned(self, new: list[lessons.Lesson]) -> None:
        lessons.save(new)
        self._send(self._me())

    async def _look_back(self, job: Job, t: dict, said: str = "", m: dict = {}) -> None:
        """Learn from a call. `said`: what the owner thinks of it; they are told if nothing comes of that."""
        remark, problem = job.remark, ""
        try:
            problem = await self._study(job, t, said, m)
        except Exception as e:
            log.warning("could not look back on the call: %r", e)
            problem = "It could not learn from what you said about the call. Say it again."
        if self.jobs.get(job.id) is not job or not said:
            return
        if job.remark is remark:  # nothing newer
            job.remark = None
            self._save(job)
        if problem:
            self._error(problem, {"job": job.id} | m)

    async def _study(self, job: Job, t: dict, said: str, m: dict) -> str:
        me, b, rehearsal = self._owner(), Brief.model_validate(t["brief"]) if t.get("brief") else job.brief, t.get("rehearsal", False)
        b = profile.hide(me, b, [label for label in me.locked() if label not in t.get("released", [])])
        found = await asyncio.to_thread(lessons.figures, t["events"], job.path.with_name(t["sound"]) if t.get("sound") else None)
        r = await text.look_back(self._cfg, self._client, me, b, prompts.live(b, me, bool(self._cfg.owner_phone)), t["events"], t.get("notes") or [],
                                 datetime.fromtimestamp(t["at"]), found, lessons.told(lessons.load(), t.get("taught") or []), said)
        verdicts = await text.fit_to_learn(self._cfg, self._client, r.lessons, said)
        if (gone := self.jobs.get(job.id) is not job) and not said:
            return ""  # deleted: nothing of it is to stay
        # Nothing is awaited from here to the end: two reviews at once must not lose what the other has found.
        begin = next((e["at"] for e in t["events"] if e["type"] == "status" and e["status"] == "connected"), 0.0)
        agreed = next((e["at"] - begin for e in t["events"] if e["type"] == "text" and e["id"] == r.agreed), None)
        if agreed is not None:
            found["after"] = max(0, round(found.get("over", 0) - agreed))
        if not rehearsal and not gone and job.judge(t["at"], {"good": r.good[:2], "bad": r.bad[:3]} | found, anew=bool(said)):
            self._changed(job, listed=False)
        new = lessons.checked(r.lessons, verdicts, bool(said), [me.name, b.owner_name, b.callee, *(i.value for i in me.items)])
        heard = any(f.from_owner for f in new)
        if rehearsal or gone:
            new = [f for f in new if f.from_owner and not (gone and f.only_here)]
        kept = lessons.taken(lessons.read(), new, f"{job.id[:8]}-{t['at']:.0f}", t.get("number") or b.number, b.callee)
        self._learned(kept if rehearsal or gone else lessons.harmful(kept, [i for i in r.hurt if i in (t.get("taught") or [])]))
        return "" if heard or not said else "Nothing was learned from what you said about the call: it was not about how to talk. What it may tell belongs in the plan of a call."

    def resume(self) -> None:
        """Sum up the calls that a stop of this program left without a summary."""
        for job in self.jobs.values():
            if job.phase == "summing":
                said = [Segment(n, line["side"], line["text"], 0, line.get("translation", "")) for n, line in sorted(job.lines.items())]
                job.task = self._run(self._sum_up(job, self._owner(), job.brief, said))
            elif job.broken_off:  # the owner may think that it is still trying
                job.broken_off = False
                self._changed(job)
                self._push(job, "result", job.result["reason"])
            if r := job.remark:  # it was stopped before it had learned from it
                t = next((t for t in ([job.record()] if job.starts else []) + job.tries if t["at"] == r["at"]), {"at": r["at"], "events": [], "rehearsal": r["rehearsal"]})
                self._run(self._look_back(job, t, r["text"]))
            elif job.phase == "done" and (t := job.spoken()) and not t.get("review") and time.time() - t["at"] < 86400:
                self._run(self._look_back(job, t))

    def _on_event(self, job: Job, e: dict) -> None:
        now, kind = time.time(), e["type"]
        if kind == "partial":
            self._send({"t": "ai.partial", "job": job.id, "side": e["side"], "text": e["text"]})
            return
        job.log.append({"at": round(now, 2)} | e)
        if kind == "text":
            self._send({"t": "ai.lines", "job": job.id, "items": [job.write_down(job.log[-1])]})
        elif kind == "translation":
            job.write_down(e)
            self._save(job)  # so that a crash loses no more than a line
            self._send({"t": "ai.lines", "job": job.id, "items": [job.lines[e["id"]]]})
        elif kind == "status":
            job.line = e["status"]
            if job.line == "dialing" and job.starts:
                job.starts[-1] = now
            if job.line == "connected" and job.since is None:
                job.since = now
            self._changed(job, listed=False)
        elif kind == "handover":
            cue = {"cue": job.handover["cue"]} if job.handover and "cue" in job.handover else {}
            job.handover = {"state": e["state"], "from": self._cfg.sip_user} | ({"by": e["by"]} if "by" in e else {}) | cue if e["state"] else None
            self._changed(job, listed=False)
        elif kind == "cue":
            if job.handover:
                job.handover["cue"] = e["lines"]
                self._changed(job, listed=False)
        elif kind == "who":
            job.who = e["who"]
            self._changed(job, listed=False)
        elif kind == "question":
            job.question = {k: e[k] for k in ("id", "question", "suggestions", "locked")} | {"until": int(now + e.get("wait", ANSWER_TIMEOUT))}
            self._changed(job, listed=False)
            self._push(job, "question", e["question"], e["id"])
        elif kind == "question-timeout":
            job.question = None
            self._changed(job, listed=False)
        elif kind == "keys":
            if e["ok"]:
                job.notes.append({"kind": "keys", "text": e["digits"], "at": int(now), "by": e["by"]})
                self._changed(job, listed=False)
            elif e["by"] == "owner":
                self._send({"t": "ai.error", "job": job.id, "message": "These keys could not be pressed."})
        elif kind == "owner":
            job.notes.append({"kind": e["kind"], "text": e["text"], "at": int(now), "by": "owner"})
            if job.question and e.get("question") == job.question["id"]:
                job.question = None
            self._changed(job, listed=False)
        elif kind == "error":
            self._send({"t": "ai.error", "job": job.id, "message": e["message"]})

    def _push(self, job: Job, kind: str, body: str, question: int | None = None) -> None:
        self._send({"t": "ai.push", "id": job.id, "title": job.brief.callee[:80], "body": body[:300], "kind": kind} | ({"question": question} if question else {}))

    # ---- in the background ----

    async def watch_phone(self) -> None:
        """Know, and tell, whether calls are possible before the owner needs one."""
        while True:
            if not any(j.phase == "calling" for j in self.jobs.values()):
                try:
                    async with self._registering:
                        phone = SipPhone(self._cfg.sip_server, self._cfg.sip_user, self._cfg.sip_password)
                        await phone.start()
                        await phone.stop()
                    works = True
                except Exception as e:  # this must go on whatever happens
                    log.warning("the phone line does not work: %s", str(e) or type(e).__name__)
                    works = False
                if works != self._phone_works:
                    self._phone_works = works
                    self._send(self._me())
            await asyncio.sleep(PHONE_CHECK)

    async def make_voices(self) -> None:
        for key, why in (await voices.prepare(self._cfg, self._client)).items():
            log.warning("voice %s: %s", key, why)

    async def close(self) -> None:
        """End a call in progress properly; the rest can be interrupted and goes on after the next start."""
        self._closing = True
        calls = [j for j in self.jobs.values() if j.phase == "calling"]
        for j in calls:
            j.stop()
            if j.call:
                j.call.hangup("interrupted")
        end = asyncio.get_running_loop().time() + 30
        while any(j.phase == "calling" for j in calls) and asyncio.get_running_loop().time() < end:
            await asyncio.sleep(0.05)
        for t in list(self._tasks):
            t.cancel()
        await asyncio.gather(*self._tasks, return_exceptions=True)


def _text(value: str) -> str:
    value = str(value).strip()[:MAX_TEXT]
    if not value:
        raise Refused("There is no text.")
    return value
