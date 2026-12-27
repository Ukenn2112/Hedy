"""The call loop with a fake model and a fake line."""

import asyncio
import math
import json
import time
from types import SimpleNamespace as NS

import pytest

from hedy_agent import call as call_module, prompts, rules as rules_module
from hedy_agent.audio import FRAME, RATE, SAMPLES, SILENCE, Loudness, SpeechDetector, level, linear
from hedy_agent.brief import Brief
from hedy_agent.call import Call
from hedy_agent.config import Config
from hedy_agent.live import LiveError, Playback
from hedy_agent.profile import Item, Profile
from hedy_agent.turn import HOLD

LOUD = b"\x10" * FRAME
BRIEF = Brief(callee="店", number="0312345678", number_source="owner", language="Japanese", owner_name="田中", scene="s", objective="o", ask=["a"],
              facts=[], limits=[], needs_ok=[], background=[], opening="もしもし", voicemail="v", owner_questions=[], likely_questions=[])

ME = Profile(items=[Item(label="住址", value="青葉1-2-3", ask_first=True)])


class FakeLive:
    made = []
    fail = False

    def __init__(self, client, session, on_event, gain=1.0, detour="", within=0, home=True):
        self.home, self.home_dead = home, False
        self.session, self.event, self.play = session, on_event, Playback()
        self.told, self.results, self.audio_in, self.forced = [], [], [], 0
        self.lost, self.seconds, self.closed = asyncio.get_running_loop().create_future(), 10.0, False
        FakeLive.made.append(self)

    async def start(self):
        if FakeLive.fail:
            raise LiveError("no credit")

    def audio(self, frame):
        self.audio_in.append(frame)

    def tell(self, content, *, channel="instructions", event_id=None):
        self.told.append((channel, content))

    def delegate(self):
        self.forced += 1

    def tool_results(self, results):
        self.results += results

    async def close(self):
        self.closed = True

    n = 0

    def words(self, side, text):
        FakeLive.n += 1
        self.event({"type": f"session.{side}_transcript.delta", "event_id": f"e{FakeLive.n}", "delta": text, "start_ms": 0, "end_ms": 1})

    def decide(self, **answers):
        self.event({"type": "decision.event", "source_event_id": f"e{FakeLive.n}", "event": {"decision": {"answers": [
            {"name": k, **({"choice": v} if isinstance(v, str) else {"probability": v} if v is not None else {"type": "refusal"})} for k, v in answers.items()]}}})

    def tool(self, name, call_id="c1", **args):
        self.event({"type": "response.event", "delegation_id": "d", "event": {"type": "response.output_item.done", "item": {
            "type": "function_call", "name": name, "call_id": call_id, "arguments": json.dumps(args)}}})
        self.event({"type": "response.event", "delegation_id": "d", "event": {"type": "response.completed"}})


class FakeLine:
    confirms = True

    def __init__(self):
        self.ringing, self.early, self.answered = asyncio.Event(), asyncio.Event(), asyncio.Event()
        self.ended = asyncio.get_running_loop().create_future()
        self.sound, self.out, self.pressed, self.hung = SILENCE, [], [], False

    def read(self):
        return self.sound

    def write(self, frame):
        self.out.append(frame)

    def dtmf(self, digits):
        self.pressed.append(digits)
        return True

    async def hangup(self):
        self.hung = True
        if not self.ended.done():
            self.ended.set_result("local")
        return self.confirms


@pytest.fixture(autouse=True)
def plain_voice(monkeypatch):
    """What the model says reaches the line byte by byte."""
    monkeypatch.setattr(call_module, "Handset", lambda: lambda frame: frame)


@pytest.fixture
async def rig(monkeypatch):
    FakeLive.made, FakeLive.fail = [], False
    monkeypatch.setattr(call_module, "Live", FakeLive)
    line, events = FakeLine(), []

    async def dial():
        return line

    call = Call(Config(), None, ME, BRIEF, dial, events.append)
    task = asyncio.create_task(call.run())
    await asyncio.sleep(0.05)
    yield call, line, events, task
    task.cancel()
    await asyncio.gather(task, return_exceptions=True)


def kinds(events):
    return [e.get("status") or e["type"] for e in events]


async def test_audio_flows_only_after_the_answer(rig):
    call, line, events, task = rig
    live = FakeLive.made[0]
    live.play.put(LOUD * 3)
    line.sound = LOUD
    await asyncio.sleep(0.1)
    assert LOUD not in live.audio_in and LOUD not in line.out  # early media and early speech are dropped
    line.answered.set()
    await asyncio.sleep(0.05)
    live.play.put(LOUD * 3)
    await asyncio.sleep(0.1)
    assert LOUD in live.audio_in and LOUD not in line.out  # not while they speak
    line.sound = SILENCE
    await asyncio.sleep(0.8)
    assert line.out.count(LOUD) == 3
    line.ended.set_result("remote")
    result = await asyncio.wait_for(task, 1)
    assert result["reason"] == "remote" and result["live_seconds"] == 10 and live.closed and line.hung
    assert kinds(events) == ["dialing", "connected", "ended"]


@pytest.mark.parametrize("stage", ["prepare", "model", "dial"])
async def test_a_hangup_before_it_rings_dials_nothing(monkeypatch, stage):
    FakeLive.made, FakeLive.fail, at = [], False, asyncio.Event()
    monkeypatch.setattr(call_module, "Live", FakeLive)
    dialed, line = [], FakeLine()

    async def wait(name):
        if stage == name:
            at.set()
            await asyncio.sleep(30)

    async def start(live):
        await wait("model")

    async def dial():
        dialed.append(1)
        return line
    monkeypatch.setattr(FakeLive, "start", start)
    call = Call(Config(), None, ME, BRIEF, dial, lambda e: at.set() if stage == "dial" and e.get("status") == "dialing" else None, prepare=lambda: wait("prepare"))
    task = asyncio.create_task(call.run())
    await at.wait()
    call.hangup()
    result = await asyncio.wait_for(task, 1)
    assert result["reason"] == "owner" and result["hangup_confirmed"]
    assert (dialed, line.hung) == (([1], True) if stage == "dial" else ([], False))


async def test_a_line_that_cannot_be_prepared_is_a_failed_call(monkeypatch):
    monkeypatch.setattr(call_module, "Live", FakeLive)

    async def prepare():
        raise OSError("no network")
    result = await Call(Config(), None, ME, BRIEF, None, lambda e: None, prepare=prepare).run()
    assert result["reason"] == "failed: no network" and result["hangup_confirmed"]


async def connected(line):
    line.answered.set()
    await asyncio.sleep(0.05)
    return FakeLive.made[-1]


def test_the_owner_is_asked_in_their_language():
    for language, key in (("Simplified Chinese", "question_in_simplified_chinese"), ("中文", "question_in_the_owners_language")):
        me = ME.model_copy(update={"language": language})
        ask = call_module.prompts.tools(me)[0]["parameters"]
        assert call_module.prompts.question_key(me) == key and key in ask["properties"] and ask["required"][0] == key


def test_owner_texts_fit_their_templates():
    for t in (call_module.prompts.ANSWER, call_module.prompts.LATE_ANSWER):
        assert "{" not in t.format(q="q", a="a")


async def test_question_goes_to_the_owner_and_back(rig, monkeypatch):
    call, line, events, task = rig
    live = await connected(line)
    live.tool("ask_owner", question_in_simplified_chinese="有过敏吗？", suggestions=["没有"])
    live.tool("ask_owner", call_id="c2", question="again?", suggestions=[])
    assert call.open_question == call._asked and [r[0] for r in live.results] == ["c1", "c2"] and "Already waiting" in live.results[1][1]["status"]
    call.steer("顺便问停车场")  # a remark typed before the question came up
    assert call.open_question == call._asked
    monkeypatch.setattr(rules_module, "ANSWER_PAUSE", 0.1)
    live.play.put(LOUD * 10)  # “one moment, please”
    await asyncio.sleep(0.06)
    call.answer("没有", call._asked)
    await asyncio.sleep(0.06)
    assert "没有" not in live.told[-1][1] and call.rules.asked_at  # not into the middle of it
    await asyncio.sleep(0.4)
    assert "有过敏吗？" in live.told[-1][1] and "没有" in live.told[-1][1] and call.open_question is None and call.rules.asked_at is None
    call.answer("5 个人")
    assert "adds: 5 个人" in live.told[-1][1]
    assert [e["kind"] for e in events if e["type"] == "owner"] == ["steer", "answer", "steer"]


async def test_unanswered_question_times_out_and_can_be_answered_late(rig, monkeypatch):
    call, line, events, _ = rig
    monkeypatch.setattr(call_module, "ANSWER_TIMEOUT", 0.05)
    live = await connected(line)
    live.tool("ask_owner", question="q?", suggestions=[])
    await asyncio.sleep(0.15)
    assert "question-timeout" in kinds(events) and call.open_question is None and "call back" in live.told[-1][1]
    live.tool("ask_owner", call_id="c2", question="q??", suggestions=[])
    assert "not answering" in live.results[-1][1]["error"]
    call.answer("yes", call._asked)
    assert "now answers your earlier question “q?”: yes" in live.told[-1][1]


