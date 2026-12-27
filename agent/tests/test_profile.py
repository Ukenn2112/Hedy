"""What is remembered about the owner, and who gets to see it."""

import array
import json
import math
import re
import wave
from types import SimpleNamespace

import pytest

from hedy_agent import cli, profile, prompts, text, voices
from hedy_agent.audio import linear, louder
from hedy_agent.brief import Brief
from hedy_agent.config import Config
from hedy_agent.profile import Changes, Item, Profile, is_secret

ME = Profile(name="林（リン）", callback="090-1234-5678", items=[
    Item(label="过敏", value="虾", ask_first=False), Item(label="住址", value="青葉1-2-3", ask_first=True)])
BRIEF = dict(callee="店", number="", number_source="", language="Japanese", owner_name="リン", scene="s", objective="o", ask=["a"], facts=[], limits=[],
             needs_ok=[], background=[], opening="もしもし", voicemail="v", owner_questions=[], likely_questions=[])


@pytest.fixture(autouse=True)
def data(tmp_path, monkeypatch):
    monkeypatch.setattr(profile, "DATA", tmp_path)
    monkeypatch.setattr(voices, "DATA", tmp_path)
    monkeypatch.setattr(cli, "show", lambda *parts: None)
    return tmp_path


def changes(**c):
    return Changes(**({"name": "", "callback": "", "items": [], "forget": [], "refused": []} | c))


class FakeClient:
    """Answers `parse` with the given objects in turn, and web searches with the given notes."""

    def __init__(self, *forms, notes="notes"):
        self.forms, self.notes, self.private, self.web = list(forms), notes, [], []
        self.responses = self

    async def parse(self, **k):
        assert "tools" not in k  # nothing that knows the owner may reach the web
        self.private.append(k["input"])
        return SimpleNamespace(output_parsed=self.forms.pop(0))

    async def create(self, **k):
        assert k["tools"][0]["type"] == "web_search"
        self.web.append(k["instructions"] + k["input"])
        return SimpleNamespace(output_text=self.notes)


def draft(look_up="", **b):
    return text.Draft(**(BRIEF | b), look_up=look_up)


def test_it_survives_saving_and_is_private(data):
    assert profile.load() == Profile()
    profile.save(ME)
    assert profile.load() == ME
    assert (data / "profile.json").stat().st_mode & 0o077 == 0
    assert [p.name for p in data.iterdir()] == ["profile.json"]


def test_a_damaged_file_is_not_silently_replaced(data):
    (data / "profile.json").write_text("{")
    with pytest.raises(ValueError, match="damaged"):
        profile.load()


def test_changes_replace_by_label_and_keep_the_rest():
    me = ME.updated(changes(items=[Item(label=" 过敏", value="虾和蟹", ask_first=False)], forget=["住址", "不存在"]))
    assert [(i.label.strip(), i.value) for i in me.items] == [("过敏", "虾和蟹")]
    assert (me.name, me.callback) == (ME.name, ME.callback)
    assert len(ME.items) == 2


@pytest.mark.parametrize("label, value, secret", [
    ("信用卡", "4111 1111 1111 1111", True), ("会员", "4111-1111-1111-1112", False), ("门禁密码", "1234", True), ("门禁", "密码是1234", True),
    ("暗証番号", "0000", True), ("マイナンバー", "123456789012", True), ("过敏", "虾", False), ("PIN", "1", True), ("爱好", "pinball, 喝茶", False),
    ("PIN码", "1", True), ("CVV码", "123", True), ("passcode", "1", True), ("卡", "4111 1111 1111 1111 12/27 123", True), ("证件", "11010519491231002X", True),
    ("番号", "1234 5678 9018", True), ("番号", "1234 5678 9012", False), ("会员卡", "1234567890123456", False), ("电话", "090-1234-5678", False)])
def test_secrets(label, value, secret):
    assert is_secret(Item(label=label, value=value, ask_first=True)) is secret


