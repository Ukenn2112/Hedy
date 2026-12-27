"""What a call is for, what the assistant may say, and which numbers it may dial."""

from __future__ import annotations

import re

from pydantic import BaseModel, Field


class OwnerQuestion(BaseModel):
    question: str = Field(description="In the owner's language")
    why: str = Field(description="Why the call needs it, in the owner's language, a few words")
    suggestions: list[str] = Field(description="Up to 3 likely answers in the owner's language")
    required: bool = Field(description="True only if the call would fail without it")
    lasting: bool = Field(description="True if the answer is a lasting fact about the owner that other calls will need too, such as a name, "
                                      "an allergy or a preference. False if it is only about this call")


class LikelyQuestion(BaseModel):
    question: str = Field(description="What the callee may ask, in the owner's language")
    answer: str = Field(description="What to answer, from known facts only; empty if unknown")


class Way(BaseModel):
    how: str = Field(description="One way to get through, complete in itself: whom or which line it reaches, which keys lead there if they are known, "
                                 "and what to ask of whoever answers there. In the owner's language")
    keys: str = Field(default_factory=str, description="Only the keys of the phone menu that lead there, in order, a space between the steps, e.g. '1 240'; "
                                                       "empty if they are not known. Never a number of the owner's")
    calls: int = Field(description="How many calls in a row take this way before the next one is tried; 3 unless the owner said something else")


class Brief(BaseModel):
    callee: str = Field(description="Who is being called, as they are named in their own language")
    number: str = Field(description="Phone number, digits only; empty if unknown")
    number_source: str = Field(description="'owner', or the URL the number came from; empty if unknown")
    language: str = Field(description="Language to speak on the call, in English, e.g. 'Japanese'")
    owner_name: str = Field(description="How to name the owner to the callee, in the call language; empty if unknown")
    scene: str = Field(description="The situation and how to come across, one sentence in English: who the callee probably is, how busy "
                                   "they are, and the tone that fits, e.g. 'A small izakaya in its evening rush; friendly, brief, easygoing.'")
    objective: str = Field(description="What must be achieved, one short sentence, in the owner's language")
    ask: list[str] = Field(description="What the owner wants settled or wants to know, and nothing else; usually one item, a few words each")
    facts: list[str] = Field(description="Facts the assistant may tell the callee, a few words each")
    limits: list[str] = Field(description="What it must not agree to or reveal without asking the owner, and what the owner does not want said; a few words each, usually none")
    needs_ok: list[str] = Field(description="Labels of the locked items that this call will probably need, copied exactly; usually empty")
    background: list[str] = Field(description="Useful background from research, with the source")
    opening: str = Field(description="The first sentence after the callee's greeting, in the call language: who is "
                                     "calling for whom, that it is an AI assistant, and at once the request")
    owners_opening: bool = Field(default=False, description="True if the owner has said how to begin or how to put the matter, so that `opening` follows the owner's own words")
    voicemail: str = Field(description="A message of at most 2 sentences for an answering machine, in the call language")
    ways: list[Way] = Field(default_factory=list, description="Only if the owner wants one way tried first and another if that does not get through: "
                                                              "these ways, in order. Otherwise empty")
    owner_questions: list[OwnerQuestion]
    likely_questions: list[LikelyQuestion]


def this_way(ways: list[Way], call: int) -> list[Way]:
    """The one way that this call of a series (from 1) takes; the last one is kept to."""
    for way in ways[:-1]:
        if call <= max(way.calls, 1):
            return [way]
        call -= max(way.calls, 1)
    return ways[-1:]


def in_turn(ways: list[Way]) -> list[str]:
    """For the owner: which calls take which way."""
    out, first = [], 1
    for way in ways[:-1]:
        last = first + max(way.calls, 1) - 1
        out.append(f"[{first}–{last}] {way.how}" if last > first else f"[{first}] {way.how}")
        first = last + 1
    return out + [f"[{first}–] {way.how}" for way in ways[-1:]]


def check_number(raw: str) -> tuple[str, str]:
    """Return (number to dial, warning). Raises ValueError for anything but an ordinary number.

    Only known forms pass. Codes starting with *, # or 1 reach carrier services, some of which
    change call forwarding, and 00xx prefixes pick another carrier.
    """
    n = re.sub(r"[\s\-‐‑–—―ー−().（）]", "", raw.strip().translate(str.maketrans("０１２３４５６７８９＋", "0123456789+")))
    if n.startswith("+81"):
        n = "0" + n[3:].removeprefix("0")
    bare = re.sub(r"^(18[46])+(?=0)", "", n)  # caller ID off/on
    if re.fullmatch(r"\+[1-9][0-9]{7,14}|010[0-9]{8,17}", bare):
        return n, "international number: charged at international rates"
    if re.fullmatch(r"0[1-9][0-9]{8,9}", bare):
        if bare.startswith("0990"):
            raise ValueError(f"{bare} is a premium-rate number")
        if bare.startswith(("0570", "0180")):
            return n, "navi-dial number: charged per minute, not covered by flat-rate plans"
        return n, ""
    if re.fullmatch(r"[2-9][0-9]{2,4}", n) and n not in ("911", "999"):
        return n, ""  # another extension on the PBX
    if re.fullmatch(r"1[0-9]{2}", bare):
        raise ValueError(f"{bare} is an emergency or special service number; call it yourself")
    raise ValueError(f"not an ordinary phone number: {raw!r}")