async def test_keys(rig):
    call, line, events, _ = rig
    live = FakeLive.made[0]
    assert not call.keys("1")  # not connected
    await connected(line)
    live.words("input", "press 1")
    live.decide(who="menu", open=0.9)
    for digits in ("1", "1", "12a", "4111111111111111"):
        live.tool("press_keys", digits=digits)
    live.words("input", "hello")
    live.decide(who="person", open=0.9)
    live.tool("press_keys", digits="2")  # a recording that pauses is taken for a person for a moment
    call.rules._who_at -= 7
    call.rules.answered -= 7
    live.tool("press_keys", digits="3")
    live.tool("nonsense")
    assert line.pressed == ["1", "2"] and [next(iter(r[1])) for r in live.results] == ["status", "status", "error", "error", "status", "error", "error"]
    assert call.keys("3") and line.pressed == ["1", "2", "3"]


def tone(*hz, warble=0.0, n=100):
    x = [round(sum(4000 * math.sin(2 * math.pi * f * i / RATE) for f in hz) * (1 + warble * math.sin(2 * math.pi * 16 * i / RATE)) / 2) for i in range(SAMPLES * n)]
    return [linear(x[k:k + SAMPLES]) for k in range(0, len(x), SAMPLES)]


def test_ringback_is_not_taken_for_a_voice():
    for frames in (tone(400), tone(400, warble=0.9), tone(440, 480), [SILENCE] * 100):
        detector = SpeechDetector()
        assert not any(detector.heard(f) for f in frames)
    detector = SpeechDetector()
    assert [detector.heard(f) for f in tone(180, 360, 540, 900, 1400, 2300, n=20)].index(True) == SpeechDetector.NEED - 1


async def test_a_menu_that_speaks_before_the_answer(rig):
    call, line, events, _ = rig
    line.ringing.set()
    line.early.set()
    line.sound = tone(400, n=1)[0]
    await asyncio.sleep(0.5)
    assert call.rules.connected is None and not call.keys("1")
    line.sound = tone(180, 360, 540, 900, 1400, 2300, n=1)[0]
    await asyncio.sleep(0.5)
    live = FakeLive.made[-1]
    assert call.rules.connected and call.rules.answered is None and "before anybody picked up" in live.told[-1][1]
    live.words("input", "press 240")
    live.decide(who="menu", open=0.9)
    live.tool("press_keys", digits="240")
    live.play.put(LOUD * 3)
    live.words("output", "（自動音声です）")
    await asyncio.sleep(0.1)
    assert LOUD not in line.out and not any(e.get("side") == "assistant" for e in events)  # nobody could hear it
    assert line.pressed == ["240"] and [e["status"] for e in events if e["type"] == "status"][-1] == "connected"
    line.answered.set()
    await asyncio.sleep(0.05)
    assert call.rules.answered > call.rules.connected


async def test_saying_goodbye_to_a_queue_hangs_up(rig):
    call, line, _, task = rig
    line.early.set()
    line.sound = tone(180, 360, 540, 900, 1400, 2300, n=1)[0]
    await asyncio.sleep(0.5)
    assert call.rules.connected
    call.bye()
    result = await asyncio.wait_for(task, 1)
    assert result["reason"] == "owner" and not result["answered"] and result["seconds"] == 0


async def test_a_session_replaced_in_a_queue_stays_silent(rig):
    call, line, _, _ = rig
    line.early.set()
    line.sound = tone(180, 360, 540, 900, 1400, 2300, n=1)[0]
    await asyncio.sleep(0.5)
    FakeLive.made[-1].lost.set_result("gone")
    await asyncio.sleep(0.1)
    assert len(FakeLive.made) == 2 and FakeLive.made[-1].told[0][1] == call_module.EARLY


def test_the_watcher_knows_the_goal_and_the_menu_of_last_time():
    heard, spoken = call_module.prompts.triggers(BRIEF, "12 s heard: 日本語は555\n14 s pressed 555")
    questions = {q["name"]: q for q in heard["decisions"]["questions"]}
    assert BRIEF.objective in questions["key"]["instructions"] and "pressed 555" in questions["key"]["instructions"]
    assert "key" not in str(call_module.prompts.TRIGGERS[0]["decisions"]["questions"][-1]["name"])
    assert "pressed 555" in call_module.prompts.backend(BRIEF, ME, "14 s pressed 555")


async def test_lost_model_is_replaced_with_everything_so_far(rig):
    call, line, events, task = rig
    first = await connected(line)
    first.words("input", "はい、店です。")
    first.words("input", "ご予約")
    call.steer("改成 5 个人")
    first.lost.set_result("gone")
    await asyncio.sleep(0.1)
    second = FakeLive.made[1]
    said = [m["content"][0]["text"] for m in second.session["input"]]
    assert first.closed and said[:2] == ["はい、店です。", "ご予約"] and second.session["input"][2]["role"] == "developer" and "5 个人" in said[2]
    second.lost.set_result("gone")
    await asyncio.sleep(0.1)
    FakeLive.made[2].lost.set_result("gone")
    assert (await asyncio.wait_for(task, 1))["reason"] == "model-lost" and line.hung and len(FakeLive.made) == 3


async def test_input_and_hangup_while_reconnecting(rig, monkeypatch):
    call, line, events, task = rig
    first = await connected(line)
    first.tool("ask_owner", question="q?", suggestions=[])
    gate = asyncio.Event()
    monkeypatch.setattr(FakeLive, "start", lambda self: gate.wait())
    first.lost.set_result("gone")
    await asyncio.sleep(0.05)
    call.answer("yes")
    assert "yes" not in first.told[-1][1]
    gate.set()
    await asyncio.sleep(0.05)
    assert "“q?”" in FakeLive.made[1].told[-1][1] and "answer: yes" in FakeLive.made[1].told[-1][1]
    gate.clear()
    FakeLive.made[1].lost.set_result("gone")
    await asyncio.sleep(0.05)
    line.ended.set_result("remote")
    assert (await asyncio.wait_for(task, 1))["reason"] == "remote"
    assert kinds(events)[-1] == "ended"


async def test_a_failed_reconnect_is_tried_twice(rig):
    call, line, events, task = rig
    live = await connected(line)
    FakeLive.fail = True
    live.lost.set_result("gone")
    assert (await asyncio.wait_for(task, 1))["reason"] == "model-lost" and len(FakeLive.made) == 3


async def test_nothing_before_the_answer_counts(rig):
    call, line, events, task = rig
    live = FakeLive.made[0]
    live.words("output", "AIアシスタントです。")
    live.decide(disclosed=1.0, goodbye=1.0, checking=0.0)
    await connected(line)
    live.decide(disclosed=1.0, goodbye=1.0, checking=0.0)  # a late score for the same words
    assert not call.rules.disclosed and not call.transcript.segments


async def test_refused_scores_do_not_hide_the_others(rig):
    call, line, _, _ = rig
    live = await connected(line)
    live.words("output", "失礼します")
    live.decide(disclosed=None, goodbye=0.95, checking=None)
    live.decide(who=None, open=0.1)
    assert call.rules._goodbye_seq and call.rules.who == ""


async def test_a_broken_screen_does_not_end_the_call(rig):
    call, line, events, task = rig

    def broken(e):
        raise OSError("terminal gone")
    call._show = broken
    await connected(line)
    await asyncio.sleep(0.05)
    assert not task.done()
    call.hangup()
    assert (await asyncio.wait_for(task, 1))["reason"] == "owner" and line.hung


async def test_an_unconfirmed_hangup_is_reported(rig):
    call, line, events, task = rig
    line.confirms = False
    await connected(line)
    call.bye()
    call.hangup()
    result = await asyncio.wait_for(task, 1)
    assert not result["hangup_confirmed"] and any("may still be up" in e.get("message", "") for e in events)


async def test_bye_while_ringing_cancels(rig):
    call, line, _, task = rig
    call.bye()
    assert (await asyncio.wait_for(task, 1))["reason"] == "owner" and line.hung


async def test_no_model_means_no_call(monkeypatch):
    FakeLive.made, FakeLive.fail = [], True
    monkeypatch.setattr(call_module, "Live", FakeLive)

    async def dial():
        raise AssertionError("dialled")

    result = await Call(Config(), None, ME, BRIEF, dial, lambda e: None).run()
    assert result["reason"] == "model unavailable: no credit"


async def test_owner_hangs_up_while_ringing(rig):
    call, line, _, task = rig
    line.ringing.set()
    await asyncio.sleep(0.05)
    call.hangup()
    assert (await asyncio.wait_for(task, 1))["reason"] == "owner" and line.hung