async def test_secrets_the_model_lets_through_are_not_kept():
    c = await text.learn(Config(), FakeClient(changes(items=[Item(label="卡", value="4111111111111111", ask_first=True), ME.items[0]])), ME, "…")
    assert [i.label for i in c.items] == ["过敏"] and c.refused == ["卡"]


async def test_the_web_step_knows_nothing_about_the_owner():
    client = FakeClient(draft("青葉 歯科"), draft())
    await text.Planner(Config(), client, ME, "预约牙医，留 090ー1234ー5678", ["20261220 歯科, 0312345678: [done] ok"]).start()
    assert len(client.web) == 2
    for sent in client.web:
        assert not any(x in sent for x in ("林", "リン", "090", "虾", "住址", "1-2-3", "0312345678"))
    for sent in client.private:
        assert "虾" in sent and "住址" in sent and "1-2-3" not in sent  # of a locked item only the label


@pytest.mark.parametrize("query", ["リン 予約 青葉", "リンさん 予約", "09012345678 誰", "+81 90-1234-5678", "０９０－１２３４－５６７８"])
async def test_a_search_that_names_the_owner_is_dropped(query):
    client = FakeClient(draft(query))
    await text.Planner(Config(), client, ME, "预约牙医").start()
    assert len(client.web) == 1


def test_a_short_name_does_not_block_ordinary_searches():
    assert not Profile(name="林").in_query("小林 歯科") and not Profile(name="Li").in_query("clinic hours")
    assert not Profile(name="田中").in_query("田中歯科 予約") and Profile(name="田中太郎").in_query("田中 太郎 評判")
    assert not Profile().in_query("小林 歯科")


@pytest.mark.parametrize("number, notes, kept", [
    ("0312345678", "TEL 03-1234-5678", True), ("0312345678", "+81 3-1234-5678", True), ("0312345679", "TEL 03-1234-5678", False), ("", "", True),
    ("0312345678", "０３（１２３４）５６７８", True), ("0901234567", "090-1234-5678", False), ("0612345678", "代表 03-0612-345678", False), ("0312345678", "2名 0312345678", True)])
async def test_a_number_nobody_wrote_is_dropped(number, notes, kept):
    b = await text.Planner(Config(), FakeClient(draft(number=number, number_source="https://x"), notes=notes), ME, "预约").start()
    assert (b.number, b.number_source) == ((number, "https://x") if kept else ("", ""))


async def test_later_rounds_do_not_search_again_and_unknown_locks_are_dropped():
    client = FakeClient(draft(background=["別店 0355556666"]), draft(needs_ok=["住址", "血型"], number="0355556666"), draft(number="0344445555"), notes="別院 03-4444-5555")
    planner = text.Planner(Config(), client, ME, "预约牙医")
    await planner.start()
    b = await planner.answer("周六")
    assert len(client.web) == 1 and b.needs_ok == ["住址"]
    assert b.number == ""  # it was only in the model's own words
    assert (await planner.answer("换另一家")).number == "0344445555"  # the notes of the first round still count
    assert "周六" in client.private[2] and "換另一家" not in client.private[1]


def test_what_the_call_gets_to_know():
    live, backend = prompts.live(Brief(**BRIEF), ME), prompts.backend(Brief(**BRIEF), ME)
    assert "过敏: 虾" in live and "090-1234-5678" in live and "住址" not in live
    assert "住址" in backend and "1-2-3" not in live + backend


