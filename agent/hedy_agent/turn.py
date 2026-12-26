"""Whose turn it is to speak.

The live model decides by itself when to speak, and now and then it replies to words that need no reply: one step of an
explanation, or a thought spoken aloud. The Decisions triggers score everything the callee says, and faster than the
model begins to speak. While the callee still has the floor, what it begins to say is held back: it is dropped if they
go on, and let through if they turn out to be done. A short yes may pass, except into a thought.

Pure: the caller passes the time, and the numbers that the transcript deltas have in `Rules`.
"""

from __future__ import annotations

import re

from .audio import SILENCE
from .live import Playback

MORE, ALOUD, WAIT = 0.5, 0.3, 0.5  # from 100 lines in three languages: none that needs a reply comes near
HOLD = {"more": 2.5, "aloud": 6.0, "wait": 10.0}  # seconds after their last word; whoever is silent for longer is done
JUDGE_WAIT = 1.0  # a score that is not here by then is not coming
PAUSE = 15  # frames of 20 ms between two utterances
BREATH, CUT = 3, 0.5  # after a yes, what follows in one breath is cut off in the next gap, or after so many seconds
SOUNDLESS = 1.2  # an utterance's words come up to half a second before or after its sound
LATE = 0.5  # their last words are often written down after the model has begun
NOD_GAP = 1.2  # whoever reads out a number in groups waits for a yes after each
SETTLED = 0.4  # they went on, and seem to be done: their next word may be on its way
BACKLOG = 10  # frames
OVERDUE = 3.0  # what the model said was dropped, and now they wait for it
STALE = 20  # letters: whoever has said so much since then does not wait for that reply any more
SWITCH = 0.5  # an ordered sentence can follow the old one closely
ORDERED = 10.0  # what the application has asked the model to say is not held back
NODS = sorted("""はい ええ うん お願いします お願いいたします 承知しました 承知いたしました 承知です わかりました 分かりました かしこまりました ありがとうございます
大丈夫です そうですか そうですね そうなんですね なるほど お待ちしています お待ちしております お待ちします 待ちます
yes yeah yep okay ok sure ofcourse thankyou thanks thatsfine noproblem takeyourtime mmhmm mhm uhhuh isee gotit alright right
好的 好 嗯 是的 是 对 谢谢 没问题 明白了 明白 네 예 알겠습니다 감사합니다""".split(), key=len, reverse=True)


# What somebody says into a silence, or as the other begins to speak at last: no reason for them to stop.
CALLS = sorted([*NODS, "もしもし", "ああ", "あっ", "あ", "oh", "hello", "喂", "哦", "啊", "여보세요"], key=len, reverse=True)


def nods(text: str, whole: bool = False, words: list[str] = NODS) -> bool:
    """Is this no more than a yes or a thank you, as far as it goes? It may break off in the middle of a word, unless `whole`."""
    rest = re.sub(r"[\W_]+", "", text).lower()
    while rest:
        if not whole and any(w.startswith(rest) for w in words):
            return True
        word = next((w for w in words if rest.startswith(w)), None)
        if word is None:
            return False
        rest = rest[len(word):]
    return True


def letters(text: str) -> float:
    """Its length in Japanese or Chinese letters; a Latin one says less."""
    return sum(1 if ord(c) > 0x2e80 else 0.4 for c in text if c.isalnum())


