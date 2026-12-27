"""One phone call: audio between a line and the live model, the owner's input, and the rules.

A line is anything with `ringing`, `early`, `answered` (events), `ended` (future of a reason), `read()`,
`write(frame)`, `dtmf(digits)` and `hangup()`: the SIP phone, or a simulated callee.

Everything that happens is reported through `emit(dict)`; the terminal shows it today and the
Hedy app can show the same events later.
"""

from __future__ import annotations

import asyncio
import difflib
import json
import logging
import re
import time
from collections.abc import Awaitable, Callable
from typing import Any

from openai import AsyncOpenAI

from . import prompts, voices
from .audio import SILENCE, Handset, Loudness, Recorder, SpeechDetector, level, mix, ticks
from .brief import Brief
from .config import Config
from .ears import LOUD, Ears, hints
from .live import START_TIMEOUT, Live, LiveError, Playback, Unreachable
from .pace import WAIT, Pace, Words
from .profile import Profile, agrees
from .rules import MACHINES, PERSON_SURE, Rules
from .text import only_acknowledges
from .transcript import Transcript
from .turn import Turn, nods

log = logging.getLogger("hedy.call")
RING_TIMEOUT = 70
PICKED_UP = "The callee has picked up. Let them greet first, then open as planned."
EARLY = "A recording has begun to speak before anybody picked up. Stay silent, and treat it as an automated menu or a queue."
ANSWERED = "The call has been answered now. The recording may go on, or a person may come on the line: listen first. Nothing you said before now was heard; open as planned when a person speaks."
ANSWER_TIMEOUT = 90
REVIVALS_TALKING = 4
CALM = 60.0  # a session that has lasted this long makes up for the ones lost before it
REVIVE_WITHIN = 8.0  # for one attempt
PATIENCE, PATIENCE_QUEUE = 25.0, 120.0  # how long to go on trying to reach the model: a person waits, a queue or a ringing phone does not mind
CUE_WAIT = 8
CUE_READ = 4.0  # a line stays at least this long, also if the talk has gone on
OWNER_AWAY = 60  # after an unanswered question, do not keep the callee waiting for another one
RING_OWNER = 40  # the PBX stops after 30 s
JOIN_PAUSE, JOIN_MAX = 0.6, 6.0  # the owner is put on when the assistant has told the callee, not in the middle of it
HALF_A_GOODBYE = 25  # frames of speech
NEW_SENTENCE, ANNOUNCED = 0.3, 25  # so many frames of speech after a pause: not the rest of what it was saying
ANNOUNCE_AFTER = 3.0  # if the model has not told the callee by itself that the owner is coming
MISSED_WAIT = 30.0  # whoever has just not come is not rung again at once: “then please have them call” is an answer to that
HEARD = 15  # frames of the owner's voice, 20 ms each, that make a word
WISH_CHECK, WISHED = 1.5, 0.6
MISSED_MAX = 2  # after the owner has not come so often, the callee's wish does not make their phone ring again
AN_AI = re.compile(r"(?<![A-Za-z])(AI|A\.I\.|IA|KI|ИИ)(?![A-Za-z])|人工|自動|自动|(?i:automated|artificial|virtual)|인공")
QUESTION = re.compile(r"(か|[?？])[。\s]*$")
CALLEE_LEVEL, CALLEE_FRAMES = 250, 3  # 60 ms of sound, so a click does not count as speech
NUDGES = {"hello": prompts.HELLO, "disclose": prompts.DISCLOSE, "quiet": prompts.QUIET, "waiting": prompts.WAITING,
          "wrap_up": prompts.WRAP_UP, "give_up": prompts.GIVE_UP, "cannot_ask": prompts.CANNOT_ASK}