@pytest.mark.parametrize("then", ["repeat", "bye", "drop"])
async def test_a_held_answer_is_never_lost(rig, then):
    call, line, events, task = rig
    live = await connected(line)
    live.tool("ask_owner", question="q?", suggestions=[])
    call.answer("yes", call._asked)
    assert not any("yes" in t for _, t in live.told)
    if then == "repeat":
        live.tool("ask_owner", call_id="c2", question="q??", suggestions=[])
        assert "just answered" in live.results[-1][1]["status"] and call.open_question is None
    elif then == "bye":
        call.bye()
    else:
        live.lost.set_result("gone")
        await asyncio.sleep(0.1)
        live = FakeLive.made[-1]
        assert len(FakeLive.made) == 2
    assert sum("yes" in t for _, t in live.told) == 1 and call._ready == []


@pytest.mark.parametrize("then", ["answer", "timeout", "bye"])
async def test_two_answers_are_passed_on_together(rig, monkeypatch, then):
    """The callee names another condition just as the answer to the first question is here."""
    call, line, events, task = rig
    live = await connected(line)
    live.tool("ask_owner", question="8 pm?", suggestions=[])
    call.answer("8 is fine", call._asked)
    live.tool("ask_owner", call_id="c2", question="what about parking on the day?", suggestions=[])
    assert call.open_question == call._asked and "has been asked" in live.results[-1][1]["status"]
    call.rules._assistant_loud = call.rules._callee_loud = call.rules._callee_words = time.monotonic() - 10
    await asyncio.sleep(0.05)
    assert not any("8 is fine" in t for _, t in live.told)
    if then == "answer":
        call.answer("no car", call._asked)
        monkeypatch.setattr(rules_module, "ANSWER_PAUSE", 0)
        monkeypatch.setattr(rules_module, "ANSWER_HOLD", 0)
        await asyncio.sleep(0.05)
        both = [t for _, t in live.told if "8 is fine" in t]
        assert len(both) == 1 and "no car" in both[0] and call.rules.asked_at is None
    elif then == "timeout":
        monkeypatch.setattr(call_module, "ANSWER_TIMEOUT", 0)
        await asyncio.sleep(0.05)
        assert "could not be reached about: what about parking" in live.told[-2][1] and "8 is fine" in live.told[-1][1]
    else:
        call.bye()
        assert "8 is fine" in live.told[-2][1] and call.rules.asked_at is not None
    assert call._ready == []


async def test_a_correction_does_not_overtake_the_answer(rig):
    call, line, events, task = rig
    live = await connected(line)
    live.tool("ask_owner", question="How many?", suggestions=[])
    call.answer("5 people", call._asked)
    call.steer("sorry, 6 people")
    assert not any("people" in t for _, t in live.told)
    call.say("one more thing")  # does not overtake it either
    (_, answer), (_, more) = live.told[-2:]
    assert answer.index("5 people") < answer.index("6 people") and "one more thing" in more


async def test_input_while_the_old_session_is_closing(rig, monkeypatch):
    call, line, events, task = rig
    live = await connected(line)
    gate = asyncio.Event()
    monkeypatch.setattr(FakeLive, "close", lambda self: gate.wait())
    live.lost.set_result("gone")
    await asyncio.sleep(0.06)
    call.steer("window seat")
    assert "window seat" in FakeLive.made[-1].told[-1][1] and len(FakeLive.made) == 2
    gate.set()
    line.ended.set_result("remote")
    assert (await asyncio.wait_for(task, 1))["live_seconds"] == 20  # both sessions are counted


async def test_a_locked_item_is_offered_to_the_owner_not_to_the_model(rig):
    call, line, events, task = rig
    live = await connected(line)
    live.tool("ask_owner", question="可以告诉店家住址吗？", suggestions=["可以"], locked="住址")
    q = next(e for e in events if e["type"] == "question")
    assert q["suggestions"] == ["青葉1-2-3"]
    assert "1-2-3" not in json.dumps(live.results, ensure_ascii=False) + str(live.session)
    live.tool("ask_owner", call_id="c2", question="几点？", suggestions=["19点"], locked="不存在")  # still waiting for the first
    call.answer("青葉1-2-3", q["id"])
    await asyncio.sleep(0.1)
    live.tool("ask_owner", call_id="c3", question="有几位小孩？", suggestions=["没有"], locked="不存在")
    assert [e for e in events if e["type"] == "question"][-1]["suggestions"] == ["没有"]


@pytest.mark.parametrize("reply, told, released", [("可以", "青葉1-2-3", ["住址"]), ("好的，青葉1-2-3", "青葉1-2-3", ["住址"]), ("不可以", "not been given", []), ("可以，但只说区", "not been given", [])])
async def test_a_yes_supplies_the_locked_value(rig, reply, told, released):
    call, line, events, task = rig
    live = await connected(line)
    live.tool("ask_owner", question="可以告诉店家住址吗？", suggestions=[], locked="住址")
    call.answer(reply)
    assert told in call._ready[0][1] and call.released == released
    assert [e["text"] for e in events if e["type"] == "owner"] == [reply]


class OwnersPhone(FakeLine):
    def __init__(self):
        super().__init__()
        self.keys = ""
        self.pressed = self.take_keys

    def take_keys(self):
        keys, self.keys = self.keys, ""
        return keys


class FakeEars:
    made = []

    def __init__(self, client, model, on_words, about=None):
        self.on_words, self.heard, self.closed = on_words, [], False
        FakeEars.made.append(self)

    def hear(self, frame):
        self.heard.append(frame)

    async def close(self):
        self.closed = True


@pytest.fixture
async def both(monkeypatch):
    """A call that is up with a person, and the owner's phone."""
    FakeLive.made, FakeLive.fail, FakeEars.made = [], False, []
    monkeypatch.setattr(call_module, "Live", FakeLive)
    monkeypatch.setattr(call_module, "Ears", FakeEars)
    line, owner, events = FakeLine(), OwnersPhone(), []

    async def dial():
        return line

    async def ring():
        return owner

    call = Call(Config(), None, ME, BRIEF, dial, events.append, ring_owner=ring)
    task = asyncio.create_task(call.run())
    await asyncio.sleep(0.05)
    line.answered.set()
    await asyncio.sleep(0.05)
    FakeLive.made[0].words("input", "はい、店です。")
    FakeLive.made[0].decide(who="person", open=0.1)
    yield call, line, owner, events, task
    task.cancel()
    await asyncio.gather(task, return_exceptions=True)


def handovers(events):
    return [e["state"] for e in events if e["type"] == "handover"]


OWNER, CALLEE, AI = b"\x11" * FRAME, b"\x12" * FRAME, b"\x10" * FRAME


async def test_the_owner_takes_the_line_and_gives_it_back(both, monkeypatch):
    monkeypatch.setattr(call_module, "JOIN_PAUSE", 0.05)
    monkeypatch.setattr(call_module, "ANNOUNCED", 2)
    monkeypatch.setattr(call_module, "NEW_SENTENCE", 0.05)
    call, line, owner, events, task = both
    live = FakeLive.made[0]
    assert "put_through" in [t["name"] for t in live.session["delegation"]["responses"]["tools"]]
    assert call.take_over() == "" and call.take_over() == ""
    assert handovers(events) == ["ringing"] and "少々お待ちください" in live.told[-1][1]
    line.sound, owner.sound = CALLEE, OWNER
    await asyncio.sleep(0.05)
    assert owner.out == [] and OWNER not in line.out
    owner.answered.set()
    await asyncio.sleep(0.05)
    assert CALLEE in owner.out and OWNER not in line.out  # the callee has not been told yet
    line.sound = SILENCE
    live.play.put(AI * 3)
    await asyncio.sleep(1.5)
    assert AI in line.out and handovers(events) == ["ringing", "talking"] and OWNER in line.out
    # The assistant is not heard, not written down and does nothing, but the callee is still written down.
    line.out.clear()
    live.play.put(AI * 3)
    live.words("output", "はい")
    live.words("input", "ご本人様ですか。")
    live.tool("ask_owner", question="?", suggestions=[], locked="")
    FakeEars.made[0].on_words("はい、田中です。")
    owner.keys = "5"
    call.steer("他还想问停车")
    await asyncio.sleep(0.1)
    assert set(line.out) == {OWNER} and line.pressed == ["5"] and OWNER in FakeEars.made[0].heard
    assert "nothing to do" in live.results[-1][1]["status"] and "question" not in kinds(events)
    assert [(s.side, s.text) for s in call.transcript.segments] == [("callee", "はい、店です。"), ("callee", "ご本人様ですか。"), ("owner", "はい、田中です。")]
    # Back to the assistant: a fresh session that knows what the two said.
    call.give_back()
    await asyncio.sleep(0.1)
    new = FakeLive.made[1]
    history = json.dumps(new.session["input"], ensure_ascii=False)
    assert "The owner, talking with the callee in person:] はい、田中です。" in history and "他还想问停车" in history
    assert handovers(events) == ["ringing", "talking", "returning", ""] and "AI assistant, are on the line again" in new.told[0][1]
    assert owner.hung and FakeEars.made[0].closed and live.closed and not task.done()
    new.play.put(AI * 3)
    await asyncio.sleep(0.1)
    assert line.out[-1] != OWNER and AI in line.out
    line.ended.set_result("remote")
    result = await asyncio.wait_for(task, 1)
    assert result["reason"] == "remote" and result["talked"]


