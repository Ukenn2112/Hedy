"""What the assistant remembers about its owner, and what it may do with it.

An item is either free to tell a callee who asks, or needs the owner's OK on every call. Of the
second kind the models only ever see the label; the value is added here, in code, after the OK.
"""

from __future__ import annotations

import json
import re
import unicodedata

from pydantic import BaseModel, Field, ValidationError

from .brief import Brief
from .config import DATA, private

NAME, CALLBACK = "Name", "Callback number"  # the labels under which the two fixed items are shown to the model
ON_FILE = "(on file)"
SECRET = re.compile(r"passw|passcode|(?<![a-z])(pin|cvv|cvc|ssn)(?![a-z])|security code|social security|密码|密碼|口令|验证码|驗證碼|安全码|暗証|パスワード|"
                    r"パスコード|セキュリティコード|認証コード|マイナンバー|個人番号|个人编号|身份证|身分證", re.I)
CARD = re.compile(r"(?=((?:4\d{3}|5[1-5]\d\d|2[2-7]\d\d|35\d\d|6\d{3})\d{12}|3[47]\d{13}|3[068]\d{12}))")
HONORIFIC = re.compile(r"(さん|さま|様|氏|先生|女士|小姐)$")


class Item(BaseModel):
    label: str = Field(description="What it is, one to four words in the owner's language")
    value: str = Field(description="The fact itself. Names, addresses and numbers exactly as the owner wrote them")
    ask_first: bool = Field(description="True if the owner should be asked each time before a callee is told: home address, birthday, health, "
                                        "workplace, family, membership, contract or ID numbers. False for what one tells any shop: food allergies "
                                        "and preferences, usual party size, languages, how the owner likes calls to be handled")


class Changes(BaseModel):
    name: str = Field(description="How callees are to be told who the owner is, with the reading if the owner gave one; empty if not mentioned")
    callback: str = Field(description="Phone number callees may be given; empty if not mentioned")
    items: list[Item] = Field(description="Other lasting facts, new or changed")
    forget: list[str] = Field(description="Labels of known items that no longer hold or that the owner wants forgotten, copied exactly; may be 'Name' or 'Callback number'")
    refused: list[str] = Field(description="What was not stored because it is a secret: only what kind of thing it is, never the secret itself")

    def __bool__(self) -> bool:
        return bool(self.name or self.callback or self.items or self.forget)


def _luhn(number: str) -> bool:
    digits = [int(c) for c in reversed(number)]
    return sum(digits[::2] + [d * 2 - 9 * (d > 4) for d in digits[1::2]]) % 10 == 0


def _my_number(number: str) -> bool:
    """Is this 12-digit number a valid Japanese individual number?"""
    *digits, check = map(int, number)
    rest = sum(d * w for d, w in zip(digits, (6, 5, 4, 3, 2, 7, 6, 5, 4, 3, 2))) % 11
    return check == (0 if rest < 2 else 11 - rest)


def is_secret(item: Item) -> bool:
    text = unicodedata.normalize("NFKC", f"{item.label}\n{item.value}")
    digits = re.sub(r"(?<=\d)[\s-](?=\d)", "", text)
    return bool(SECRET.search(text)) or any(_luhn(m[1]) for m in CARD.finditer(digits)) \
        or bool(re.search(r"(?<!\d)\d{17}[\dXx](?!\d)", digits)) or any(map(_my_number, re.findall(r"(?<!\d)\d{12}(?!\d)", digits)))


def refuses(text: str) -> bool:
    """A plain no, and nothing else."""
    return re.sub(r"[\s。．.!！~～、，,]", "", text).casefold() in {
        "n", "no", "stop", "不", "不了", "不用", "不用了", "不要", "不打", "不打了", "别打了", "算了", "停", "停止", "いいえ", "やめて", "やめる", "もういい", "もういいです"}


def agrees(text: str) -> bool:
    """A plain yes, and nothing else."""
    return re.sub(r"[\s。．.!！~～、，,]", "", text).casefold() in {
        "y", "yes", "ok", "好", "好的", "可以", "可以的", "行", "是", "是的", "对", "嗯", "同意", "没问题", "はい", "いい", "いいよ", "いいです", "大丈夫"}


class Profile(BaseModel):
    name: str = ""
    callback: str = ""
    language: str = "Simplified Chinese"
    voice: str = "shida"
    items: list[Item] = []

    def told_freely(self) -> list[str]:
        own = [(CALLBACK, self.callback)] if self.callback else []
        return [f"{label}: {value}" for label, value in own + [(i.label, i.value) for i in self.items if not i.ask_first]]

    def locked(self) -> dict[str, str]:
        return {i.label: i.value for i in self.items if i.ask_first}

    def in_query(self, query: str) -> bool:
        """Would this web search give away who the owner is?"""
        query = unicodedata.normalize("NFKC", query).casefold()
        name = [w for w in re.split(r"\W+", unicodedata.normalize("NFKC", self.name).casefold()) if w]
        words = {HONORIFIC.sub("", w) for w in re.split(r"\W+", query)}
        # As words, not as parts of words: 田中 must not block 田中歯科, nor Li a clinic.
        return any(w in words for w in name) or len(name[0] if name else "") > 3 and name[0] in re.sub(r"\s", "", query) \
            or bool(self.callback) and written(self.callback, query)

    def updated(self, c: Changes) -> Profile:
        gone = {_same(label) for label in c.forget} | {_same(i.label) for i in c.items}
        return self.model_copy(update={
            "name": c.name or ("" if _same(NAME) in gone else self.name),
            "callback": c.callback or ("" if _same(CALLBACK) in gone else self.callback),
            "items": [i for i in self.items if _same(i.label) not in gone] + c.items})

    def checked(self, c: Changes) -> Changes:
        """What the model proposes, without secrets, without labels that do not exist, and without losing values it was not shown."""
        known, kept = {_same(i.label): i for i in self.items}, []
        for i in c.items:
            old = known.get(_same(i.label))
            if i.value.strip() in ("", ON_FILE):
                if old is None:
                    continue
                i = i.model_copy(update={"value": old.value})
            if is_secret(i):
                c.refused.append(i.label)
            else:
                kept.append(i)
        return c.model_copy(update={"items": kept, "forget": [f for f in c.forget if _same(f) in known or _same(f) in (_same(NAME), _same(CALLBACK))]})