def test_earlier_calls_are_real_ones_newest_first(data):
    (data / "calls").mkdir()
    outcome = {"status": "done", "summary": "订好了", "agreed": ["20:00"]}
    for name, call in {"20261201-1": {"rehearsal": False, "number": "0311112222"}, "20261202-1": {"rehearsal": True}, "20261203-1": {},
                       "20261204-1": {"rehearsal": False, "number": "0333334444"}}.items():
        (data / "calls" / f"{name}.json").write_text(json.dumps(call | {"brief": BRIEF, "outcome": outcome}))
    (data / "calls" / "20261205-1.json").write_text("{")
    (data / "calls" / "20261206-1.json").write_text(json.dumps({"rehearsal": False, "brief": BRIEF}))  # no summary was made
    told = {"rehearsal": False, "number": "0355556666", "released": [], "brief": BRIEF, "outcome": outcome}
    for name, call in {"20261207-1": {"released": ["生日"]}, "20261208-1": {"outcome": outcome | {"agreed": ["送到 青葉1-2-3"]}},
                       "20261209-1": {"brief": BRIEF | {"number": "0312345678"}}}.items():
        (data / "calls" / f"{name}.json").write_text(json.dumps(told | call))
    lines = profile.earlier_calls(ME)
    assert ["not shown" in x for x in lines] == [True, True, False, False]  # and the trial call to another phone is not there
    assert "1-2-3" not in str(lines) and "订好了" not in lines[0]
    lines = lines[2:]
    assert [re.search(r"0\d{9}", x)[0] for x in lines] == ["0333334444", "0311112222"]
    assert "Agreed: 20:00" in lines[0]


def test_voices(data):
    assert voices.session("shida") == ("shida", "", 1.0)
    assert voices.session("willow") == ("willow", "", 1.0)
    with pytest.raises(ValueError, match="not been made"):
        voices.session("misaki")
    (data / "voices.json").write_text(json.dumps({"misaki": {"id": "voice_1", "prompt": "P"}}))
    assert voices.session("misaki") == ({"id": "voice_1"}, "\n\nYour voice: P", 1.0)


async def test_voices_are_made_once_and_one_failure_does_not_stop_the_others(data, monkeypatch):
    made = []

    async def create(**k):
        made.append(k["name"])
        if k["name"] == "hedy-yui":
            raise RuntimeError("no")
        return SimpleNamespace(id="voice_" + k["name"])

    async def record(cfg, client, key):
        (data / "voices").mkdir(exist_ok=True)
        voices.sample_path(key).write_text("x")

    monkeypatch.setattr(voices, "record", record)
    client = SimpleNamespace(audio=SimpleNamespace(voices=SimpleNamespace(create=create)))
    assert list(await voices.prepare(Config(), client)) == ["yui"]
    assert len(made) == 4 and len(json.loads((data / "voices.json").read_text())) == 3
    made.clear()
    await voices.prepare(Config(), client)
    assert made == ["hedy-yui"]


class FakeUi:
    def __init__(self, *lines):
        self.lines, self.asked = list(lines), []

    async def prompt_async(self, text):
        self.asked.append(text)
        return self.lines.pop(0)


async def test_preparing_and_consent():
    q = {"why": "w", "suggestions": [], "required": True}
    client = FakeClient(
        draft(needs_ok=["住址"], owner_questions=[{"question": "保险？", "lasting": True} | q, {"question": "几点？", "lasting": False} | q]),
        draft(needs_ok=["住址"]))
    b, lasting = await cli.prepare(Config(), client, ME, "预约牙医", FakeUi("社保", "19点", "", ""))
    assert lasting == ["保险？: 社保"] and b.needs_ok == ["住址"] and b.facts == []
    told, released = await cli.consent(ME, b, FakeUi("可以"))
    assert told.facts == ["住址: 青葉1-2-3"] and released == ["住址"]
    assert b.facts == []  # the saved brief is not consent for the next call
    for no in ("", "不可以", "n"):
        told, released = await cli.consent(ME, b, FakeUi(no))
        assert told.facts == [] and "住址" in told.limits[0] and released == []


@pytest.mark.parametrize("reply, kept", [("y", True), ("好的。", True), ("", False), ("不要", False), ("nope", False), ("地址写错了", False)])
async def test_only_a_yes_is_a_yes(data, reply, kept):
    profile.save(ME)
    me = await cli.remember(Config(), FakeClient(changes(items=[Item(label="保险", value="社保", ask_first=False)])), Profile(), "社保", FakeUi(reply))
    assert ("保险" in [i.label for i in profile.load().items]) is kept
    assert not kept or [i.label for i in me.items] == ["过敏", "住址", "保险"]  # added to what is stored now, not to the older copy