async def test_the_call_ends_when_the_owner_hangs_up(both, monkeypatch):
    call, line, owner, events, task = both
    monkeypatch.setattr(call_module, "JOIN_MAX", 0.05)
    call.take_over()
    owner.answered.set()
    await asyncio.sleep(0.15)
    assert handovers(events) == ["ringing", "talking"]
    owner.ended.set_result("remote")
    result = await asyncio.wait_for(task, 1)
    assert result["reason"] == "owner" and line.hung and result["talked"] and handovers(events)[-1] == ""


@pytest.mark.parametrize("how", ["declined", "cancelled", "error"])
async def test_the_assistant_goes_on_if_the_owner_does_not_come(both, how, monkeypatch):
    call, line, owner, events, task = both
    live = FakeLive.made[0]
    if how == "error":
        async def broken():
            raise OSError("no route")
        call._ring_owner = broken
    live.tool("put_through")
    assert "ringing" in live.results[-1][1]["status"] and handovers(events) == ["ringing"]
    assert events[-1]["by"] == "callee"
    await asyncio.sleep(0.05)
    if how == "declined":
        owner.ended.set_result("rejected")
    elif how == "cancelled":
        call.give_back()
    await asyncio.sleep(0.05)
    assert handovers(events) == ["ringing", ""] and "did not take the call" in live.told[-1][1] and not task.done()
    live.tool("put_through", "c2")  # not at once
    assert "agree on when" in live.results[-1][1]["error"] and handovers(events) == ["ringing", ""]
    monkeypatch.setattr(call_module, "MISSED_WAIT", 0)
    call._missed = 2
    live.tool("put_through", "c3")
    assert "will call back" in live.results[-1][1]["error"] and handovers(events) == ["ringing", ""]


async def test_a_callee_who_hangs_up_ends_the_ringing_too(both):
    call, line, owner, events, task = both
    call.take_over()
    await asyncio.sleep(0.05)
    line.ended.set_result("remote")
    assert (await asyncio.wait_for(task, 1))["reason"] == "remote" and owner.hung


async def test_without_a_phone_for_the_owner_nothing_is_offered(rig):
    call, line, events, task = rig
    assert "put_through" not in json.dumps(FakeLive.made[0].session)
    assert call.take_over() and handovers(events) == []


async def talking(both, monkeypatch):
    call, line, owner, events, task = both
    monkeypatch.setattr(call_module, "JOIN_MAX", 0.02)
    call.take_over()
    owner.answered.set()
    await asyncio.sleep(0.12)
    assert handovers(events) == ["ringing", "talking"]
    line.sound, owner.sound = CALLEE, OWNER
    await asyncio.sleep(0.05)
    return both


async def test_nothing_rings_when_the_call_is_over(both):
    call, line, owner, events, task = both
    line.ended.set_result("remote")
    await asyncio.wait_for(task, 1)
    assert call.take_over() and handovers(events) == [] and call._ringing is None


async def test_goodbye_while_the_owners_phone_rings(both):
    call, line, owner, events, task = both
    call.take_over()
    await asyncio.sleep(0.05)
    call.bye()
    await asyncio.sleep(0.05)
    assert owner.hung and handovers(events) == ["ringing", ""] and not call.rules.handing
    assert FakeLive.made[0].told[-1][1] == prompts.BYE and not any("could not come" in t for _, t in FakeLive.made[0].told)


async def test_who_takes_over_after_all_has_not_ended_the_call(both, monkeypatch):
    call, line, owner, events, task = both
    call.bye()
    began = call.rules.leaving
    call.bye()
    assert began and call.rules.leaving == began  # pressing it again does not start anew
    call.take_over()
    assert call.rules.leaving is None and not call._leaving


async def test_the_owner_is_not_heard_from_the_moment_they_give_back(both, monkeypatch):
    call, line, owner, events, task = await talking(both, monkeypatch)
    opened = asyncio.Event()

    async def slowly(self):
        await opened.wait()
    monkeypatch.setattr(FakeLive, "start", slowly)
    line.out.clear()
    call.give_back()
    await asyncio.sleep(0.05)
    line.out.clear()
    FakeLive.made[0].words("input", "では19時に変更します。")
    call.steer("要靠窗的")
    await asyncio.sleep(0.05)
    assert set(line.out) == {SILENCE} and handovers(events)[-1] == "returning"
    opened.set()
    await asyncio.sleep(0.1)
    told = [t for _, t in FakeLive.made[1].told]
    assert any("では19時に変更します。" in t for t in told) and any("要靠窗的" in t for t in told) and handovers(events)[-1] == ""


async def test_keys_the_owner_types_in_person_are_not_kept(both, monkeypatch):
    call, line, owner, events, task = await talking(both, monkeypatch)
    owner.keys = "4711"
    await asyncio.sleep(0.05)
    call.keys("99")
    assert line.pressed == list("4711") + ["99"]
    assert {e["digits"] for e in events if e["type"] == "keys"} == {"•", "••"}


async def test_the_owner_can_still_come_when_the_model_is_gone(both, monkeypatch):
    call, line, owner, events, task = both
    monkeypatch.setattr(call_module, "JOIN_MAX", 0.02)
    call.take_over()
    FakeLive.fail = True
    FakeLive.made[0].lost.set_result("gone")
    await asyncio.sleep(0.15)
    assert not task.done()
    owner.answered.set()
    await asyncio.sleep(0.15)
    assert handovers(events) == ["ringing", "talking"] and not task.done()
    assert any("not written down" in e.get("message", "") for e in events)
    call.give_back()
    await asyncio.sleep(0.1)
    assert handovers(events)[-1] == "talking" and not task.done()  # it could not come back
    FakeLive.fail = False
    call.give_back()
    await asyncio.sleep(0.1)
    assert handovers(events)[-1] == "" and not task.done()


async def test_without_the_owner_a_lost_model_ends_the_call(both):
    call, line, owner, events, task = both
    call.take_over()
    FakeLive.fail = True
    FakeLive.made[0].lost.set_result("gone")
    await asyncio.sleep(0.1)
    owner.ended.set_result("rejected")
    assert (await asyncio.wait_for(task, 1))["reason"] == "model-lost"


async def test_a_session_lost_while_the_owner_talks_is_replaced(both, monkeypatch):
    call, line, owner, events, task = await talking(both, monkeypatch)
    FakeLive.made[0].lost.set_result("gone")
    await asyncio.sleep(0.1)
    new = FakeLive.made[1]
    assert "Say nothing at all" in new.told[0][1] and handovers(events)[-1] == "talking"
    new.words("input", "もしもし。")
    assert call.transcript.segments[-1].text == "もしもし。"


async def test_the_rest_of_a_sentence_is_no_announcement(both, monkeypatch):
    call, line, owner, events, task = both
    monkeypatch.setattr(call_module, "JOIN_PAUSE", 0.1)
    monkeypatch.setattr(call_module, "ANNOUNCED", 5)
    live = FakeLive.made[0]
    live.play.put(AI * 10)
    await asyncio.sleep(0.08)
    owner.answered.set()
    call.take_over()
    await asyncio.sleep(0.45)
    assert handovers(events) == ["ringing"]
    live.play.put(AI * 10)
    await asyncio.sleep(0.45)
    assert handovers(events) == ["ringing", "talking"]


async def test_listening_to_a_recording_reaches_nobody(both, monkeypatch):
    call, line, owner, events, task = both
    FakeLive.made[0].words("input", "順番におつなぎします。")
    FakeLive.made[0].decide(who="hold")
    call.take_over()
    owner.answered.set()
    await asyncio.sleep(0.1)
    assert handovers(events) == ["ringing", "talking"]
    line.ended.set_result("remote")
    assert not (await asyncio.wait_for(task, 1))["talked"]


async def test_the_recording_counts_more_than_the_code_the_exchange_gives_up_with(rig):
    call, line, _, task = rig
    line.early.set()
    line.sound = tone(180, 360, 540, 900, 1400, 2300, n=1)[0]
    await asyncio.sleep(0.5)
    live = FakeLive.made[-1]
    live.words("input", "ただいま回線が混み合っております。")
    live.decide(who="announcement", over="busy", stay=0.0)
    await asyncio.sleep(0.05)
    line.ended.set_result("unreachable")
    assert (await asyncio.wait_for(task, 1))["reason"] == "busy"


def test_a_recording_in_a_loop_is_noticed():
    from hedy_agent.transcript import Transcript
    t = Transcript(lambda e: None, None)
    once = "大変申し訳ありませんが、ただいま回線が混み合っております。恐れ入りますが、しばらく経ってからおかけ直しください。"
    t.add("callee", once, 0, 0)
    assert not t.repeats("callee")
    t.add("callee", "大変申し訳ありませんがただいま回線が混み合っております", 0, 1)  # not closed yet, and punctuated in another way
    assert t.repeats("callee") and not t.repeats("assistant")