class Call:
    def __init__(self, cfg: Config, client: AsyncOpenAI, me: Profile, brief: Brief, dial: Callable[[], Awaitable[Any]],
                 emit: Callable[[dict], None], translate=None, recorder: Recorder | None = None, prepare: Callable[[], Awaitable[Any]] | None = None,
                 earlier: str = "", ring_owner: Callable[[], Awaitable[Any]] | None = None, prompter=None, detour: Callable[[], str] = str,
                 learned: list[str] = []):
        """`prepare` gets the line ready to dial. A hang-up during it, or before the model is there, means that nothing is dialed.
        `earlier`: how earlier calls to this number went, for finding the way through its menu.
        `ring_owner` makes the owner's own phone ring and returns that line; without it they cannot be put through.
        `prompter` finds what the owner could say next while they are on the line.
        `detour` gives the gateway's way to the model at that moment (see Live).
        `learned`: what earlier calls have taught about how to talk."""
        self._detour, self._learned = detour, learned
        self._prompter, self._cue_due, self._cueing = prompter, False, None
        self._listener: Any = None  # the owner's line, if they are listening
        self._louder = Loudness()  # the callee, as the owner hears them
        self._cue: list[dict] = []  # on the owner's screen
        self._cue_at, self._cue_old = 0.0, False  # since when (0: nothing yet); has anybody but the owner spoken since the last look?
        self._cue_news, self._cue_idle = asyncio.Event(), False  # somebody has spoken since; the callee has put the owner on hold
        self._came_after = 0  # so much had been said when the owner came on the line
        self._earlier, self._ring_owner = earlier, ring_owner
        self.handover = ""  # "ringing" while the owner's phone rings, "talking" while they are on the line instead of the assistant
        self._leaving = False  # the owner has asked to end the call: their phone does not ring any more
        self._handed: int | None = None  # where in the transcript the latest hand-over ended, one way or the other
        self._owner_line: Any = None
        self._ringing: asyncio.Task | None = None
        self._ears: Ears | None = None
        self._rang_at = self._came_at = self._talking_at = 0.0
        self._missed, self._tell, self._giving_back, self._wanted_by = 0, False, False, ""
        self._announce, self._missed_at, self._told_away = False, float("-inf"), False
        self._owner_loud, self._owner_spoke = 0, False  # frames in which the owner was heard, and whether their words are known
        self._voice_at, self._announced = 0.0, 0
        self._deserted = False  # the owner was asked to step in for an assistant that cannot be reached
        self._deaf = self._ended = self._gone = False  # nobody writes down the callee; the call is over; the model cannot be reached
        self._cfg, self._client, self._me, self._brief, self._dial, self._prepare = cfg, client, me, brief, dial, prepare
        self._show, self._recorder = emit, recorder
        self.transcript = Transcript(self._emit, translate)
        self.rules = Rules(max_seconds=cfg.max_minutes * 60)
        self._turn, self._cue_waits = Turn(), False
        self._pace, self._handset = Pace(), Handset()
        self._words, self._lost = Words(), []  # what the callee may not have heard yet, and what they have not
        self._disclosed_at = self._goodbye_at = 0  # how much it had said (see `Pace.taken`) when it was known to have said so
        self._since_lost: str | None = None  # what it has said since a loss, until it says again that it is an AI
        self._fresh = False  # since the owner's phone rings, the assistant has come to the end of what it was saying
        self.open_question: int | None = None  # with the owner now
        self._questions: dict[int, str] = {}  # all that have no answer yet
        # Not from 1: an app must be able to tell a question of this call from one of an earlier call for the same job.
        self._asked, self._last_question = int(time.time()), ""
        self._on_file: dict[int, tuple[str, str]] = {}  # questions about a locked item: its label and value
        self.released: list[str] = []  # labels of the locked items the owner let the callee know
        self._away_until = 0.0
        self._ready: list[tuple[str, str]] = []  # questions and the owner's answers, until the moment is right to pass them on
        self._notes: list[str] = []  # what the owner added, for a replacement session
        self._queued: list[str] = []  # owner input while there is no session to give it to
        self._line: Any = None
        self._live: Live | None = None
        self._down = True  # no session to talk to: before the first one, and while one is replaced
        self._reviving: asyncio.Task | None = None
        self._closing: list[asyncio.Task] = []
        self._revivals, self._up_at = 0, 0.0
        self._hangup: str | None = None
        self._hung_up = asyncio.Event()
        self._tools: dict[str, list[dict]] = {}  # tool calls by delegation, until its response is complete
        self._pressed = ("", 0.0)
        self._sent: set[str] = set()  # the keys that the assistant has pressed
        self._seq = 0  # numbers the transcript deltas
        self._deltas: dict[str, int] = {}
        self._callee_said: dict[int, str] = {}  # by delta: what they had said by then since somebody else spoke
        self._live_seconds = 0.0

    def _emit(self, event: dict) -> None:
        try:
            self._show(event)
        except Exception:  # a broken display must not take the call down with it
            log.exception("showing %s failed", event.get("type"))
        if event["type"] == "text":
            self._cue_old = self._cue_old or event["side"] != "owner"
            self._cue_waits = bool(self._cue and self._turn.theirs(time.monotonic()) == "more")  # nothing to say yet, and time to read
            if not self._cue_waits:
                self._prompt()

    # ---- the owner ----

    def answer(self, text: str, question: int | None = None) -> None:
        """Answer a question by its id, or the open one. Without any, this is a remark."""
        question = self.open_question if question is None else question
        q = self._questions.pop(question, None) if question is not None else None
        if q is None:
            return self.steer(text)
        self._away_until = 0.0
        answer = text
        if question in self._on_file:
            label, value = self._on_file[question]
            if agrees(text):
                answer = value
            if value in answer:
                self.released.append(label)
            else:
                answer += " (You have not been given the content of this item.)"
        note = f"Asked “{q}”, answered: {answer}"
        if question != self.open_question:
            return self._owner("answer", text, prompts.LATE_ANSWER.format(q=q[:200], a=answer), note, question=question)
        self.open_question = None
        self._owner("answer", text, None, note, question=question)
        self._ready.append((q[:200], answer))
        self.rules.answer_arrived(time.monotonic())
        if self._down:
            self._pass_on()

    def _pass_on(self) -> None:
        """Give the model the owner's answers now."""
        if self._ready:
            ready, self._ready = self._ready, []
            if self.open_question is None:
                self.rules.question_closed()
            self._give(prompts.ANSWER.format(q="” and “".join(q for q, _ in ready), a=ready[0][1] if len(ready) == 1 else "".join(f"\n- {q} {a}" for q, a in ready)))

    def steer(self, text: str) -> None:
        correction = self._ready and self.open_question is None
        if correction:  # typed right after an answer, it is often a correction: say both at once
            q, answer = self._ready[-1]
            self._ready[-1] = q, answer + "\n" + prompts.STEER_ANSWER.format(a=text)
        self._owner("steer", text, None if correction else prompts.STEER.format(a=text), text)

    def say(self, text: str) -> None:
        self._pass_on()
        self._owner("say", text, prompts.SAY.format(a=text), f"Asked you to say: {text}")

    def bye(self) -> None:
        if self.rules.answered is None or self.handover == "talking":
            return self.hangup()
        if self.handover:
            self._let_owner_go()
            self.rules.not_handed_over(time.monotonic())
            self._set_handover("")
        self._pass_on()
        self._owner("bye", "", prompts.BYE, "Asked you to end the call.")

    def keys(self, digits: str, by: str = "owner") -> bool:
        ok = bool(re.fullmatch(r"[0-9*#]{1,16}", digits)) and self.rules.connected is not None and self._line.dtmf(digits)
        # What the owner types while they talk can be a PIN: that is between them and the callee.
        self._emit({"type": "keys", "digits": "•" * len(digits) if self.handover == "talking" else digits, "ok": bool(ok), "by": by})
        return bool(ok)

    def hangup(self, reason: str = "owner") -> None:
        self._hangup = self._hangup or reason
        self._hung_up.set()

    async def _unless_hung_up(self, work: Awaitable) -> Any:
        """The result of `work`, or None if the owner hangs up first."""
        task, over = asyncio.ensure_future(work), asyncio.create_task(self._hung_up.wait())
        try:
            await asyncio.wait({task, over}, return_when=asyncio.FIRST_COMPLETED)
            return task.result() if task.done() else None
        finally:
            over.cancel()
            if not task.done():
                task.cancel()
                await asyncio.gather(task, return_exceptions=True)

    def _owner(self, kind: str, text: str, instruction: str | None, note: str, **more) -> None:
        self._leaving = kind == "bye"
        if not self._leaving:
            self.rules.leaving = None
        self._emit({"type": "owner", "kind": kind, "text": text} | more)
        self._notes.append(note)
        if instruction:
            self._give(instruction)

    def _give(self, instruction: str) -> None:
        if self.handover == "talking" and not self._giving_back:
            return  # it is in the notes, which the assistant gets when it is back
        if self._down:
            self._queued.append(instruction)
        else:
            self._tell_live(instruction)
            if self._leaving:  # a goodbye that is said already is all that the owner wants
                self.rules.leave(time.monotonic())
            else:
                self.rules.owner_told(time.monotonic())

    def _tell_live(self, instruction: str) -> None:
        self._turn.order(time.monotonic())
        self._unheard()
        self._live.tell(instruction)

    def _unheard(self) -> None:
        """Tell the model what it has not said, though it believes so."""
        if said := self._turn.unheard:
            self._turn.unheard = ""
            self._emit({"type": "nudge", "which": "not-your-turn", "text": said})
            self._live.tell(prompts.UNHEARD.format(said=said[:300]), channel="thinking")

    def _up(self, live: Live, first: list[str]) -> None:
        """Start using this session. Nothing may come between emptying the queue and `_down = False`."""
        self._live = live
        self._turn.reset(live.play)
        if first or self._queued:
            self._turn.order(time.monotonic())
        for text in first + self._queued:
            live.tell(text)
        if self._leaving and self._queued:
            self.rules.leave(time.monotonic())
        self._queued.clear()
        self._down = False

    # ---- the owner takes the line ----

    def take_over(self, by: str = "owner") -> str:
        """Put the owner on the line in place of the assistant: at once if they are listening already, otherwise by
        ringing their phone. Returns what is in the way, or nothing."""
        listening = self._listening()
        if self._ring_owner is None and not listening:
            return "You cannot be put through on this line."
        if self.rules.connected is None:
            return "Nobody is on the line yet."
        if self._ended or self._hangup:
            return "The call is over."
        now = time.monotonic()
        self._turn.reset(self._live.play)
        if listening and by == "owner" and self.handover != "talking":
            self._let_owner_go()  # their phone, if it rings
            self._rang_at, self._came_at, self._wanted_by, self._tell = now, now, by, False
            self.rules.hand_over()
            self._owner_line = self._listener
            self._join(now)
            return ""
        if self.handover:
            return ""
        self._rang_at, self._came_at, self._wanted_by = now, 0.0, by
        self._tell = by == "owner" and self._person_there()
        self._voice_at, self._announced, self._fresh = self.rules.assistant_loud, 0, False
        self.rules.hand_over()
        self._set_handover("ringing", by=by)
        if self._tell:
            self._give(prompts.HAND_OVER)
        if not listening:  # otherwise they have heard it and only need to say yes
            self._ringing = asyncio.create_task(self._ring_owner())
        return ""

    def listen(self, line: Any) -> None:
        """Let the owner hear both sides on this line. They are not heard before they take over."""
        if self.handover == "talking" and self._owner_line is self._listener:
            self._owner_line = line  # they talk, and have called in anew
        self._listener = line

    def _listening(self) -> bool:
        return self._listener is not None and not self._listener.ended.done()

    def give_back(self) -> str:
        """The assistant goes on. The owner is not heard any more, but stays on the line until it is there."""
        if self.handover == "ringing":
            if self._wanted_by == "callee":
                self._missed, self._missed_at = self._missed + 1, time.monotonic()
            self._wanted_by = ""  # they have changed their mind
            self._not_there()
        elif self.handover == "talking" and not self._giving_back:
            self._giving_back = self._down = True
            if self._reviving:  # one that would not know that it is its turn
                self._reviving.cancel()
                self._closing.append(self._reviving)
            back = prompts.BACK if self._owner_spoke else prompts.BACK_UNWRITTEN if self._owner_loud >= HEARD else prompts.BACK_UNHEARD
            back += prompts.STILL_THERE if self._ring_owner else ""
            self._reviving = asyncio.create_task(self._revive(back if self._person_there() else prompts.BACK_QUEUE))
            self._emit({"type": "handover", "state": "returning"})
        return ""

    def _person_there(self) -> bool:
        return self.rules.answered is not None and self.rules.who not in MACHINES

    def _set_handover(self, state: str, **more) -> None:
        self.handover = state
        self._emit({"type": "handover", "state": state} | more)
        if state:
            self._leaving = False  # they have thought better of it
            self.rules.leaving = None
            self._prompt()
        else:
            self._handed = self.transcript.mark
            self._cue, self._cue_due, self._cue_waits, self._cue_at, self._cue_idle = [], False, False, 0.0, False
            if self._cueing is not None:
                self._cueing.cancel()  # what it finds would turn up in the next hand-over
                self._closing.append(self._cueing)
                self._cueing = None

    def _prompt(self) -> None:
        """Look for what the owner could say now, from the moment their phone rings."""
        if self._prompter is None or not self.handover or self._giving_back:
            return
        if self._cue and self.handover != "talking":
            return  # the first line stays until the owner is on the line
        machine = self.rules.answered is None or self.rules.who in MACHINES
        if machine and not self._owner_spoke and self._cue:
            return  # nobody to say it to: the first line stays
        if machine and self._cue_idle:  # an announcement while they wait: nothing to say
            self._cue_due, self._cue_old = False, True
            return self._screen([])
        self._cue_idle = machine and self._owner_spoke  # one more look: they may have been asked to wait
        self._cue_due = True
        self._cue_news.set()
        if self._cueing is None or self._cueing.done():
            self._cueing = asyncio.create_task(self._find_cue())

    async def _find_cue(self) -> None:
        while self._cue_due and self.handover:
            self._cue_due = self._cue_old = False
            self._cue_news.clear()
            said = list(self.transcript.segments)
            before = self._came_after if self.handover == "talking" else len(said)
            try:
                found = await asyncio.wait_for(self._prompter(said, list(self._notes), list(self._cue), before), CUE_WAIT)
            except Exception as e:
                log.warning("no line for the owner: %r", e)
                continue
            if found is None:
                continue
            left = self._cue_at + CUE_READ - time.monotonic()
            if self._cue and said and said[-1].side == "owner" and not self._cue_old and left > 0:
                # They have only stopped for breath in the middle of the line.
                try:
                    await asyncio.wait_for(self._cue_news.wait(), left)
                    continue
                except TimeoutError:
                    pass
            # If the callee has said more since, it is looked for again, and meanwhile the owner can finish the line they are reading.
            if self.handover and not self._giving_back and (not self._cue_at or not self._cue_old or left <= 0):
                self._screen(found)

    def _screen(self, lines: list[dict]) -> None:
        if lines != self._cue:
            self._cue, self._cue_at = lines, time.monotonic()
            self._emit({"type": "cue", "lines": lines})

    def _let_owner_go(self) -> None:
        ringing, line, ears = self._ringing, self._owner_line, self._ears
        self._ringing = self._owner_line = self._ears = None
        if line is self._listener:
            line = None  # they go on listening

        async def end() -> None:
            nonlocal line
            if ringing and line is None:
                line = next(iter(await asyncio.gather(ringing, return_exceptions=True)))
            if hasattr(line, "hangup"):
                await line.hangup()
            if ears:
                await ears.close()
        self._closing.append(asyncio.create_task(end()))

    def _not_there(self) -> None:
        self._let_owner_go()
        self._announce = False
        if self._wanted_by == "callee":
            self._missed, self._missed_at = self._missed + 1, time.monotonic()
        self.rules.not_handed_over(time.monotonic())
        self._set_handover("", why="missed")
        if self._person_there():
            self._give(prompts.NOT_JOINED if self._wanted_by == "owner" else prompts.NOT_THERE)

    def _join(self, now: float) -> None:
        """The owner is on the line from here on, and the assistant is not heard any more."""
        if self.open_question is not None:
            self._emit({"type": "question-timeout", "id": self.open_question})
            self.open_question = None
        self._ready.clear()
        self._deaf = False
        self.rules.question_closed()
        self.transcript.flush()
        if self._pace.pending:
            self._lose(now)
        self._talking_at, self._owner_spoke, self._owner_loud, self._announce = now, False, 0, False
        self._came_after = len(self.transcript.segments)
        self._missed, self._missed_at, self._told_away = 0, float("-inf"), False  # they do come
        self._live.tell(prompts.OWNER_ON, channel="thinking")
        self._set_handover("talking")
        self._ears = Ears(self._client, self._cfg.ears_model, self._owner_words, hints(self._brief))

    def _callee_wish(self) -> None:
        """The callee has asked for the owner. That is not left to the model, which may promise a call later instead."""
        if self._ring_owner is None or self.handover or time.monotonic() - self._missed_at < MISSED_WAIT:
            return
        if self._handed is None:
            self._put_on()
        elif said := self.transcript.dialogue(self._handed):
            self._closing.append(asyncio.create_task(self._wished_again(said)))

    async def _wished_again(self, said: list[tuple[str, str]]) -> None:
        """After a hand-over the session takes almost anything for a wish, since the first one is still in its context.
        So the words since then are judged once more, on their own."""
        try:
            async with asyncio.timeout(WISH_CHECK):
                r = await self._client.decisions.create(model=self._cfg.backend_model, **prompts.wished_again(self._brief.owner_name, said))
            if (prompts.wish({a.name: getattr(a, "probability", None) for a in r.answers}) or 0) <= WISHED:
                return
        except Exception as e:
            log.warning("cannot judge the callee's wish again: %r", e)
        self._put_on()

    def _put_on(self) -> None:
        if self.handover or self._ended or self._hangup or self._leaving:
            return
        if self._missed >= MISSED_MAX:
            if not self._told_away:
                self._told_away = True
                self._tell_live(prompts.AWAY)
            return
        if self.take_over("callee"):
            return
        self._emit({"type": "nudge", "which": "put-through"})
        self._live.tell(prompts.PUT_ON, channel="thinking")  # it is usually about to say so
        self._announce = True

    def _owner_words(self, words: str) -> None:
        self._owner_spoke = self._owner_spoke or any(c.isalnum() for c in words)
        self.transcript.add("owner", words, 0, time.monotonic())

    def _exchange(self, now: float, louder: bytes) -> bytes:
        """Audio while the owner's phone rings or they are on the line, who hears `louder`. Returns what the callee gets to hear."""
        spoken, line = self._live.play.get(trim=not self._pace.skipping), self._owner_line
        if self.handover != "talking":
            self._fresh = self._fresh or not self._pace.pending and now - self._voice_at >= NEW_SENTENCE
        if self.handover == "talking" or self.rules.answered is None:
            self._pace.clear()
        else:
            spoken = self._paced(now, spoken)
        if line is None:
            return spoken
        own = line.read()
        if line.answered.is_set() and not line.ended.done():
            self._came_at = self._came_at or now
            line.write(louder)
        if self.handover != "talking":
            if level(spoken) >= Playback.QUIET:
                if self._fresh:
                    self._announced += 1
                self._voice_at = now
            return spoken
        for digit in line.pressed():
            self.keys(digit)
        if self._giving_back:
            return SILENCE
        self._owner_loud += level(own) > LOUD
        if self._ears:
            self._ears.hear(own)
        return own

    def _owner_tick(self, now: float) -> str:
        """Goes through the steps of putting the owner through. Returns why the call is over, if it is."""
        if self.handover == "ringing":
            if self._announce and now - self._rang_at >= ANNOUNCE_AFTER:
                self._announce = False
                if self.rules.assistant_loud < self._rang_at and not self._pace.pending and self._person_there():
                    self._give(prompts.PUT_ON)
            if self._ringing is None:  # they are listening: it is up to them
                if now - self._rang_at > RING_OWNER or not self._listening() and (self._ring_owner is None or self._gone):
                    self._not_there()
                elif not self._listening():  # not any more: the usual way, then
                    self._rang_at = now
                    self._ringing = asyncio.create_task(self._ring_owner())
                return ""
            if self._owner_line is None and self._ringing.done():
                if self._ringing.exception():
                    log.warning("the owner's phone cannot be rung: %r", self._ringing.exception())
                    self._not_there()
                    return ""
                self._owner_line = self._ringing.result()
            line = self._owner_line
            if line and line.ended.done() or now - self._rang_at > RING_OWNER and not self._came_at:
                self._not_there()
            elif self._came_at:
                told = now - self._voice_at >= JOIN_PAUSE and not self._pace.pending and (self._announced >= ANNOUNCED or not self._tell)
                if told or not self._person_there() or now - self._came_at >= JOIN_MAX:
                    self._join(now)
            return ""
        if self._person_there():
            self.rules.talked = True
        if self._cue_waits and self._turn.theirs(now) != "more":
            self._cue_waits = False
            self._prompt()
        gone = self._owner_line.ended.done()
        if self._reviving and self._reviving.done():
            back, self._reviving = self._reviving.result(), None
            if back and self._giving_back:
                self._giving_back = self._gone = False
                self._revivals = 0
                self._let_owner_go()
                self.rules.back(now, now - max(self._talking_at, self.rules.answered or 0), self._owner_spoke or self._owner_loud >= HEARD)
                self._set_handover("")
                return ""
            if self._giving_back:
                self._giving_back = False
                self._emit({"type": "error", "message": "The assistant could not come back. You are still on the line."})
                self._set_handover("talking")
            if not back:
                self._not_heard()
        elif self._reviving is None and self._live.lost.done() and not self._deaf:  # it still writes down the callee
            log.warning("live session lost while the owner talks: %s", self._live.lost.result())
            self._revivals = 1 if now - self._up_at > CALM else self._revivals + 1
            if self._revivals > REVIVALS_TALKING:
                self._not_heard()
            else:
                self._down = True
                self._reviving = asyncio.create_task(self._revive(prompts.OWNER_ON))
        return "owner" if gone and not self._giving_back else ""

    def _not_heard(self) -> None:
        if not self._deaf:
            self._deaf = True
            self._emit({"type": "error", "message": "What the callee says is not written down any more. You are still on the line."})

    # ---- the call ----

    async def run(self) -> dict:
        reason, confirmed = "failed", True
        try:
            if self._prepare:
                await self._unless_hung_up(self._prepare())
            # The model first, so that nobody picks up to silence.
            if not self._hangup and (live := await self._unless_hung_up(self._open())):
                self._up(live, [])
            if self._hangup:
                reason = self._hangup
            else:
                self._emit({"type": "status", "status": "dialing"})
                self._line = await self._dial()
                reason = await self._loop()
        except LiveError as e:
            reason = f"model unavailable: {e}"
        except Exception as e:
            log.exception("the call failed")
            reason = f"failed: {e}"
        finally:
            self._ended = True
            answered = self.rules.answered is not None
            seconds = time.monotonic() - self.rules.answered if answered else 0.0
            if self.handover:
                self._let_owner_go()
                self._set_handover("")
            if self._line is not None:
                confirmed = await self._line.hangup()
            if not confirmed:
                self._emit({"type": "error", "message": "The PBX did not confirm the hang-up. The call may still be up: check it."})
            self._emit({"type": "status", "status": "ended", "reason": reason, "seconds": round(seconds, 1)})
            for task in filter(None, (self._reviving, self._cueing)):
                task.cancel()
                await asyncio.gather(task, return_exceptions=True)
            await asyncio.gather(*([self._close(self._live)] if self._live is not None else []), *self._closing, return_exceptions=True)
            if self._recorder:
                self._recorder.close()
            await self.transcript.finish()
        return {"reason": reason, "seconds": round(seconds, 1), "live_seconds": round(self._live_seconds, 1), "hangup_confirmed": confirmed, "answered": answered, "talked": self.rules.talked}

    async def _close(self, live: Live) -> None:
        await live.close()
        self._live_seconds += live.seconds

    async def _open(self, history: list[dict] | None = None, within: float = START_TIMEOUT, home: bool = True) -> Live:
        b, me, cfg = self._brief, self._me, self._cfg
        voice, about_voice, gain = voices.session(me.voice)
        session = {
            "model": cfg.live_model,
            "instructions": prompts.live(b, me, bool(self._ring_owner), self._learned) + about_voice,
            "audio": {"output": {"voice": voice}},
            "speech_eagerness": cfg.speech_eagerness,
            "delegation": {"type": "responses", "acknowledgement_delay_ms": 800, "responses": {
                "model": cfg.backend_model, "instructions": prompts.backend(b, me, self._earlier, bool(self._ring_owner)), "tools": prompts.tools(me, bool(self._ring_owner))}},
            "triggers": prompts.triggers(b, self._earlier, bool(self._ring_owner)),
            "store": False,
        }
        live = Live(self._client, session | ({"input": history} if history else {}), self._on_event, gain, self._detour(), within, home)
        await live.start()
        return live

    async def _loop(self) -> str:
        line, rules, dialed = self._line, self.rules, time.monotonic()
        loud, rang, speech = 0, False, SpeechDetector()
        async for _ in ticks():
            now = time.monotonic()
            if line.ended.done():
                why = line.ended.result()
                # An exchange that plays a recording and then gives up says less with its code than the recording did.
                return rules.given_up or why if rules.answered is None and why != "local" else why
            if self._hangup:
                return self._hangup
            heard = line.read()
            voice = rules.answered is None and speech.heard(heard)
            if rules.connected is None:
                answered = line.answered.is_set()
                if answered or voice and line.early.is_set():
                    rules.connect(now, answered)
                    self._live.play = Playback()
                    self._live.tell(PICKED_UP if answered else EARLY, channel="thinking")
                    self._emit({"type": "status", "status": "connected"})
                elif now - dialed > RING_TIMEOUT:
                    return "no-answer"
                elif line.ringing.is_set() and not rang:
                    rang = True
                    self._emit({"type": "status", "status": "ringing"})
            elif rules.answered is None and voice:
                rules.heard_voice(now)
            if rules.connected is not None and rules.answered is None and line.answered.is_set():
                rules.answer(now)
                self._live.tell(ANSWERED, channel="thinking")

            if rules.connected is None:
                self._live.audio(SILENCE)
                self._live.play.get()
                line.write(SILENCE)
            else:
                loud = loud + 1 if level(heard) > CALLEE_LEVEL else 0
                if loud >= CALLEE_FRAMES:
                    rules.heard_callee(now, SpeechDetector.is_tone(heard))
                self._live.audio(heard)
                louder = self._louder(heard)
                self._pace.hear(louder, heard)
                spoken = self._exchange(now, louder) if self.handover else self._speak(now)
                talking = self.handover == "talking"
                if rules.answered is None and not talking:
                    spoken = SILENCE  # nobody can hear it yet, and it could disturb the menu
                if not talking and level(spoken) >= Playback.QUIET:
                    rules.heard_assistant(now)
                rules.saying = self._pace.pending
                if not talking:
                    spoken = self._handset(spoken)
                line.write(spoken)
                self._record(heard, spoken)
                if self._listening() and self._listener is not self._owner_line:
                    self._listener.write(mix(louder, spoken))
                    self._listener.read(), self._listener.pressed()  # nobody hears them, now or later
            self.transcript.tick(now)

            if self.handover:
                if why := self._owner_tick(now):
                    return why
                if self.handover == "talking":
                    continue  # the owner decides when it is over

            if self._reviving:
                if not self._reviving.done():
                    if rules.left(now) <= 0:
                        return "time-limit"
                    continue  # nobody to nudge
                self._gone = not self._reviving.result()
                self._reviving = None
            elif self._live.lost.done() and not self._gone:
                log.warning("live session lost: %s", self._live.lost.result())
                if now - self._up_at > CALM:
                    self._revivals = 0
                self._gone = self._revivals >= 2
                if not self._gone:
                    self._revivals += 1
                    self._emit({"type": "status", "status": "reconnecting"})
                    self._down = True
                    self._reviving = asyncio.create_task(self._revive())
                    self._pass_on()  # queued for the new session
                    continue
            if self._gone:
                if self.handover:
                    continue  # the owner may still come to the phone
                if self._listening() and self._person_there() and not self._deserted:
                    self._deserted, self._rang_at, self._came_at, self._wanted_by = True, now, 0.0, ""
                    self.rules.hand_over()
                    self._emit({"type": "error", "message": "The assistant has dropped out of the call. Speak to them yourself now, or the call ends."})
                    self._set_handover("ringing", by="callee")
                    continue
                return "model-lost"

            if self._ready and self.open_question is None:
                if rules.answer_due(now):
                    self._pass_on()
            elif rules.asked_at is not None and now - rules.asked_at > ANSWER_TIMEOUT:
                self._emit({"type": "question-timeout", "id": self.open_question})
                self._tell_live(prompts.NO_ANSWER.format(q=self._questions[self.open_question][:300]))
                self.open_question, self._away_until = None, now + OWNER_AWAY
                rules.question_closed()
                self._pass_on()  # the answer to the question before it
            match rules.tick(now):
                case ("hangup", why):
                    return why
                case ("nudge", which):
                    self._emit({"type": "nudge", "which": which})
                    self._tell_live(prompts.greeted(self._brief) if which == "greeted" else NUDGES[which])
                case ("put_through", _):
                    self._callee_wish()
                case ("delegate", why):
                    self._emit({"type": "nudge", "which": f"delegate-{why}"})
                    if why == "menu":
                        self._live.tell(prompts.MENU_SILENT, channel="thinking")
                    self._live.delegate()
        raise AssertionError("unreachable")

    def _speak(self, now: float) -> bytes:
        """The assistant's next frame, unless the callee still has the floor."""
        frame = self._turn.frame(now, self._live.play, self.rules.disclosed and self.rules.who in ("person", "hold"))
        for event in self._turn.released():
            self._on_event(event, heard=True)
        if self.rules.answered is None:
            self._pace.clear()
        else:
            if self._turn.stopped:
                self._turn.stopped = False
                if self._pace.pending:  # the beginning of that sentence, and perhaps one before it
                    self._turn.unheard = self._lose(now) or self._turn.unheard
                self._pace.clear()
            frame = self._paced(now, frame, self._turn.nodding)
        self._unheard()
        self.rules.floor = self._turn.holding or self._turn.theirs(now) in ("more", "aloud")
        if (self.rules.who == "person" and self.open_question is None and not self._down and not self._pace.pending
                and self._pace.quiet >= WAIT and self._turn.overdue(now)):
            self._emit({"type": "nudge", "which": "your-turn"})
            self._live.tell(prompts.YOUR_TURN)  # not an order: it is held back like anything else if they speak again
        return frame

    def _paced(self, now: float, frame: bytes, nod: bool = False) -> bytes:
        """What the callee gets to hear of it now. The model and the rules learn what they do not get to hear."""
        pace = self._pace
        spoken = pace.frame(frame, nod, self.rules.who == "voicemail")
        if pace.cut or pace.passed or pace.expired:
            said = self._lose(now, cut=pace.cut, reply=pace.passed)
            if not pace.passed:  # else its reply to them is on its way
                self._turn.interrupted(now, owed=not nods(said))
            if not nods(said):
                self._emit({"type": "nudge", "which": "their-floor", "text": said})
                self._live.tell((prompts.BROKEN if pace.cut else prompts.UNHEARD).format(said=said[-300:]), channel="thinking")
        return spoken

    def _lose(self, now: float, cut: bool = False, reply: bool = False) -> str:
        """The callee does not get to hear the words that are waiting, or if `cut`, the end of them. `reply`: except those that replace them."""
        heard, told = self._pace.heard, self.rules.disclosed
        said, numbers, kept = self._words.drop(now, heard, reply)
        self.rules.unsaid(numbers, not cut or self._disclosed_at > heard, not cut or self._goodbye_at > heard + HALF_A_GOODBYE)
        if not self.rules.disclosed and (told or AN_AI.search(said)):
            self._since_lost = kept
        if not nods(said):
            self._lost.append(said)
        return said

    def _record(self, heard: bytes, spoken: bytes) -> None:
        if self._recorder:
            try:
                self._recorder.write(heard, spoken)
            except OSError as e:
                self._recorder = None
                self._emit({"type": "error", "message": f"recording stopped: {e}"})

    async def _revive(self, first: str = "") -> bool:
        """Replace a session that was lost or did not take part, giving the new one what was said and added so far."""
        old = self._live
        self.transcript.flush()
        history, known = self.transcript.history(), len(self.transcript.segments)
        if self._notes:
            history.append({"type": "message", "role": "developer", "content": [{"type": "input_text", "text":
                            "What the owner added during the call, newest last. It wins over the notes above.\n- " + "\n- ".join(self._notes)}]})
        if self._lost:
            history.append({"type": "message", "role": "developer", "content": [{"type": "input_text", "text": prompts.LOST + "\n- " + "\n- ".join(self._lost[-10:])}]})
        began, attempt = time.monotonic(), 0
        while True:
            attempt += 1
            try:
                live = await self._open(history, REVIVE_WITHIN, home=attempt > 1 or not getattr(old, "home_dead", False))
                break
            except LiveError as e:
                log.warning("could not reconnect (%d): %s", attempt, e)
                # who picks up in the meantime has not waited since the loss
                waited = time.monotonic() - max(began, self.rules.answered or 0.0)
                if isinstance(e, Unreachable):  # both lines may be back in a moment
                    if waited > (PATIENCE_QUEUE if self.rules.answered is None or self.rules.who in (*MACHINES, "hold") else PATIENCE):
                        return False
                    await asyncio.sleep(0.5)
                elif attempt >= 2:
                    return False
        self._up_at = time.monotonic()
        log.info("reconnected after %.1f s%s", self._up_at - began, " through the gateway" if getattr(live, "detoured", False) else "")
        self._tools.clear()
        self.rules.session_replaced()
        spoken = any(s.side == "assistant" for s in self.transcript.segments)
        self.transcript.flush()
        if late := self.transcript.segments[known:]:  # said while the session was opened
            live.tell("Said on the line just now, after what you have read:\n" + "\n".join(f"{s.side}: {s.text}" for s in late), channel="thinking")
        self._up(live, [] if self.rules.connected is None else [EARLY if self.rules.answered is None else first or (prompts.RESUME if spoken else PICKED_UP)])
        self._closing.append(asyncio.create_task(self._close(old)))  # a dead connection can take long to close
        self._emit({"type": "status", "status": "connected"})
        return True

    # ---- events from the model ----

    def _on_event(self, d: dict, heard: bool = False) -> None:
        now, kind = time.monotonic(), d["type"]
        if kind == "error":
            log.warning("live error: %s", d["error"])
            if not getattr(self._live, "closing", False):  # at the end it complains about what was still on its way
                self._emit({"type": "error", "message": d["error"]["message"]})
        elif self.rules.connected is None:
            return  # whatever it says now, nobody hears it
        elif kind in ("session.input_transcript.delta", "session.output_transcript.delta"):
            callee = kind == "session.input_transcript.delta"
            if not callee and (self.rules.answered is None or self.handover == "talking"):
                return
            if not callee and not heard and not self.handover and self._turn.holds(d, now):
                return
            self._seq += 1
            self._deltas[d.get("event_id", "")] = self._seq
            if callee and d["delta"].strip():
                self.rules.callee_words(now, self._seq)
            self.transcript.add("callee" if callee else "assistant", d["delta"], d["start_ms"], now)
            if not callee:
                self._words.add(now, self._seq, d["delta"], self._pace.taken)
                if self._since_lost is not None:
                    self._since_lost += d["delta"]
            if callee and d["delta"].strip():
                self._pace.words()
                self._turn.callee_words(now, self._seq, d["delta"])
                self._callee_said[self._seq] = self.transcript.since("callee")
                self._callee_said.pop(self._seq - 200, None)
        elif kind == "decision.event":
            if d.get("source_event_type") == "session.output_transcript.delta" and not heard and not self.handover and self._turn.holds(d, now):
                return
            seq = self._deltas.get(d.get("source_event_id") or "")
            if seq is not None:
                self._judge(now, seq, d["event"]["decision"]["answers"])
        elif kind == "session.delegation.created":
            self.rules.delegation_started(now)
            if self.rules.who in MACHINES or self.rules.answered is None:  # cancels the spoken “let me check” that a delegation otherwise gets
                self._live.tell(prompts.MENU_SILENT, channel="thinking")
        elif kind == "response.event":
            self._on_backend(d.get("delegation_id") or "", d["event"])

    def _judge(self, now: float, seq: int, answers: list[dict]) -> None:
        # A question the model refuses to score has no value.
        a = {x.get("name"): x.get("choice", x.get("probability")) for x in answers}
        if a.keys() & {"who", "open", "wait", "over", "key", "stay", "wants"}:
            self.rules.looped = self.transcript.repeats("callee")
            before = self.rules.who
            wants = prompts.wish(a)
            said = self._callee_said.get(seq, "")  # by the time of the score, the assistant may speak again
            if wants is not None and only_acknowledges(said):
                wants = None  # “yes” or “I am waiting” is easily taken for a wish
            self.rules.judge_callee(now, seq, a.get("who"), a.get("open"), a.get("wait"), a.get("over"), a.get("key"), a.get("stay"), wants)
            more, aloud, waits = a.get("more"), a.get("aloud"), a.get("wait")
            if QUESTION.search(said):  # also in the middle of an explanation, or after “well, let me see”
                more, aloud = None, aloud if (aloud or 0) > 0.6 else None
            if said and nods(said):
                more = aloud = waits = None
            self._turn.judge(now, seq, more, aloud, waits)
            if self.rules.who != before:
                self._emit({"type": "who", "who": self.rules.who})
                if self.rules.who == "person":
                    self._prompt()  # their first words came before it was known that this is a person
        else:
            before, bye, disclosed = self.rules.disclosed, self.rules.goodbye, a.get("disclosed")
            if self._since_lost is not None:  # the score is about all that the model believes to have said
                if AN_AI.search(self._since_lost):
                    self._since_lost = None
                else:
                    disclosed = None
            self.rules.judge_assistant(now, seq, disclosed, a.get("goodbye"), a.get("checking"))
            if self.rules.disclosed and not before:
                self._disclosed_at = self._pace.taken
            if self.rules.goodbye and not bye:
                self._goodbye_at = self._pace.taken

    def _on_backend(self, delegation: str, event: dict) -> None:
        kind = event.get("type")
        if kind == "response.output_item.done" and event["item"].get("type") == "function_call":
            self._tools.setdefault(delegation, []).append(event["item"])
        elif kind in ("response.completed", "response.incomplete", "response.failed"):
            calls = self._tools.pop(delegation, [])
            if calls:
                self._live.tool_results([(c["call_id"], self._tool(c["name"], c["arguments"])) for c in calls])
                return
            self.rules.delegation_ended()
            if kind == "response.failed":
                log.warning("backend failed: %s", event.get("response", {}).get("error"))

    def _tool(self, name: str, arguments: str) -> dict:
        if self.handover == "talking" or self.handover and name != "press_keys":
            return {"status": "The owner is being put through or is on the line. There is nothing to do."}
        try:
            args = json.loads(arguments)
            if name == "ask_owner":
                return self._ask(str(args.get(prompts.question_key(self._me)) or args["question"]), [str(s) for s in args.get("suggestions") or []][:3], str(args.get("locked") or ""))
            if name == "press_keys":
                return self._press(str(args["digits"]))
            if name == "put_through":
                return self._put_through()
        except (ValueError, KeyError, TypeError) as e:
            return {"error": f"bad arguments: {e}"}
        return {"error": f"unknown tool {name}"}

    def _ask(self, question: str, suggestions: list[str], locked: str = "") -> dict:
        now = time.monotonic()
        if self._ready and self.open_question is None and difflib.SequenceMatcher(None, question, self._last_question, autojunk=False).ratio() > 0.6:
            self._pass_on()
            return {"status": "The owner has just answered this and the voice assistant is passing it on."}
        if self.open_question is not None:
            return {"status": f"Already waiting for the owner's answer to: {self._questions[self.open_question]}"}
        if now < self._away_until:
            return {"error": "The owner is not answering. Tell the callee that you will call back about it."}
        if self.rules.nobody_asks:
            return {"error": "Only a recording is playing; nobody waits for an answer. Whether to wait or to call again is settled without the owner. Do nothing."}
        self._asked += 1
        self.open_question = self._asked
        self._questions[self._asked] = self._last_question = question
        value = self._me.locked().get(locked)
        if value:
            self._on_file[self._asked], suggestions = (locked, value), [value]
        self.rules.question_asked(now)
        self._emit({"type": "question", "id": self._asked, "question": question, "suggestions": suggestions, "locked": locked if value else ""})
        return {"status": "The owner has been asked. The answer will arrive by itself. Stay quiet until then unless the callee speaks."}

    def _put_through(self) -> dict:
        if self.rules.answered is None or self.rules.who in MACHINES:
            return {"error": "no person is on the line"}
        if not self.rules.heard_since_back:
            return {"error": "The owner has just handed the call back, and the callee has said nothing since. The voice assistant goes on by itself; the owner is put on when the callee asks for them again."}
        if time.monotonic() - self._missed_at < MISSED_WAIT and not self.handover:
            return {"error": "The owner has just not come to the phone. Do not ring them again now: agree on when they will call, or take the matter further."}
        if self._missed >= MISSED_MAX or self.take_over("callee"):
            return {"error": "The owner cannot come to the phone now. Tell the callee that they will call back."}
        return {"status": "The owner's phone is ringing. Ask the callee to wait a moment if you have not done so, then stay quiet. How it went will arrive by itself."}

    def _press(self, digits: str) -> dict:
        now = time.monotonic()
        if self.rules.person_for(now) > PERSON_SURE:
            return {"error": "a person is on the line now, not a menu"}
        b = self._brief
        steps = [k for w in b.ways for k in w.keys.split() if k not in self._sent]
        if steps and digits not in steps:  # a transcript often has only the first digit of a code
            digits = self._pressed[0] if self._pressed[0].startswith(digits) else next((k for k in steps if k.startswith(digits)), digits)
        if self._pressed[0] == digits and now - self._pressed[1] < 8:
            return {"status": "already pressed; listen to what comes next"}
        known = re.sub(r"[^0-9\n]", "", "\n".join([*b.facts, *(q.answer for q in b.likely_questions), *self._me.told_freely(), *self._notes, *(w.how for w in b.ways)]))
        if len(digits) > 4 and digits.strip("*#") not in known:
            return {"error": "that is a long number the owner did not provide; ask the owner"}
        if not self.keys(digits, "assistant"):
            return {"error": "keys cannot be sent on this line"}
        self._pressed = digits, now
        self._sent.add(digits)
        self.rules.key_pressed()
        return {"status": f"pressed {digits}; listen to what comes next"}