def needs(me: Profile, b: Brief) -> list[str]:
    """The locked items this call needs the owner's OK for: those the plan names, and those whose content it has
    anyway, because the owner wrote it in the request or locked the item only after the planning."""
    text = b.model_dump_json()
    return [label for label, value in me.locked().items() if label in b.needs_ok or _telling(value) and json.dumps(value, ensure_ascii=False)[1:-1] in text]


def _telling(value: str) -> bool:
    return len(value) > 1 and not (value.isdigit() and len(value) < 4)


def hide(me: Profile, b: Brief, labels: list[str], instead: str = ON_FILE) -> Brief:
    """The brief without the content of these locked items."""
    values = [v for label, v in me.locked().items() if label in labels and _telling(v)]

    def clean(x):
        if isinstance(x, str):
            for v in values:
                x = x.replace(v, instead)
            return x
        return [clean(y) for y in x] if isinstance(x, list) else {k: clean(y) for k, y in x.items()} if isinstance(x, dict) else x
    return Brief.model_validate(clean(b.model_dump())) if values else b


def allow(me: Profile, b: Brief, labels: list[str]) -> tuple[Brief, list[str]]:
    """The brief for one call in which these locked items may be told, and which ones they are."""
    locked, needed = me.locked(), needs(me, b)
    released = [label for label in needed if label in labels]
    kept = [label for label in needed if label not in released]
    b = hide(me, b, kept, "(not allowed to tell)")
    return b.model_copy(update={
        "facts": b.facts + [f"{label}: {locked[label]}" for label in released],
        "limits": b.limits + [f"The owner does not want to give: {label}" for label in kept],
        "needs_ok": []}), released


def _same(label: str) -> str:
    return label.strip().casefold()


_BETWEEN = r"[\s\-‐‑–—―ー−().]{0,2}"


def _spelled(number: str) -> list[str]:
    n = re.sub(r"\D", "", number)
    forms = [_BETWEEN.join(n)] + ([r"81" + _BETWEEN + "(?:0" + _BETWEEN + ")?" + _BETWEEN.join(n[1:])] if n.startswith("0") else [])
    return [r"(?<!\d)(?<!\d[-‐‑–—ー−])" + f + r"(?!\d)(?![-‐‑–—ー−]\d)" for f in forms] if n else []


def written(number: str, text: str) -> bool:
    """Does the text contain this whole phone number, however it is punctuated?"""
    text = unicodedata.normalize("NFKC", text)
    return any(re.search(f, text) for f in _spelled(number))


def without(number: str, text: str) -> str:
    """The text with this phone number taken out."""
    text = unicodedata.normalize("NFKC", text)
    for f in _spelled(number):
        text = re.sub(f, "(a phone number)", text)
    return text


def load() -> Profile:
    path = DATA / "profile.json"
    if not path.exists():
        return Profile()
    try:
        return Profile.model_validate_json(path.read_text())
    except ValidationError as e:
        raise ValueError(f"{path} is damaged; fix or remove it ({e.error_count()} errors)") from None


def save(me: Profile) -> None:
    private(DATA / "profile.json", me.model_dump_json(indent=1))


def earlier_calls(me: Profile, limit: int = 8) -> list[str]:
    """The latest real calls, newest first, one line each."""
    out = []
    for path in sorted((DATA / "calls").glob("*.json"), reverse=True):
        try:
            call = json.loads(path.read_text())
            b, o = call["brief"], call.get("outcome")
            if o and call.get("rehearsal", True):
                o = None
            o = o or next((t["outcome"] for t in reversed(call.get("tries", [])) if t.get("outcome")), None)  # it is being called again
            if not o:
                continue
            number = call["number"] or b["number"]
            if b["number"] and not written(number, b["number"]):
                continue  # a trial call to another phone, not to this callee
            told = f" {o['summary']}" + "".join(f" Agreed: {a}" for a in o["agreed"])
            if call.get("released") or any(t.get("released") for t in call.get("tries", [])) or any(v in told for v in me.locked().values()):
                told = " (details not shown: they contain something the owner allowed for that call only)"
            out.append(f"{path.stem[:8]} {b['callee']}, {number}: [{o['status']}]{told}")
        except (ValueError, KeyError, TypeError):
            continue  # an unreadable log must not stop the next call
        if len(out) == limit:
            break
    return out