async def test_the_owner_sees_what_to_say(both, monkeypatch):
    call, line, owner, events, task = both
    monkeypatch.setattr(call_module, "JOIN_MAX", 0.02)
    asked = []

    async def prompter(said, notes, shown, before):
        asked.append(([s.text for s in said], shown))
        await asyncio.sleep(0.03)
        if len(asked) == 2:
            raise TimeoutError  # one that fails changes nothing
        return None if len(asked) == 3 else [{"say": f"{len(asked)}", "read": "", "means": ""}]
    call._prompter = prompter
    cues = lambda: [e["lines"][0]["say"] for e in events if e["type"] == "cue"]
    FakeLive.made[0].words("input", "はい、総務課です。")
    await asyncio.sleep(0.05)
    assert asked == []  # the assistant is still talking
    call.take_over()
    await asyncio.sleep(0.05)
    assert cues() == ["1"]  # before they pick up
    owner.answered.set()
    await asyncio.sleep(0.1)
    assert handovers(events) == ["ringing", "talking"] and len(asked) == 2
    FakeLive.made[0].words("input", "ご用件は何でしょうか。")
    await asyncio.sleep(0.05)
    FakeLive.made[0].words("input", "もしもし、聞こえますか。")
    FakeLive.made[0].words("input", "もしもし、もしもし。")
    await asyncio.sleep(0.1)
    assert cues()[0] == "1" and len(cues()) == 2 and asked[-1][1] == [{"say": "1", "read": "", "means": ""}]
    assert asked[-1][0][-1] == "もしもし、もしもし。"
    n = len(asked)
    call.give_back()
    await asyncio.sleep(0.1)
    FakeLive.made[-1].words("input", "はい、わかりました。")
    await asyncio.sleep(0.05)
    assert handovers(events)[-1] == "" and len(asked) == n and call._cue == []


@pytest.mark.parametrize("cancelled", [False, True])
async def test_a_hand_over_that_failed_does_not_keep_the_callee_from_the_owner(both, cancelled):
    call, line, owner, events, task = both
    live = FakeLive.made[0]
    call.take_over()
    await asyncio.sleep(0.05)
    if cancelled:
        call.give_back()
    else:
        owner.ended.set_result("rejected")  # by the phone, not by the owner
    await asyncio.sleep(0.05)
    assert ("Never say that they cannot come" in live.told[-1][1]) is not cancelled
    live.tool("put_through", "c2")
    assert "ringing" in live.results[-1][1]["status"] and handovers(events) == ["ringing", "", "ringing"] and events[-1]["by"] == "callee"


async def test_a_line_for_an_earlier_moment_does_not_replace_one_being_read(both, monkeypatch):
    call, line, owner, events, task = both
    go, asked = asyncio.Event(), []
    monkeypatch.setattr(call_module, "JOIN_MAX", 0.02)
    call.take_over()
    owner.answered.set()
    await asyncio.sleep(0.1)
    call._cue, call._cue_at = [{"say": "0", "read": "", "means": ""}], time.monotonic()

    async def prompter(said, notes, shown, before):
        asked.append(len(said))
        n = len(asked)
        await go.wait()
        return [{"say": str(n), "read": "", "means": ""}]
    call._prompter = prompter
    call._prompt()
    await asyncio.sleep(0.02)
    FakeLive.made[0].words("input", "お電話番号をお願いします。")
    await asyncio.sleep(0.02)
    go.set()
    await asyncio.sleep(0.05)
    assert [e["lines"][0]["say"] for e in events if e["type"] == "cue"] == ["2"]
    go.clear()
    FakeLive.made[0].words("input", "もしもし、聞こえますでしょうか。")
    await asyncio.sleep(0.02)
    call.give_back()
    go.set()
    await asyncio.sleep(0.05)
    assert len([e for e in events if e["type"] == "cue"]) == 1 and call._cue == []


@pytest.mark.parametrize("text, news", [("かしこまりました。少々お待ちください。", False), ("はい、承知いたしました。", False), ("お電話番号をお願いします。", True), ("少々お待ちください、担当の者に代わります。", True)])
def test_an_acknowledgement_is_nothing_to_answer(text, news):
    import re
    from hedy_agent.text import ACKNOWLEDGED
    assert (ACKNOWLEDGED.fullmatch(re.sub(r"\W", "", text)) is None) is news


async def test_the_owner_listens_and_steps_in_at_once(both):
    call, line, owner, events, task = both
    live, ear = FakeLive.made[0], OwnersPhone()
    ear.answered.set()
    ear.sound, line.sound = OWNER, CALLEE
    call.listen(ear)
    live.play.put(AI * 3)
    for _ in range(30):  # a short yes into its words
        await asyncio.sleep(0.02)
        if AI in line.out:
            break
        line.sound = SILENCE
    line.sound = CALLEE
    await asyncio.sleep(0.1)
    assert CALLEE in ear.out and line.out and OWNER not in line.out  # hears both, is not heard
    assert any(f not in (CALLEE, AI, SILENCE) for f in ear.out)  # both at the same time
    before = len(live.told)
    assert call.take_over() == ""
    assert handovers(events) == ["talking"] and not any("少々お待ち" in t for _, t in live.told[before:])
    line.out.clear()
    await asyncio.sleep(0.06)
    assert line.out and set(line.out) == {OWNER} and not owner.hung  # from the next frame on
    call.give_back()
    await asyncio.sleep(0.15)
    assert handovers(events) == ["talking", "returning", ""] and not ear.ended.done()
    line.out.clear(), ear.out.clear()
    await asyncio.sleep(0.05)
    assert OWNER not in line.out and CALLEE in ear.out  # goes on listening
    await ear.hangup()
    await asyncio.sleep(0.05)
    assert not task.done()  # which does not end the call


async def test_a_listening_owner_is_asked_instead_of_rung(both, monkeypatch):
    call, line, owner, events, task = both
    live, ear, rung = FakeLive.made[0], OwnersPhone(), []

    async def ring():
        rung.append(1)
        return owner
    call._ring_owner = ring
    ear.answered.set()
    call.listen(ear)
    live.tool("put_through")
    await asyncio.sleep(0.05)
    assert handovers(events) == ["ringing"] and events[-1]["by"] == "callee" and not rung and OWNER not in line.out
    call.take_over()
    assert handovers(events) == ["ringing", "talking"]
    call.give_back()
    await asyncio.sleep(0.1)
    monkeypatch.setattr(call_module, "RING_OWNER", 0.05)
    FakeLive.made[-1].words("input", "ご本人様は？")
    FakeLive.made[-1].tool("put_through", "c2")
    await asyncio.sleep(0.12)
    assert handovers(events)[-2:] == ["ringing", ""] and not ear.ended.done() and not rung


async def test_a_ringing_phone_is_given_up_when_the_owner_steps_in_as_a_listener(both):
    call, line, owner, events, task = both
    call.take_over()
    await asyncio.sleep(0.05)
    ear = OwnersPhone()
    ear.answered.set()
    call.listen(ear)
    call.take_over()
    await asyncio.sleep(0.05)
    assert handovers(events) == ["ringing", "talking"] and owner.hung and not ear.hung
    await ear.hangup()
    assert await asyncio.wait_for(task, 1)  # hanging up while on the line ends the call, as before


def ear(sound=OWNER):
    line = OwnersPhone()
    line.answered.set()
    line.sound = sound
    return line


async def test_an_empty_screen_gets_the_first_line_that_is_found(both):
    call, line, owner, events, task = both

    async def prompter(said, notes, shown, before):
        await asyncio.sleep(0.05)
        return [{"say": said[-1].text if said else "", "read": "", "means": ""}]
    call._prompter = prompter
    call.take_over()
    for n in range(8):  # the talk goes on faster than a line can be found
        FakeLive.made[0].words("input", f"{n}番目のご質問ですが、いかがでしょうか。")
        await asyncio.sleep(0.03)
    assert any(e["type"] == "cue" for e in events)


async def test_the_first_words_after_a_queue_bring_a_new_line(both):
    call, line, owner, events, task = both

    async def prompter(said, notes, shown, before):
        return [{"say": said[-1].text, "read": "", "means": ""}]
    call._prompter, live = prompter, FakeLive.made[0]
    live.words("input", "順番におつなぎします。")
    live.decide(who="hold", open=0.0, stay=0.9)
    call.listen(ear())
    call.take_over()
    await asyncio.sleep(0.05)
    live.words("input", "お待たせしました、総務課です。ご用件をお願いします。")  # the words come first, then who it is
    await asyncio.sleep(0.05)
    live.decide(who="person", open=0.95)
    await asyncio.sleep(0.05)
    assert call._cue[0]["say"] == "ご用件をお願いします。"


async def test_the_owner_calls_in_anew_while_they_talk(both):
    call, line, owner, events, task = both
    old, new = ear(), ear()
    call.listen(old)
    call.take_over()
    await asyncio.sleep(0.05)
    call.listen(new)  # what the desk does with a second line
    await old.hangup()
    line.out.clear()
    await asyncio.sleep(0.1)
    assert not task.done() and not line.hung and OWNER in line.out


