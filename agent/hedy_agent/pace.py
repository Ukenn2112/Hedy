"""How the assistant's words are placed between the callee's.

The live model hears that somebody speaks, but its own sentences come out in one piece and faster than they are heard, so
on the phone it talks into the other's はい, starts in their pauses for breath, and goes on over a refusal. This is the last
stop before the line: it leaves a beat after each piece for their yes, does not begin or go on while they speak, gives way
if both begin, and drops the rest once they have taken the floor.

What `turn.py` decides, whether a reply is wanted at all, comes before it. Pure, and counted in frames of 20 ms.
"""

from __future__ import annotations

from collections import deque
from dataclasses import dataclass

from .audio import SILENCE, level

# the callee
SPEECH, OVER_NOISE = 250, 3  # mean amplitude of their voice, and how far it stands out from the room behind it
ECHO, ECHO_WITHIN = 0.05, 25  # what comes back of the assistant's own voice is fainter than this, and no later
ONSET, GAP_WITHIN = 3, 6  # a click is shorter; a gap between two syllables, too
FLOOR, BREATH = 42, 25  # more than a yes: the floor is theirs. A pause within it is shorter than this
WORDLESS, HUSH = 150, 100  # so much sound without a word is noise, until there is a word or real silence
PATIENCE = 400  # words that have waited for so long go out, if what is in their way has no words either,
TALKED_PAST = 500  # and are out of date if it has
# the assistant
LOUD = 100
FIRST, WAIT, STALE_WAIT = 30, 50, 100  # quiet before its first words, before an answer, before one that they have talked past
PIECE, GAP, BEAT, AFTER = 60, 7, 26, 13  # after so much speech and such a pause, a beat; it goes on so soon after their yes
CLASH, CLASH_WITHIN, CLASH_AGAIN = 10, 50, 20  # both begin: their run of speech, and how far the assistant may have come, or after a beat
PAUSE, TAIL, REPLY_GAP = 15, 20, 35  # silence between two utterances of the model; how much of it is kept; before a reply to something new
NOD_AFTER = 15
MESSAGE_TRIES = 3
REFUSED = 2  # so many times in a row there was no gap for its words: whoever that is, they do not leave one
SENTENCE, REPLY_WORDS = 0.5, 1.2  # seconds without a new word between two sentences; how early the words of a reply can be here
LATE, LETTER = 25, 8  # frames: how long after its words a sound can come, and how long a letter of them takes at most


