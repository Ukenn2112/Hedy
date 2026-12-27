"""When to nudge the model and when to hang up.

The live model converses; it cannot be relied on to end calls or to repeat a disclosure it was
interrupted in. These rules decide from how loud each side is, which words arrive, and the
Decisions triggers, which score the transcript in any language. Pure: the caller passes the time.

Transcript deltas are numbered in the order they arrive. Scores come back later and not always in
order, so each one carries the number of the words it judged.
"""

from __future__ import annotations

import math
from dataclasses import dataclass, field

HELLO_AFTER = 4.0
GREETED = 0.2  # a greeting is over when they are quiet for so long
PICK_UP, GREETING = 1.5, 0.8  # after an announcement or music, a silence and then so much speech: somebody may have picked up
GREETED_AGAIN, GUESSES = 3.0, 2  # each message of a queue looks like that, too
OPENING = 2.0  # who has heard so much of the assistant after picking up has heard its opening
DISCLOSE_AFTER, DISCLOSE_AGAIN, DISCLOSE_TRIES = 5.0, 12.0, 3
GOODBYE_QUIET = 2.5
OWNER_GRACE = 6.0  # what the owner just added may still have to be said, goodbye or not
LEAVE_MAX, LEAVE_QUIET = 12.0, 1.0  # so long after the owner has asked for the end, the first pause is the end
VOICEMAIL_QUIET, VOICEMAIL_MAX = 3.0, 75.0
QUIET_NUDGE, QUIET_END = 15.0, 45.0
LOOKUP_NUDGE, LOOKUP_END = 60.0, 240.0  # once they have asked us to wait, silence is normal
HOLD_SOUND = 8.0  # a pause in the hold music is shorter than this
GIVE_UP_WAIT = 10.0
HOLD_END = 600.0
HOLD_NUDGE = 240.0  # what sounds like hold music may also be a room where the phone was put down and forgotten
WISH_PAUSE, WISH_MAX = 0.4, 3.0  # the callee asks for the owner: their phone rings when the sentence is over
BACK_SETTLES = 8.0  # “the assistant is on the line again” is easily taken for “I will put them on”
WAIT_MAX = 1200.0  # menus and queues before the call is answered (0570 numbers) cost nothing
WAIT_WORDLESS = 60.0
RINGING_MAX, RINGING_AFTER_MENU = 70.0, 180.0  # only the ringback tone; whoever chose from a menu waits for busy staff
OVER_LOOP = 2.0  # it has begun again from the start, so nothing else follows
OVER_QUIET, OVER_MAX = 4.0, 25.0  # “call again later” is often repeated for a while; a way to go on waiting may still follow
KEY_AGAIN, KEY_TRIES = 3.0, 8  # choosing a key while the recording still speaks
PERSON_SURE = 6.0  # a recording that pauses is taken for a person for less than this
OVER = ("busy", "closed", "unreachable")
WORDLESS = 6.0  # sound without words for longer than this is noise, not speech
JUDGE_WAIT = 3.0
FORCE_DELEGATION, DELEGATION_TIMEOUT, DELEGATION_TRIES = 2.0, 15.0, 2
ANSWER_PAUSE, ANSWER_HOLD, ANSWER_MAX = 2.0, 4.0, 8.0  # nobody is back from checking the moment they said "one moment"
ANSWER_BREATH = 1.2  # what goes to the model while it speaks breaks its sentence off
MACHINES = ("menu", "voicemail", "hold", "announcement")
RECORDINGS = ("menu", "voicemail", "announcement")