async def test_a_failure_to_learn_does_not_stop_the_call():
    assert await cli.remember(Config(), FakeClient(None), ME, "…", FakeUi()) == ME


def test_name_and_number_can_be_forgotten():
    me = ME.updated(ME.checked(changes(forget=["Callback number", "name", "没有的"])))
    assert (me.name, me.callback) == ("", "") and len(me.items) == 2


def test_a_value_the_model_could_not_see_is_kept():
    c = ME.checked(changes(items=[Item(label="住址", value="(on file)", ask_first=False), Item(label="新", value="(on file)", ask_first=False)]))
    assert [(i.label, i.value, i.ask_first) for i in c.items] == [("住址", "青葉1-2-3", False)]


def test_a_quiet_voice_is_made_louder(data):
    quiet = array.array("h", (round(900 * math.sin(i / 9)) for i in range(24000)))
    (data / "voices.json").write_text(json.dumps({"yui": {"id": "voice_1", "prompt": "P"}, "sota": {"id": "voice_2", "prompt": "P"}}))
    with wave.open(str(voices.keep("yui", quiet.tobytes()))) as w:
        kept = array.array("h", w.readframes(24000))
    assert voices.session("yui")[2] == 4.0 and max(kept) == pytest.approx(3600, abs=5)
    assert voices.session("sota")[2] == 1.0
    voices.keep("shida", quiet.tobytes())
    assert voices.session("shida")[2] == 1.0


def test_amplified_audio():
    assert louder(linear([0, 1, -300, 16000, 20000, -20000]), 2.0) == linear([0, 2, -600, 32000, 32767, -32768])  # cut off, not wrapped around


def test_a_japanese_call_is_prepared_in_japanese():
    b = Brief(**BRIEF | {"language": "Japanese", "scene": "忙しい窓口"})
    with_owner, without = prompts.live(b, ME, True), prompts.live(b, ME)
    for p in (with_owner, without):
        assert "AIアシスタント" in p and b.objective in p and b.voicemail in p and "忙しい窓口" in p and all(a in p for a in b.ask + b.limits + b.facts)
        assert "Delegation policy" in p and "Interruption policy" in p and "\\n" not in p and "{" not in p
    assert "put_through" in with_owner and "put_through" not in without and "かけ直す" in without
    assert "You are an AI assistant" in prompts.live(Brief(**BRIEF | {"language": "English"}), ME, True)
    assert prompts.greeted(b) != prompts.greeted(Brief(**BRIEF | {"language": "English"}))


@pytest.mark.parametrize("language", ["Japanese", "English"])
def test_a_call_without_a_name(language):
    b = Brief(**BRIEF | {"language": language, "owner_name": ""})
    for put_through in (True, False):
        p = prompts.live(b, Profile(), put_through)
        assert "「」" not in p and "“”" not in p and "  " not in p.replace("\n  ", "\n")


def test_long_numbers_reach_the_voice_in_groups():
    b = Brief(**BRIEF | {"language": "Japanese", "facts": ["予約番号：202601234567", "折り返し 08000001122", "店 0312345678", "090-1234-5678", "12月26日 16:00、3000円"]})
    live, backend = prompts.live(b, ME), prompts.backend(b, ME)
    assert all(n in live for n in ("2026-0123-4567", "080-0000-1122", "03-1234-5678", "090-1234-5678", "12月26日 16:00、3000円"))
    assert prompts._spoken(["taro19900412@example.com", "08012345678@example.com", "20000000日元", "https://example.com/a/20260001"]) == [
        "taro19900412@example.com", "08012345678@example.com", "20000000日元", "https://example.com/a/20260001"]
    assert "202601234567" in backend and "202601234567" not in live  # whoever presses keys needs them whole