async def test_the_phone_rings_if_a_wanted_listener_drops_off(both):
    call, line, owner, events, task = both
    rung = []

    async def ring():
        rung.append(1)
        return owner
    call._ring_owner = ring
    line_in = ear()
    call.listen(line_in)
    FakeLive.made[0].tool("put_through")
    await asyncio.sleep(0.05)
    assert not rung
    await line_in.hangup()
    await asyncio.sleep(0.1)
    assert rung and call.handover == "ringing"
    owner.answered.set()
    await asyncio.sleep(0.05)
    assert handovers(events)[-1] in ("ringing", "talking")


@pytest.mark.parametrize("why", ["cancelled", "broken"])
async def test_only_the_callees_wish_counts_as_missed(both, why, monkeypatch):
    monkeypatch.setattr(call_module, "MISSED_WAIT", 0)
    call, line, owner, events, task = both

    async def broken():
        raise OSError("PBX away")

    async def fine():
        return OwnersPhone()
    call._ring_owner = broken if why == "broken" else fine
    for _ in range(3):
        call.take_over()
        await asyncio.sleep(0.03)
        if why == "cancelled":
            call.give_back()
        await asyncio.sleep(0.03)
    call._ring_owner = fine
    live = FakeLive.made[0]
    for n in range(2):
        live.tool("put_through", f"c{n}")
        assert "ringing" in live.results[-1][1]["status"]
        await asyncio.sleep(0.03)
        call.give_back()
        await asyncio.sleep(0.03)
    live.tool("put_through", "c9")
    assert "error" in live.results[-1][1]


@pytest.mark.parametrize("comes", [True, False])
async def test_a_listener_can_step_in_when_the_assistant_is_gone(both, monkeypatch, comes):
    monkeypatch.setattr(call_module, "RING_OWNER", 0.3)
    call, line, owner, events, task = both
    call.listen(ear())

    async def fail(self):
        raise LiveError("no credit")
    monkeypatch.setattr(FakeLive, "start", fail)
    FakeLive.made[0].lost.set_result("x")
    await asyncio.sleep(0.15)
    assert not task.done() and events[-1] == {"type": "handover", "state": "ringing", "by": "callee"}
    if comes:
        assert call.take_over() == ""
        line.out.clear()
        await asyncio.sleep(0.4)
        assert not task.done() and OWNER in line.out
    else:
        await asyncio.sleep(0.4)
        assert task.result()["reason"] == "model-lost" and line.hung


async def test_given_back_in_a_queue_the_assistant_stays_silent(both):
    call, line, owner, events, task = both
    call.listen(ear())
    live = FakeLive.made[0]
    live.words("input", "ただいま電話が混み合っております。")
    live.decide(who="hold", open=0.0, stay=0.9)
    call.take_over()
    await asyncio.sleep(0.05)
    call.give_back()
    await asyncio.sleep(0.1)
    assert "completely silent" in FakeLive.made[-1].told[0][1]


async def wished(call, live, text="ご本人様に代わっていただけますか。"):
    live.words("input", text)
    live.decide(who="person", open=0.9, wants=0.95)
    await asyncio.sleep(0.6)


async def test_each_time_the_callee_asks_the_owner_is_put_through(both, monkeypatch):
    """The model once promised a call later instead, after the owner had been on the line and had said nothing."""
    monkeypatch.setattr(call_module, "JOIN_PAUSE", 0.02)
    monkeypatch.setattr(call_module, "ANNOUNCE_AFTER", 0.05)
    call, line, owner, events, task = both
    call.listen(ear())
    live = FakeLive.made[0]
    await wished(call, live)
    assert handovers(events) == ["ringing"] and next(e for e in events if e["type"] == "handover")["by"] == "callee"
    assert "nothing to delegate" in live.told[-1][1]
    await asyncio.sleep(0.1)
    assert sum("nothing to delegate" in t for _, t in live.told) == 2  # it had said nothing to them by itself
    live.tool("put_through")
    assert "nothing to do" in live.results[-1][1]["status"]
    assert call.take_over() == ""
    await asyncio.sleep(0.05)
    call.give_back()
    await asyncio.sleep(0.1)
    live = FakeLive.made[-1]
    assert "not a word was heard" in live.told[0][1] and "Do not say that they will call" in live.told[0][1]
    live.tool("put_through", "c2")
    assert "just handed the call back" in live.results[-1][1]["error"] and handovers(events)[-1] == ""
    await wished(call, live, "ご本人様からお話しいただけますか。")
    assert handovers(events) == ["ringing", "talking", "returning", "", "ringing"]


async def test_an_owner_who_has_spoken_is_not_said_to_be_silent(both):
    call, line, owner, events, task = both
    call.listen(ear())
    call.take_over()
    FakeEars.made[0].on_words("はい、田中です。")
    call.give_back()
    await asyncio.sleep(0.1)
    assert "has talked with the callee" in FakeLive.made[-1].told[0][1]


async def test_an_owner_who_did_not_come_twice_is_not_rung_again(both):
    call, line, owner, events, task = both
    call._missed = 2
    await wished(call, FakeLive.made[0])
    assert handovers(events) == []


async def test_an_owner_who_declines_is_not_rung_again_at_once(both, monkeypatch):
    call, line, owner, events, task = both

    async def ring():
        return OwnersPhone()
    call._ring_owner = ring
    live = FakeLive.made[0]
    await wished(call, live)
    call.give_back()
    await asyncio.sleep(0.05)
    await wished(call, live, "では、ご本人様からお電話いただけますか。")
    live.tool("put_through")
    assert "agree on when they will call" in live.results[-1][1]["error"] and handovers(events) == ["ringing", ""]
    monkeypatch.setattr(call_module, "MISSED_WAIT", 0)
    await wished(call, live, "やはりご本人様に代わってください。")
    assert handovers(events) == ["ringing", "", "ringing"]


async def test_the_model_learns_that_the_owner_does_not_come_any_more(both, monkeypatch):
    monkeypatch.setattr(call_module, "MISSED_WAIT", 0)
    call, line, owner, events, task = both
    live = FakeLive.made[0]
    for _ in range(2):
        await wished(call, live)
        call.give_back()
        await asyncio.sleep(0.05)
    for _ in range(2):
        await wished(call, live)
    assert sum("not rung any more" in t for _, t in live.told) == 1 and handovers(events)[-1] == ""
    call.listen(ear())  # but they come by themselves
    call.take_over()
    call.give_back()
    await asyncio.sleep(0.1)
    await wished(call, FakeLive.made[-1])
    assert handovers(events)[-1] == "ringing"


async def test_an_owner_whose_words_are_not_written_yet_was_heard(both):
    call, line, owner, events, task = both
    call.listen(ear())
    call.take_over()
    await asyncio.sleep(0.5)
    call.give_back()
    await asyncio.sleep(0.1)
    told = FakeLive.made[-1].told[0][1]
    assert "was not written down" in told and "not a word" not in told


def test_the_owners_words_are_written_down_with_the_names_of_the_call():
    from hedy_agent.ears import hints
    b = BRIEF.model_copy(update={"language": "Japanese", "owner_name": "田中 美咲（たなか みさき）", "facts": ["受付番号「大特12」", "寄出了退货单（返品届）"]})
    found = hints(b)
    assert found["languages"] == ["ja"] and {"田中 美咲", "たなか みさき", "大特12", "返品届"} <= set(found["keywords"])
    assert "languages" not in hints(b.model_copy(update={"language": "Klingon"}))


def test_the_assistants_sentence_is_not_shown_to_the_owner():
    from hedy_agent.text import ASSISTANTS
    assert ASSISTANTS.search("本人に代わります。") and ASSISTANTS.search("本人にお代わりしました") and not ASSISTANTS.search("お電話代わりました、田中です。")


async def test_a_mere_yes_does_not_ring_the_owner(both):
    call, line, owner, events, task = both
    live = FakeLive.made[0]
    for said in ("はい。", "はい、お待ちしております。", "かしこまりました"):
        live.words("output", "必要でしたら、すぐ本人に代わります。")
        await wished(call, live, said)
    assert handovers(events) == []
    live.words("output", "本人に代わりましょうか。")
    await wished(call, live, "はい、お願いします。")
    assert handovers(events) == ["ringing"]


async def test_a_yes_after_the_wish_does_not_take_it_back(both):
    call, line, owner, events, task = both
    live = FakeLive.made[0]
    live.words("input", "ご本人様に代わっていただけますか。")
    live.decide(who="person", open=0.9, wants=0.95)
    live.words("output", "はい、")
    live.words("input", "はい")
    live.decide(who="person", open=0.1, wants=0.0)
    await asyncio.sleep(0.6)
    assert handovers(events) == ["ringing"]


MORE = {"who": "person", "open": 0.0, "more": 0.99, "aloud": 0.0, "wait": 0.0}


async def told_who_calls(live):
    live.words("output", "AIアシスタントです。返品届の件で伺います。")
    live.decide(disclosed=0.99, goodbye=0.0, checking=0.0)
    live.play.put(AI * 5)
    await asyncio.sleep(0.5)