@dataclass
class Rules:
    max_seconds: float
    connected: float | None = None  # somebody or something can be heard since then
    answered: float | None = None  # later than `connected` if a recording speaks before the answer
    who: str = ""
    disclosed: bool = False
    floor: bool = False  # the callee thinks aloud or explains: whatever was said before, the call is not over
    talked: bool = False  # with a person, for certain
    handing: bool = False  # the owner's phone rings, to put them through
    saying: bool = False  # the assistant has words that wait for their moment (see `pace.py`)
    asked_at: float | None = None  # a question has been with the owner since then

    _away: float = 0.0  # seconds that the owner had the line
    _answer_at: float | None = None  # the owner's answer is here since then, and not passed on yet
    _told_at: float = float("-inf")  # the owner's latest words went to the model
    leaving: float | None = None  # when the assistant was told that the owner wants the call to end

    _callee_loud: float = 0.0
    _callee_began: float | None = None  # their speech since the last long silence, until the assistant is told of its end
    _callee_words: float = 0.0
    _assistant_loud: float = 0.0
    _assistant_first: float | None = None
    _callee_seq: int = 0  # newest words, newest judged words, newest words that need a reply
    _callee_judged: int = 0
    _open_seq: int = 0
    _assistant_judged: int = 0
    _goodbye_seq: int = 0  # 0: no goodbye stands
    _disclosed_seq: int = 0
    _unsaid: list[range] = field(default_factory=list)  # words of the assistant that the callee never heard
    _who_at: float = 0.0
    _held: bool = False
    _voicemail_talk: float = 0.0
    _wish_at: float | None = None  # the callee has been asking for the owner since then
    _wish_after: int = 0  # words up to this one are about a time before
    _back_at: float = float("-inf")
    _with_owner: bool = False  # the owner is gone, but the callee cannot know it before the assistant speaks
    _back_seq: int = -1
    _checking_at: float | None = None
    _checking_done: bool = False  # the present “I will check” has been dealt with
    _menu_open: bool = False
    _key_ready: bool = False
    _key_asked: float = float("-inf")
    _key_tries: int = 0
    _keyed: bool = False
    looped: bool = False  # the recording says again what it has said before
    _stay: float = 0.0  # how sure it is that one may wait in line
    _queue: bool = False  # whether that was ever offered
    _over: str = ""  # a recording says that the call will not be put through
    _over_at: float = 0.0
    _voice: float = 0.0  # the latest sound other than the ringback tone
    _busy_until: float = 0.0
    _tries: int = 0
    _disclose_tries: int = 0
    _greeted_at: float = 0.0  # the assistant was told that it may be its turn to begin
    _greeted_seq: int = 0
    _guesses: int = 0
    _talk: float = 0.0  # seconds that the assistant has spoken since then
    _met: bool = False  # a person has been on the line
    _waits: bool = False  # their latest words were “one moment, please”
    _sent: dict[str, float] = field(default_factory=dict)

    # ---- the owner takes the line ----

    def hand_over(self) -> None:
        self.handing, self._checking_done, self._tries = True, True, 0
        self.wish_done()

    @property
    def heard_since_back(self) -> bool:
        """Has the callee said anything since the owner handed the call back, if they ever did?"""
        return self._callee_seq > self._back_seq

    def wish_done(self) -> None:
        self._wish_at, self._wish_after = None, self._callee_seq

    def not_handed_over(self, now: float) -> None:
        self.handing, self._goodbye_seq = False, 0
        self.wish_done()
        self._assistant_loud = max(self._assistant_loud, now)

    @property
    def goodbye(self) -> bool:
        return self._goodbye_seq > 0

    @property
    def assistant_loud(self) -> float:
        return self._assistant_loud

    def back(self, now: float, away: float, heard: bool = False) -> None:
        """The assistant is on the line again; the time that the owner talked does not count. `heard`: they did talk."""
        self.not_handed_over(now)
        self._with_owner = heard
        self.max_seconds += away
        self._away += away
        self._callee_loud = self._callee_words = now
        self._over, self._checking_at, self._back_at, self._back_seq = "", None, now, self._callee_seq
        for name in ("quiet", "give_up", "wrap_up", "hello"):
            self._sent.pop(name, None)

    # ---- what happens on the line ----

    def connect(self, now: float, answered: bool = True) -> None:
        self.answered = now if answered else None
        self.connected = self._voice = self._callee_loud = self._callee_words = self._assistant_loud = now

    def answer(self, now: float) -> None:
        """Picked up after a recording. Silence before it does not count, nor does what was said to nobody."""
        self.answered = self._callee_loud = self._callee_words = self._assistant_loud = now
        self._assistant_first, self.disclosed, self._disclose_tries, self._goodbye_seq = None, False, 0, 0
        self._callee_began, self._greeted_at, self._greeted_seq, self._guesses, self._met, self._waits = None, 0.0, self._callee_seq, 0, False, False
        self.who, self._who_at, self._over, self._key_ready, self._menu_open, self._held = "", now, "", False, False, False
        self._sent.clear()

    def heard_voice(self, now: float) -> None:
        self._voice = now

    def left(self, now: float) -> float:
        """Seconds until the call has to end. Waiting before the answer is not counted as talking."""
        if self.connected is None:
            return math.inf  # how long it may ring is not decided here
        return self.connected + WAIT_MAX + self._away - now if self.answered is None else self.answered + self.max_seconds - now

    def heard_callee(self, now: float, tone: bool = False) -> None:
        if now - self._callee_loud >= PICK_UP:
            self._callee_began = now if self.who in ("announcement", "hold") and not tone else None
        self._callee_loud = now

    def heard_assistant(self, now: float, seconds: float = 0.02) -> None:
        self._assistant_loud = now
        self._assistant_first = self._assistant_first or now
        self._with_owner = False
        self._talk += seconds
        if self.who == "voicemail":
            self._voicemail_talk += seconds
        elif self.person_for(now) > PERSON_SURE:
            self.talked = True

    def callee_words(self, now: float, seq: int) -> None:
        self._callee_words, self._callee_seq = now, seq
        self._sent.pop("quiet", None)
        self._sent.pop("give_up", None)
        if self.who == "menu":
            self._menu_open = True

    # ---- scores ----

    def judge_callee(self, now: float, seq: int, who: str | None, open_: float | None, wait: float | None = None,
                     over: str | None = None, key: float | None = None, stay: float | None = None, wants: float | None = None) -> None:
        if seq < self._callee_judged:
            return
        self._callee_judged = seq
        if who and who != self.who:
            opened = self._greeted_at and self._talk >= OPENING and self.who == "announcement"  # it was their greeting that sounded like one
            if who == "person" and not opened and (self.who in RECORDINGS or self.who == "hold" and not self._met):
                # Whoever picks up now has not heard the opening.
                self._assistant_first, self.disclosed, self._disclose_tries = None, False, 0
            self.who, self._who_at, self._voicemail_talk, self._tries = who, now, 0.0, 0
            self._menu_open, self._met = who == "menu", self._met or who == "person"
            self._held = self._held or who == "hold"
        if stay is not None:
            self._stay = stay
            self._queue = self._queue or stay > 0.4
        over = over if over in OVER and not (over == "busy" and self._stay > 0.4) else ""  # whoever may wait in line stays
        if over != self._over:
            self._over, self._over_at = over, now
        if key is not None:
            self._key_ready = key > 0.7
        if wait is not None and wait > 0.6:
            self._held = True
        elif wait is not None and wait < 0.3 and (open_ or 0) > 0.6 and self.who == "person":
            self._held = False  # they are back
        self._waits = (wait or 0) > 0.6
        if open_ is not None and open_ > 0.6:
            self._open_seq = seq
        if self.who != "person" or self.handing or wants is not None and wants < 0.3 and (self._wish_at is None or self._assistant_loud < self._wish_at):
            self._wish_at = None
        elif wants is not None and wants > 0.7 and seq > self._wish_after and not self._with_owner:
            self._wish_at = self._wish_at or now

    def judge_assistant(self, now: float, seq: int, disclosed: float | None, goodbye: float | None, checking: float | None) -> None:
        if seq < self._assistant_judged:
            return
        self._assistant_judged = seq
        if any(seq in numbers for numbers in self._unsaid):
            return
        if disclosed is not None and disclosed > 0.7 and self.who not in RECORDINGS and (self.who != "hold" or self._met):
            self._disclosed_seq = self._disclosed_seq if self.disclosed else seq
            self.disclosed = True
        if goodbye is not None:
            self._goodbye_seq = seq if goodbye > 0.8 else 0
        if checking is not None:
            if checking > 0.7 and now - self._back_at < BACK_SETTLES:
                pass
            elif checking > 0.7:
                self._checking_at = self._checking_at or now
            else:
                self._checking_at, self._checking_done, self._tries = None, False, 0

    def unsaid(self, numbers: range, disclosure: bool = True, goodbye: bool = True) -> None:
        """The callee has not heard these words of the assistant after all, or not what they said about it being an AI, or not the goodbye in them."""
        if disclosure and self._disclosed_seq in numbers:
            self.disclosed = False
        if goodbye and self._goodbye_seq in numbers:
            self._goodbye_seq = 0
        if disclosure and goodbye:
            self._unsaid.append(numbers)

    # ---- the backend and the owner ----

    def delegation_started(self, now: float) -> None:
        self._busy_until = now + DELEGATION_TIMEOUT

    def delegation_ended(self) -> None:
        self._busy_until = 0.0

    def person_for(self, now: float) -> float:
        """Seconds that a person has been on the line; a recording that pauses is often taken for one for a moment."""
        return now - max(self._who_at, self.answered) if self.who == "person" and self.answered is not None else 0.0

    def key_pressed(self) -> None:
        self._menu_open, self._key_ready, self._key_tries, self._keyed = False, False, 0, True

    @property
    def given_up(self) -> str:
        """Why the call will not be put through, if a recording has said so."""
        return self._over

    @property
    def nobody_asks(self) -> bool:
        """A recording is all there is, and not one that a menu's entry could be needed for."""
        return self.answered is None and (bool(self._over) or self.who in ("hold", "announcement"))

    def question_asked(self, now: float) -> None:
        self.asked_at, self._answer_at, self._checking_done, self._tries = now, None, True, 0

    def question_closed(self) -> None:
        self.asked_at, self._answer_at, self._checking_done = None, None, True

    def leave(self, now: float) -> None:
        """The assistant was told to end the call. Asking again does not give it more time."""
        self.leaving = now if self.leaving is None else self.leaving

    def owner_told(self, now: float) -> None:
        self._told_at = now

    def answer_arrived(self, now: float) -> None:
        self._answer_at = now

    def answer_due(self, now: float) -> bool:
        """May the owner's answer be passed on? Not into “one moment, please” or the reply to it."""
        if self._answer_at is None:
            return False
        waited = now - max(self._answer_at, self._checking_at or 0)  # “I will check” can come late
        if self.asked_at is None or waited >= 2 * ANSWER_MAX or waited >= ANSWER_MAX and now - self._assistant_loud >= ANSWER_BREATH:
            return True
        waiting = self._assistant_loud > self.asked_at or now - self.asked_at >= ANSWER_HOLD
        return waiting and self._quiet(now) >= ANSWER_PAUSE

    def session_replaced(self) -> None:
        self._busy_until, self._tries, self._disclose_tries = 0.0, 0, 0
        self._sent.pop("disclose", None)

    # ---- decisions ----

    def _once(self, name: str, now: float) -> bool:
        if name in self._sent:
            return False
        self._sent[name] = now
        return True

    def _delegate(self, now: float, why: str) -> tuple[str, str]:
        self._tries += 1
        self._busy_until = now + DELEGATION_TIMEOUT
        return "delegate", why

    def _quiet(self, now: float) -> float:
        if self.saying:
            return 0.0
        sound = now - max(self._callee_loud, self._callee_words, self._assistant_loud)
        words = now - max(self._callee_words, self._assistant_loud)
        return max(sound, words - WORDLESS)

    def tick(self, now: float) -> tuple[str, str] | None:
        """Return ('hangup', reason), ('nudge', which), ('delegate', why), ('put_through', '') or None."""
        if self.connected is None:
            return None
        quiet, left = self._quiet(now), self.left(now)
        if left <= 0 and not self.handing:
            return "hangup", "time-limit"
        unjudged = self._callee_seq > self._callee_judged and now - self._callee_words < JUDGE_WAIT
        if self._over and (self.answered is None or self.who in RECORDINGS) and not unjudged and (
                quiet >= OVER_QUIET or now - self._over_at >= OVER_MAX or self.looped and not self._queue and self.who != "hold" and now - self._over_at >= OVER_LOOP):
            return "hangup", self._over
        if self.handing and self.answered is not None and self.who not in MACHINES:  # whatever it says now is no goodbye
            if quiet < QUIET_NUDGE:
                return None
            self._assistant_loud = now
            return "nudge", "waiting"
        if self._wish_at is not None and self.answered is not None and not unjudged and (now - max(self._callee_loud, self._callee_words) >= WISH_PAUSE or now - self._wish_at >= WISH_MAX):
            self.wish_done()
            return "put_through", ""
        if self.answered is None and now - max(self._voice, self._callee_words) >= (RINGING_AFTER_MENU if self._keyed else RINGING_MAX):
            return "hangup", "no-answer"
        if self.answered is None and not self._callee_seq:  # so far only music in place of the ringback tone
            return ("hangup", "no-answer") if now - self.connected >= WAIT_WORDLESS else None
        if self._goodbye_seq > self._open_seq and not (self.floor and self._callee_seq > self._goodbye_seq) and quiet >= GOODBYE_QUIET and not unjudged and now - self._told_at >= OWNER_GRACE:
            return "hangup", "voicemail" if self.who == "voicemail" else "silence" if "give_up" in self._sent else "finished"
        if self.leaving is not None and now - self.leaving >= LEAVE_MAX and (quiet >= LEAVE_QUIET and not self.floor or now - self.leaving >= 2 * LEAVE_MAX):
            return "hangup", "finished"
        if self.who == "voicemail" and (self._voicemail_talk >= 2 and quiet >= VOICEMAIL_QUIET or now - self._who_at >= VOICEMAIL_MAX):
            return "hangup", "voicemail"
        if self.answered is not None and left <= (60 if self.asked_at is None else 30) and self.max_seconds > 120 and self._once("wrap_up", now):
            return "nudge", "wrap_up"
        if self._assistant_first is None and self.answered is not None and not self.saying and self._back_seq < 0 and now - self._callee_loud >= GREETED:
            # Who it was is known half a second later, which is long on the phone: where somebody is due, the model is to judge that by what it hears.
            greeting = (self.who in ("announcement", "hold") and self._guesses < GUESSES
                        and self._callee_began is not None and self._callee_loud - self._callee_began >= GREETING)
            person = (self.who == "person" and not self._waits and not unjudged and self._callee_judged > self._greeted_seq
                      and (not self._greeted_at or now - self._greeted_at >= GREETED_AGAIN and self._callee_loud > self._greeted_at))
            if greeting or person:
                self._callee_began, self._greeted_at, self._greeted_seq, self._talk = None, now, self._callee_seq, 0.0
                self._guesses += not person
                return "nudge", "greeted"
        if (not self._callee_seq and self._assistant_first is None and not self.saying and now - self.answered >= HELLO_AFTER
                and (now - self._callee_loud >= 1.5 or now - self.answered >= 2 * HELLO_AFTER) and self._once("hello", now)):
            return "nudge", "hello"
        if (not self.disclosed and self._callee_seq and self.who not in MACHINES and self._assistant_first
                and now - self._assistant_first >= DISCLOSE_AFTER and quiet >= 1.0 and self._disclose_tries < DISCLOSE_TRIES
                and now - self._sent.get("disclose", -DISCLOSE_AGAIN) >= DISCLOSE_AGAIN):
            self._sent["disclose"] = now
            self._disclose_tries += 1
            return "nudge", "disclose"
        if self.asked_at is not None:
            if quiet >= QUIET_NUDGE and self.who != "hold" and self.answered is not None and self._answer_at is None:
                self._assistant_loud = now  # so the next one is a full interval away
                return "nudge", "waiting"
            return None
        if self._checking_at and not self._checking_done and now >= self._busy_until and now - self._checking_at >= FORCE_DELEGATION:
            if self._tries < DELEGATION_TRIES:
                return self._delegate(now, "checking")
            self._checking_done = True
            return "nudge", "cannot_ask"
        if (self._key_ready and (self.who in MACHINES or self.answered is None) and now >= self._busy_until
                and now - self._key_asked >= KEY_AGAIN and self._key_tries < KEY_TRIES):
            self._key_ready, self._key_asked, self._busy_until = False, now, now + DELEGATION_TIMEOUT
            self._key_tries += 1
            return "delegate", "menu"
        if (self._menu_open and self.who == "menu" and now >= self._busy_until and self._tries < DELEGATION_TRIES
                and now - max(self._callee_loud, self._callee_words) >= FORCE_DELEGATION):
            return self._delegate(now, "menu")
        if self.answered is None:
            return None  # a queue may play music for long; WAIT_MAX and RINGING_MAX end it
        if self.who == "hold" or self._held and now - self._callee_loud < HOLD_SOUND and quiet >= WORDLESS:  # they asked us to wait, and it plays music
            if quiet >= HOLD_END or now - self._callee_words >= HOLD_END and self.who != "hold":
                return "hangup", "silence"
            if self.who != "hold" and quiet >= HOLD_NUDGE:
                self._assistant_loud = now  # so the next one is a full interval away
                return "nudge", "quiet"
            return None
        if "give_up" in self._sent:
            return ("hangup", "silence") if now - self._sent["give_up"] >= GIVE_UP_WAIT and quiet >= GOODBYE_QUIET else None
        nudge_at, end_at = (LOOKUP_NUDGE, LOOKUP_END) if self._held else (QUIET_NUDGE, QUIET_END)
        if quiet >= end_at:
            if self.who in RECORDINGS:
                return "hangup", "silence"
            self._sent["give_up"] = now
            return "nudge", "give_up"
        if quiet >= nudge_at and self.who not in MACHINES and self._once("quiet", now):
            return "nudge", "quiet"
        return None