class Pace:
    def __init__(self) -> None:
        # frames: since they spoke, of their present sound, of their present turn
        self._quiet, self._run, self._said = 999, 0, 0
        self._row, self._hush, self._noise = 0, 999, 0.0  # loud frames in a row, frames since any sound, the level of the room
        self._wordless, self._since_words, self._deaf = 0, 999, False
        self._own: deque[float] = deque([0.0], maxlen=ECHO_WITHIN)
        self._opening, self._spoken = True, 0  # until they have answered its first words
        self._out: deque[bytes] = deque()
        self._taken = self._waiting = 0  # frames of speech: those that were heard or wait, and those that wait
        self._refused = 0
        self.clear()

    def clear(self) -> None:
        self._discard()
        self._since = 999  # frames since the model's last sound
        self._skip = self._told = False  # the rest of its utterance is dropped; that was reported
        self._nod: bool | None = None
        self._kept: list[bytes] = []  # a yes that was not let through
        # Just now, words were dropped: the rest of what it was saying, what its reply replaces, or what has waited for too long.
        self.cut = self.passed = self.expired = False
        self._waited = self._repeats = 0
        self._idle()

    def _idle(self) -> None:
        self._state = "idle"  # or "talk", or "beat" between two pieces
        self._turn: list[bytes] = []  # what was heard of this turn, in case it has to be said again
        self._from = 0  # where in it the present piece begins
        self._piece = self._still = self._beat = 0
        self._answered = False

    def _discard(self) -> int:
        lost = self._waiting
        self._out.clear()
        self._taken, self._waiting = self._taken - lost, 0
        self.stale = False  # they have talked past what waits
        return lost

    @property
    def pending(self) -> bool:
        """Are there words that the callee has still to hear?"""
        return self._waiting > 0

    @property
    def skipping(self) -> bool:
        return self._skip

    @property
    def quiet(self) -> int:
        return self._quiet

    @property
    def taken(self) -> int:
        """How much speech the model has given so far, without what was dropped."""
        return self._taken

    @property
    def heard(self) -> int:
        """How much of that the callee has heard."""
        return self._taken - self._waiting

    # ---- the callee ----

    def hear(self, frame: bytes, raw: bytes | None = None) -> None:
        """`raw`: the same before a faint voice was amplified."""
        now = level(frame)
        self._noise = min(now, self._noise * 1.01 + 0.1)  # the quietest of the last seconds
        loud = now >= max(SPEECH, OVER_NOISE * self._noise) and (now if raw is None else level(raw)) >= ECHO * max(self._own)
        self._row = self._row + 1 if loud else 0
        self._hush = 0 if loud else self._hush + 1
        self._since_words += 1
        speaks = loud and (self._row >= ONSET or self._quiet < GAP_WITHIN)
        if self._hush >= HUSH:
            self._wordless, self._deaf, self._refused = 0, False, 0
        self._wordless += speaks
        if self._wordless >= WORDLESS or self._waited >= PATIENCE and self._since_words >= HUSH:
            self._deaf = True
        speaks = speaks and not self._deaf
        self._quiet = 0 if speaks else self._quiet + 1
        self._run = self._run + 1 if speaks else self._run if self._quiet < GAP_WITHIN else 0
        self._said = self._said + 1 if speaks else self._said if self._quiet < BREATH else 0
        if self._said >= FLOOR and self._spoken >= PIECE:
            self._opening = False

    def words(self) -> None:
        """What is heard has words: it is somebody who speaks."""
        self._wordless, self._since_words, self._deaf = 0, 0, False

    # ---- the assistant ----

    def frame(self, frame: bytes, nod: bool = False, message: bool = False) -> bytes:
        """Takes the model's next 20 ms, and returns what the callee gets to hear now. `message`: a machine records it."""
        self.cut = self.passed = self.expired = False
        if nod and not self._out and self._state == "idle":  # a short はい between two of their sentences: now or not at all
            self._nod = self._quiet >= NOD_AFTER if self._nod is None else self._nod
            spoken = frame if self._nod else None
            if not self._nod:
                self._kept.append(frame)
        else:
            if any(level(f) >= LOUD for f in self._kept[-PAUSE:]):  # it goes on, and was the beginning of a reply
                for f in self._kept:
                    self._take(f)
            self._nod, self._kept = None, []
            self._take(frame)
            spoken = self._next(message)
        self._waited = self._waited + 1 if self._out and spoken is None else 0
        spoken = SILENCE if spoken is None else spoken
        now = level(spoken)
        self._own.append(now)
        self._spoken += now >= LOUD
        return spoken

    def _take(self, frame: bytes) -> None:
        loud = level(frame) >= LOUD
        if self._since >= PAUSE:
            self._skip = False
        if loud and self.stale and self._since >= REPLY_GAP:  # it has heard them meanwhile, and this is its reply
            self.passed, self._waited = self._discard() > 0, 0
        if loud and self._skip and not self._told:
            self.cut = self._told = True
        self._since = 0 if loud else self._since + 1
        if not self._skip and self._since < TAIL and (loud or self._out or self._state != "idle"):
            self._out.append(frame)
            self._taken, self._waiting = self._taken + loud, self._waiting + loud

    def _next(self, message: bool) -> bytes | None:
        insists = self._refused >= REFUSED
        speaking = self._quiet == 0 and not insists
        if speaking and self._said >= FLOOR and self._state != "idle" and (not message or self._repeats < MESSAGE_TRIES):
            if message:  # that was the beep, or the rest of the greeting before it: from the beginning
                self._again(0)
                self._idle()
            else:
                self.cut = self._told = self._discard() > 0
                self._skip, self._repeats = self._since < PAUSE, 0
                self._idle()
            return None
        if self._state == "idle":
            if not self._out:
                self._repeats = 0
                return None
            self.stale = self.stale or speaking and self._said >= FLOOR and not message
            if self.stale and self._waited >= TALKED_PAST and not insists:
                self.expired = self._discard() > 0
                self._refused += self.expired
                self._skip = self._told = self._since < PAUSE
                return None
            if self._quiet < (NOD_AFTER if insists else STALE_WAIT if self.stale else FIRST if self._opening else WAIT):
                if not insists or self._waited < PATIENCE:
                    return None
            self._idle()
            self._state, self.stale = "talk", False
        if self._state == "beat":
            self._beat += 1
            self._answered = self._answered or speaking
            if self._quiet < AFTER if self._answered else self._beat < BEAT:
                return None
            while self._out and level(self._out[0]) < LOUD:
                self._out.popleft()
            self._state, self._piece, self._still, self._from = "talk", 0, 0, len(self._turn)
        if not self._out:
            self._still += 1
            if self._still >= BREATH:
                self._idle()
                self._repeats = self._repeats if message else 0
            return None
        if (self._run >= CLASH and self._quiet < 3 and not self._repeats and not insists  # each piece is begun twice at most
                and len(self._turn) - self._from < (CLASH_AGAIN if self._from else CLASH_WITHIN)):
            self._again(self._from)
            if self._from:
                self._rest(answered=True)
            else:
                self._idle()
            return None
        if self._still >= 3 and self._piece and self._quiet < 3 and not insists:  # their yes comes in its pause
            self._repeats = self._repeats if message else 0
            self._rest(answered=True)
            return None
        frame = self._out.popleft()
        self._turn.append(frame)
        if level(frame) >= LOUD:
            self._waiting -= 1
            self._piece, self._still = self._piece + 1, 0
        else:
            self._still += 1
            if self._still >= GAP and self._piece >= PIECE:
                self._repeats = self._repeats if message else 0
                self._rest(answered=False)
        return frame

    def _again(self, start: int) -> None:
        """What was heard since then is to be said once more."""
        self._out.extendleft(reversed(self._turn[start:]))
        self._waiting += sum(level(f) >= LOUD for f in self._turn[start:])
        del self._turn[start:]
        self._repeats += 1

    def _rest(self, answered: bool) -> None:
        self._state, self._beat, self._answered = "beat", self._still, answered