async def test_the_model_does_not_talk_into_an_explanation(both):
    call, line, owner, events, task = both
    live = FakeLive.made[0]
    await told_who_calls(live)
    line.out.clear()
    live.words("input", "まず、オンラインシステムにログインしていただいて")
    live.decide(**MORE)
    live.play.put(AI * 25)
    await asyncio.sleep(0.1)
    live.words("output", "失礼いたします。オンラインシステムですね")
    live.event({"type": "decision.event", "source_event_id": f"e{FakeLive.n}", "source_event_type": "session.output_transcript.delta",
                "event": {"decision": {"answers": [{"name": "goodbye", "probability": 0.99}]}}})
    await asyncio.sleep(0.6)
    assert AI not in line.out and call.rules._goodbye_seq == 0
    live.words("input", "配送状況の照会から")
    live.decide(**MORE)
    await asyncio.sleep(0.1)
    assert any("オンラインシステムですね" in text for channel, text in live.told if channel == "thinking")
    assert not any("ですね" in e.get("text", "") for e in events if e["type"] in ("text", "partial"))
    live.words("input", "以上です。")
    live.decide(**MORE | {"more": 0.0})
    live.play.put(SILENCE * 20 + AI * 5)
    await asyncio.sleep(0.6)
    assert AI in line.out


async def test_what_was_held_back_is_written_down_once_it_is_heard(both, monkeypatch):
    monkeypatch.setitem(HOLD, "more", 0.4)
    call, line, owner, events, task = both
    live = FakeLive.made[0]
    await told_who_calls(live)
    live.words("input", "本日は終了しておりまして、")
    live.decide(**MORE)
    line.out.clear()
    live.play.put(AI * 5)
    await asyncio.sleep(0.1)
    live.words("output", "明日は何時からですか。")
    assert AI not in line.out
    await asyncio.sleep(0.5)
    assert line.out.count(AI) == 5 and [e["text"] for e in events if e["type"] == "text"][-1] == "明日は何時からですか。"


async def test_the_owners_lines_stay_while_the_callee_explains(both, monkeypatch):
    call, line, owner, events, task = both
    live, asked = FakeLive.made[0], []

    async def prompter(said, notes, shown, before):
        asked.append(said[-1].text)
        return [{"say": f"{len(asked)}", "read": "", "means": ""}]

    call._prompter = prompter
    call.listen(owner)
    call.take_over()
    await asyncio.sleep(0.05)
    n = len(asked)
    live.words("input", "まず、窓口で書類を出していただいて、")
    live.decide(**MORE)
    live.words("input", "それから番号札を取っていただいて。")
    live.decide(**MORE)
    await asyncio.sleep(0.1)
    before = len(asked)
    live.words("input", "以上ですが、ご質問はありますか。")
    live.decide(**MORE | {"more": 0.0})
    await asyncio.sleep(0.1)
    assert before <= n + 1 and asked[-1] == "以上ですが、ご質問はありますか。"


def test_what_was_said_since_somebody_else_spoke():
    from hedy_agent.transcript import Transcript
    t = Transcript(lambda e: None, None)
    t.add("callee", "はい。", 0, 0)  # too short to be a line of its own yet
    t.add("assistant", "必要でしたら、本人に代わります。", 0, 1)
    assert t.since("callee") == ""
    t.add("callee", "はい、お待ち", 0, 1.1)
    t.add("callee", "しております。", 0, 1.2)
    assert t.since("callee") == "はい、お待ちしております。"
    t.add("assistant", "お待たせ", 0, 2)
    assert t.since("callee") == ""


async def test_the_first_line_for_the_owner_is_always_the_same():
    from hedy_agent.text import prompter
    from hedy_agent.transcript import Segment

    class Client:  # a model that must not be asked yet
        asked = 0

        @property
        def responses(self):
            Client.asked += 1
            raise RuntimeError("asked")

    said = [Segment(1, "callee", "ご本人に代わっていただけますか。", 0), Segment(2, "assistant", "今、本人に代わります。", 0), Segment(3, "callee", "はい、お待ちします。", 0)]
    cue = prompter(Config(), Client(), ME, BRIEF.model_copy(update={"owner_name": "田中 太郎（たなか たろう）"}))
    lines = await cue(said, [], [])
    assert [(x["say"], x["read"]) for x in lines] == [("お電話代わりました、田中 太郎です。", "おでんわ かわりました、たなか たろう です。")] and "田中" in lines[0]["means"]
    assert await cue(said, [], lines) is None and Client.asked == 0
    for more in ([Segment(4, "owner", "お電話代わりました", 0)], [Segment(n, "callee", "もしもし、お名前は", 0) for n in (4, 5, 6)]):
        with pytest.raises(RuntimeError):
            await cue(said + more, [], lines)


async def test_a_line_for_the_owner_goes_when_it_no_longer_fits():
    from hedy_agent.text import Cue, CueLine, prompter
    from hedy_agent.transcript import Segment
    said = [Segment(1, "callee", "ご本人様ですか。", 0), Segment(2, "owner", "はい、本人です。", 0), Segment(3, "callee", "少々お待ちください。", 0)]
    answers = []

    class Client:
        class responses:
            async def parse(**kw):
                return NS(output_parsed=answers.pop(0))
    line = lambda say: CueLine(say=say, read="", means="")
    cue = prompter(Config(), Client(), ME, BRIEF)
    shown = [line("はい、本人です。").model_dump()]
    for found, expected in ((Cue(lines=[]), []), (Cue(lines=[line("はい、本人です。")]), None), (None, None), (Cue(lines=[line("今、本人に代わります。")]), None),
                            (Cue(lines=[line("今、本人に代わります。"), line("はい。")]), [line("はい。").model_dump()])):
        answers.append(found)
        assert await cue(said, [], shown) == expected
    answers.append(Cue(lines=[]))
    assert await cue(said, [], []) is None  # empty already


def on_screen(events):
    return ["".join(x["say"] for x in e["lines"]) for e in events if e["type"] == "cue"]


async def with_a_screen(both, monkeypatch, answer):
    """The owner is on the line; `answer` gives the lines for the screen from what was said last."""
    call, line, owner, events, task = both
    monkeypatch.setattr(call_module, "JOIN_MAX", 0.02)
    asked = []

    async def prompter(said, notes, shown, before):
        asked.append((said[-1].text if said else "", before, call.handover))
        await asyncio.sleep(0.01)
        lines = answer(said[-1].text if said else "", shown)
        return None if lines is None else [{"say": x, "read": "", "means": ""} for x in lines]
    call._prompter = prompter
    call.take_over()
    await asyncio.sleep(0.05)
    owner.answered.set()
    await asyncio.sleep(0.1)
    assert handovers(events)[-1] == "talking"
    return call, FakeLive.made[0], events, asked


async def test_the_screen_is_cleared_when_the_owner_is_asked_to_wait(both, monkeypatch):
    call, live, events, asked = await with_a_screen(both, monkeypatch, lambda last, shown: [] if "お待ち" in last else ["番号です。"])
    call._cue_at -= 10
    live.words("input", "少々お待ちください。")
    live.decide(who="person", wait=0.95)
    await asyncio.sleep(0.15)  # at once, not when their pause is over
    assert on_screen(events) == ["番号です。", ""] and call._cue == []


async def test_announcements_leave_the_screen_empty_and_a_person_fills_it(both, monkeypatch):
    call, live, events, asked = await with_a_screen(both, monkeypatch, lambda last, shown: ["はい。"])
    call._owner_words("はい、本人です。")
    live.words("input", "おつなぎします。")
    live.decide(who="hold", open=0.0, wait=0.9)
    await asyncio.sleep(0.05)
    n = len(asked)
    for _ in range(3):
        live.words("input", "ただいま大変混み合っております。")
        live.decide(who="hold", open=0.0, wait=0.1)
        await asyncio.sleep(0.05)
    assert on_screen(events)[-1] == "" and len(asked) <= n + 1
    n = len(asked)
    live.words("input", "お待たせしました、佐藤です。")
    live.decide(who="person", open=0.5, wait=0.0)
    await asyncio.sleep(0.05)
    assert on_screen(events)[-1] == "はい。" and len(asked) > n


async def test_a_line_stays_while_the_owner_stops_for_breath(both, monkeypatch):
    monkeypatch.setattr(call_module, "CUE_READ", 2.0)
    call, live, events, asked = await with_a_screen(both, monkeypatch, lambda last, shown: [] if "完了" in last else [last])
    call._cue_at -= 10
    live.words("input", "ご質問は。")
    await asyncio.sleep(0.05)
    assert on_screen(events)[-1] == "ご質問は。"
    call._owner_words("返品の処理が完了したことは")  # and a breath of more than a second
    await asyncio.sleep(1.6)
    assert asked[-1][0] == "返品の処理が完了したことは" and on_screen(events)[-1] == "ご質問は。"
    await asyncio.sleep(0.6)
    assert on_screen(events)[-1] == ""