class Turn:
    def __init__(self) -> None:
        self._seq = self._judged = self._answered = 0  # their newest words, the newest judged, the newest replied to
        self._words_at = self._nod_at = self._ordered = float("-inf")
        self._why = ""
        # The model's present utterance. It begins with its first word or its first sound, whichever is here first.
        self._state = ""  # "" if it is heard or there is none, "held", "nod" while a short yes passes, "skip" once dropped
        self._open = self._sounded = False
        self._since = self._cut = float("-inf")
        self._said = ""
        self._quiet = 0  # frames without sound at its end
        self._scanned = 0  # frames of what is held back that were looked at
        self._clear = False  # what waits to be played was dropped
        self._gap, self._soundless = PAUSE, SOUNDLESS  # when the rest of what was dropped is over
        self._theirs_since = ""  # what they have said since the model's utterance began, or was let through
        self._late = self._stop = self._bye = self._owed = False
        self._short = float("-inf")  # when the rest of what was dropped was taken to be over after a mere breath
        self._tail = False  # perhaps still that rest
        self._events: list[dict] = []  # about the words that are held back
        self._out: list[dict] = []
        self._active = self._backlog = False
        self.unheard = ""  # what the model believes to have said
        self.stopped = False  # a sentence that was let through was stopped after all

    # ---- the callee ----

    def callee_words(self, now: float, seq: int, text: str) -> None:
        self._seq, self._words_at = seq, now
        self._theirs_since += text
        if not nods(self._theirs_since):
            if self._state == "held":
                self._late = now - self._since >= LATE  # their score tells whether they go on or are done
                if self._late and not self._bye and letters(self._theirs_since) >= STALE:
                    self._drop(now)
            elif self._backlog and not nods(self._theirs_since, words=CALLS):
                self._stop = True

    def judge(self, now: float, seq: int, more: float | None, aloud: float | None, wait: float | None) -> None:
        if seq >= self._judged:
            self._judged = seq
            self._why = "wait" if (wait or 0) > WAIT else "aloud" if (aloud or 0) > ALOUD else "more" if (more or 0) > MORE else ""
            if self._state == "held" and self._late and self._why and seq == self._seq:
                self._drop(now)

    @property
    def holding(self) -> bool:
        return self._state == "held"

    @property
    def nodding(self) -> bool:
        return self._state == "nod"

    def interrupted(self, now: float, owed: bool) -> None:
        """They have taken the floor in the middle of its words (see `pace.py`), and the rest is not heard."""
        if self._open and self._state == "":
            self._drop(now, tell=False)
        self._owed = self._owed or owed

    def overdue(self, now: float) -> bool:
        """They are done and wait, and the model believes that it has replied. A long pause within an explanation is not the end of it."""
        if not self._owed or self._open or self._why or now - max(self._words_at, self._ordered) < OVERDUE:
            return False
        self._owed = False
        return True

    def theirs(self, now: float) -> str:
        """Why the callee still has the floor, or nothing."""
        quiet = now - self._words_at
        return "" if not self._why or quiet >= HOLD[self._why] or self._seq > self._judged and quiet >= JUDGE_WAIT else self._why

    # ---- the assistant ----

    def order(self, now: float) -> None:
        """The application tells the model to speak. What it was about to say is out of date."""
        self._ordered = now
        if self._state == "held":
            self._drop(now)
        if self._state == "skip":
            self._gap, self._soundless = BREATH, SWITCH

    def reset(self, play: Playback) -> None:
        """Another session, or somebody else speaks for the assistant."""
        if self._state in ("held", "skip"):
            play.clear()
        self._events.clear()
        self._clear, self._stop, self._backlog, self._owed, self.stopped, self.unheard = False, False, False, False, False, ""
        self._end()

    def holds(self, event: dict, now: float) -> bool:
        """Takes the event if it is about words that nobody hears, for now or at all."""
        text = event.get("delta")
        if text is None or self._state == "skip":  # a score, or the rest of what was dropped
            if self._state == "held" or self._cut > 0:
                self._events.append(event)
                self._bye = self._bye or any(a.get("name") == "goodbye" and (a.get("probability") or 0) > 0.8 for a in event.get("event", {}).get("decision", {}).get("answers", []))
                return True
            return self._state == "skip"
        if not self._open and any(c.isalnum() for c in text):
            self._begin(now)
        self._said += text
        if self._state == "held" or self._cut > 0:
            self._events.append(event)
            return True
        if not nods(self._said):
            if self._state == "nod" and now - self._ordered >= ORDERED and self.theirs(now):
                self._cut = now + CUT
                self._events.append(event)
                return True
            self._heard()
            if self._state == "nod":
                self._state = ""  # it began with a yes, and is a reply
        elif not self._why:
            self._owed = False  # “understood, thank you” is a reply, too
        return False

    def released(self) -> list[dict]:
        """The events of words that are heard after all."""
        out, self._out = self._out, []
        return out

    def frame(self, now: float, play: Playback, active: bool) -> bytes:
        """The next 20 ms of the assistant's voice, or silence while it is not its turn."""
        self._active = active
        self._backlog = self._backlog and play.depth > BACKLOG
        if self._stop:  # a sentence that was let through late, and they speak again: the model has stopped, what is left of it must too
            self._stop = False
            if self._backlog:
                self._backlog = False
                self.stopped = True
                self._drop(now)
        if self._clear:
            self._clear = False
            play.clear()
        if self._state == "skip":
            self._count(play.get(trim=False))
            if self._over(now):
                if self._sounded and self._gap < PAUSE:
                    self._short = now
                self._end()
            return SILENCE
        if not self._open and play.loud():
            self._begin(now)
        if self._state == "held":
            while self._scanned < play.depth:
                self._count(play.at(self._scanned))
                self._scanned += 1
            why, nod = self.theirs(now) if active else "", bool(self._said) and nods(self._said)
            if self._late and self._seq > self._judged and now - self._words_at < JUDGE_WAIT:
                return SILENCE
            if why == "wait" and self._bye:
                why = ""  # “we will call you back, please wait”: the end of the call
            if nod and why and why != "aloud" and nods(self._said, whole=True) and now - self._nod_at >= NOD_GAP:
                self._state, self._nod_at = "nod", now
                self._pass()
            elif nod and self._over(now):  # a yes that nobody needs
                self._drop(now, tell=False)
            elif not self._sounded and self._over(now) or not why and self._waited(now):
                self._drop(now)
            elif not why and not (self._late and now - self._words_at < SETTLED):
                self._state, self._backlog = "", True
                self._heard()
                self._pass()
            if self._clear or self._state in ("held", "skip"):
                return SILENCE
        frame = play.get(trim=self._state != "nod")
        self._count(frame)
        if self._cut > 0 and (self._sounded and (self._quiet >= BREATH or now >= self._cut) or self._over(now)):
            self._state, self._cut, self._since, self._sounded = "held", float("-inf"), now, False
            self._quiet = self._scanned = 0
        elif self._open and self._over(now):
            self._end()
        return frame

    def _begin(self, now: float) -> None:
        self._open, self._sounded, self._since, self._said, self._quiet, self._scanned = True, False, now, "", 0, 0
        self._gap, self._soundless, self._theirs_since, self._late, self._bye = PAUSE, SOUNDLESS, "", False, False
        self._tail = now - self._short < (PAUSE - BREATH) * 0.02
        if self._active and self._seq > self._answered and now - self._ordered >= ORDERED and self.theirs(now):
            self._state = "held"

    def _over(self, now: float) -> bool:
        return self._quiet >= self._gap if self._sounded else now - self._since >= self._soundless

    def _end(self) -> None:
        self._state, self._open, self._sounded, self._said, self._cut = "", False, False, "", float("-inf")

    def _heard(self) -> None:
        self._answered, self._owed = self._seq, False
        if not self._tail:
            self._ordered = float("-inf")

    def _waited(self, now: float) -> bool:
        """They have asked to wait and are not back: whatever the model has said is not for now."""
        return self._why == "wait" and self._seq == self._judged and now - self._words_at >= HOLD["wait"]

    def _count(self, frame: bytes) -> None:
        if Playback.is_loud(frame):
            self._sounded, self._quiet = True, 0
        else:
            self._quiet += 1

    def _pass(self) -> None:
        """What was held back is heard from here on: its sound counts anew."""
        self._out += self._events
        self._events, self._sounded, self._quiet, self._theirs_since = [], False, 0, ""

    def _drop(self, now: float, tell: bool = True) -> None:
        if tell and not nods(self._said):
            self.unheard, self._owed = self._said.strip(), True
        self._events.clear()
        self._clear, self._state = True, "skip"
        if self._over(now):
            self._end()
        elif not self._sounded:
            self._since = now