class Words:
    """What the assistant has said, sentence by sentence, as long as the callee may not have heard it."""

    def __init__(self) -> None:
        self._said: list[Sentence] = []
        self._at, self._seq, self._until = float("-inf"), 0, 0

    def add(self, now: float, seq: int, text: str, taken: int) -> None:
        """`taken`: see `Pace.taken`. The words and their sound do not come at quite the same time."""
        if not self._said or now - self._at >= SENTENCE:
            if self._said:
                self._said[-1].end = min(taken, self._until)
            self._said.append(Sentence(now, seq))
        self._said[-1].text += text
        self._at, self._seq, self._until = now, seq, taken + LATE + LETTER * len(text)

    def drop(self, now: float, heard: int, reply: bool = False) -> tuple[str, range, str]:
        """What the callee has not heard to its end, and the numbers of these words.
        `reply`: other words are on their way instead, and the third is what is known of them."""
        kept = self._said[-1:] if reply and self._said and now - self._said[-1].began <= REPLY_WORDS else []
        lost = [s for s in self._said[:len(self._said) - len(kept)] if s.end > heard]
        self._said = kept
        numbers = range(lost[0].seq, kept[0].seq if kept else self._seq + 1) if lost else range(0)
        return "".join(s.text for s in lost), numbers, "".join(s.text for s in kept)


@dataclass
class Sentence:
    began: float
    seq: int  # the number of its first words
    text: str = ""
    end: float = float("inf")  # how much of the model's speech there is up to here, once the next sentence has begun