async def test_the_introduction_stays_until_the_owner_has_spoken(both, monkeypatch):
    from hedy_agent.text import Cue, prompter as real
    call, line, owner, events, task = both
    monkeypatch.setattr(call_module, "JOIN_MAX", 0.02)
    asked = []

    class Client:
        class responses:
            async def parse(**kw):
                asked.append(kw["input"])
                return NS(output_parsed=Cue(lines=[]))
    call._prompter = real(Config(), Client(), ME, BRIEF)
    call.take_over()
    for w in ("はい。", "わかりました。", "あ、すみません。", "担当の佐藤です。", "もしもし。"):
        FakeLive.made[0].words("input", w)
        await asyncio.sleep(0.02)
    first = on_screen(events)
    owner.answered.set()
    await asyncio.sleep(0.1)
    FakeLive.made[0].words("input", "はい、もしもし。")
    await asyncio.sleep(0.05)
    assert handovers(events)[-1] == "talking" and on_screen(events) == first and "代わりました" in first[0] and asked == []


def frame_at(amplitude):
    return linear(([amplitude] * 8 + [-amplitude] * 8) * (SAMPLES // 16))


def test_a_faint_callee_is_brought_up_for_the_owner():
    louder, heard = Loudness(), lambda a: level(louder(frame_at(a)))
    for _ in range(100):
        assert heard(4000) == level(frame_at(4000))  # the menu: loud enough
    officer = []
    for _ in range(150):  # 30 s, with the pauses of speech
        officer += [heard(300) for _ in range(7)]
        assert heard(10) < 50
    assert officer[0] == level(frame_at(300)) and 900 < officer[-1] <= 1250  # 12 dB at most
    assert all(b <= a * 1.35 for a, b in zip(officer, officer[1:]))  # never a jump
    for _ in range(500):
        louder(SILENCE)
    assert louder(SILENCE) == SILENCE and heard(300) == officer[-1]  # a pause changes nothing
    assert heard(20000) == level(frame_at(20000)) and heard(4000) < 1.8 * 4000  # somebody loud: nothing is cut off
    for _ in range(100):
        heard(4000)
    assert heard(4000) == level(frame_at(4000))
    louder = Loudness()
    for _ in range(1500):
        assert louder(frame_at(80)) == frame_at(80)  # the noise of a room is no voice


async def test_what_the_owner_hears_is_louder_and_the_rest_is_not(both):
    call, line, owner, events, task = both
    seen = []
    call._louder = lambda frame: seen.append(frame) or b"L" * len(frame)
    call.take_over()
    owner.answered.set()
    await asyncio.sleep(0.1)
    n, m = len(seen), len(owner.out)
    await asyncio.sleep(0.1)
    assert owner.out[-1] == b"L" * FRAME and b"L" * FRAME not in line.out and b"L" * FRAME not in FakeLive.made[0].audio_in
    assert abs((len(seen) - n) - (len(owner.out) - m)) <= 1  # once for each frame


async def test_what_is_said_while_the_owner_rings_is_written_down(both):
    call, line, owner, events, task = both
    live = FakeLive.made[0]
    await told_who_calls(live)
    live.words("input", "ご本人様に代わっていただきたいのですが、")
    live.decide(**MORE | {"more": 0.7, "wants": 0.9})
    await asyncio.sleep(0.6)
    assert handovers(events) == ["ringing"]
    live.words("output", "今、本人に代わりますので、少々お待ちください。")
    assert any("本人に代わります" in e["text"] for e in events if e["type"] in ("text", "partial")) and not any("did not reach them" in t for _, t in live.told)


async def test_a_yes_is_judged_by_what_was_said_when_it_came(both):
    call, line, owner, events, task = both
    live = FakeLive.made[0]
    live.words("output", "必要でしたら、すぐ本人に代わります。")
    live.words("input", "はい")
    said = f"e{FakeLive.n}"
    live.words("output", "まず返品届の件ですが、")
    live.event({"type": "decision.event", "source_event_id": said, "event": {"decision": {"answers": [{"name": "who", "choice": "person"}, {"name": "wants", "probability": 0.8}]}}})
    await asyncio.sleep(0.6)
    assert handovers(events) == []


@pytest.mark.parametrize("score, rings", [(0.2, False), (0.9, True), (None, True)])
async def test_after_a_hand_over_a_wish_is_judged_by_what_was_said_since(both, score, rings):
    call, line, owner, events, task = both
    live, asked = FakeLive.made[0], []

    class Decisions:
        async def create(self, **kw):
            asked.append(kw)
            if score is None:
                raise OSError("no answer")
            return NS(answers=[NS(name="wants", probability=score), NS(name="refuses"), NS(name="accepts", probability=0.0)])

    await told_who_calls(live)
    live.words("input", "ご本人に代わっていただけますか")
    live.decide(who="person", open=0.9, wants=0.95)
    await asyncio.sleep(0.6)
    assert handovers(events) == ["ringing"] and not asked  # the first wish is taken at its word
    owner.answered.set()
    live.words("output", "今、本人に代わりますので、少々お待ちください。")
    await asyncio.sleep(1.8)
    assert handovers(events) == ["ringing", "talking"]
    call.give_back()
    await asyncio.sleep(0.3)
    assert handovers(events)[-1] == ""
    call._client = NS(decisions=Decisions())
    new = FakeLive.made[-1]
    new.words("output", "アシスタントに戻りました。")
    new.words("input", "右上の痛みもご一緒に拝見しますね")
    new.decide(who="person", open=0.5, wants=0.95)
    await asyncio.sleep(0.8)
    assert handovers(events).count("ringing") == 1 + rings
    assert [m["content"] for m in asked[0]["input"]] == ["アシスタントに戻りました。", "右上の痛みもご一緒に拝見しますね"] and "田中" in str(asked[0]["questions"])


async def test_the_phone_of_an_owner_who_ends_the_call_stays_silent(both):
    call, line, owner, events, task = both
    live, going = FakeLive.made[0], asyncio.Event()

    class Decisions:
        async def create(self, **kw):
            await going.wait()
            return NS(answers=[NS(name="wants", probability=0.99)])

    await told_who_calls(live)
    call._client, call._handed = NS(decisions=Decisions()), 0
    live.words("input", "ご本人に代わっていただけますか")
    live.decide(who="person", open=0.9, wants=0.95)
    await asyncio.sleep(0.6)
    call.bye()
    going.set()
    await asyncio.sleep(0.2)
    assert handovers(events) == []


async def test_the_floor_is_theirs(both):
    call, line, owner, events, task = both
    live = FakeLive.made[0]
    await told_who_calls(live)
    await asyncio.sleep(0.6)
    live.play.put(AI * 250)
    live.words("output", "来週の予約を変えていただきたくて、")
    for _ in range(100):
        await asyncio.sleep(0.02)
        if AI in line.out:
            break
    await asyncio.sleep(1.1)
    line.sound = CALLEE
    await asyncio.sleep(1.2)
    said = line.out.count(AI)
    line.sound = SILENCE
    await asyncio.sleep(0.3)
    assert 60 < said < 200 and line.out.count(AI) == said  # the rest is dropped
    assert [e["text"] for e in events if e.get("which") == "their-floor"] == ["来週の予約を変えていただきたくて、"]
    assert any(channel == "thinking" and "来週の予約" in text for channel, text in live.told)


async def test_a_reply_replaces_what_they_have_talked_past(both):
    call, line, owner, events, task = both
    live, reply = FakeLive.made[0], b"\x11" * FRAME
    line.sound = CALLEE
    await asyncio.sleep(0.3)
    live.words("output", "田中の代理のAIアシスタントです。")
    live.decide(disclosed=0.99, goodbye=0.0, checking=0.0)
    live.play.put(AI * 50)
    await asyncio.sleep(1.2)
    assert call.rules.disclosed and AI not in line.out
    line.sound = SILENCE
    await asyncio.sleep(1.1)
    live.words("output", "はい、木曜の件です。")
    live.play.put(reply * 40)
    await asyncio.sleep(1.2)
    assert AI not in line.out and line.out.count(reply) == 40
    assert [e["text"] for e in events if e.get("which") == "their-floor"] == ["田中の代理のAIアシスタントです。"]
    live.decide(disclosed=0.99, goodbye=0.0, checking=0.0)  # the score is about all that the model has said
    assert not call.rules.disclosed
    live.words("output", "AIアシスタントです。")
    live.decide(disclosed=0.99, goodbye=0.0, checking=0.0)
    assert call.rules.disclosed
    live.lost.set_result("gone")
    await asyncio.sleep(0.3)
    assert "田中の代理のAIアシスタントです。" in FakeLive.made[-1].session["input"][-1]["content"][0]["text"]


async def test_it_begins_when_the_callee_has_greeted(rig):
    call, line, events, task = rig
    live = FakeLive.made[0]
    line.answered.set()
    await asyncio.sleep(0.05)
    live.words("input", "はい、みどり歯科です。")
    live.decide(who="person", open=0.9)
    await asyncio.sleep(0.4)
    assert [t for _, t in live.told].count(call_module.prompts.greeted(BRIEF)) == 1
