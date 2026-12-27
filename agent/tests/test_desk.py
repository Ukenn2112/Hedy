"""The assistant behind the app: what each message does, and what survives a restart."""

import asyncio
import json
import time
import uuid
from types import SimpleNamespace

import pytest

from hedy_agent import desk as desk_module, lessons, profile, text, voices
from hedy_agent.config import Config
from hedy_agent.desk import Desk
from hedy_agent.gateway import Gateway, Joiner, Pairing, parts
from hedy_agent.profile import Item
from hedy_agent.transcript import Segment
from test_profile import ME, FakeClient, changes, draft

J = str(uuid.UUID(int=1))
OUTCOME = {"status": "done", "summary": "订好了", "answers": [], "agreed": ["20:00"], "follow_ups": [], "about_owner": []}


class FakeCall:
    made = []

    def __init__(self, cfg, client, me, brief, dial, emit, translate, recorder, prepare, earlier="", ring_owner=None, prompter=None, detour=str, learned=()):
        self.earlier, self.ring_owner, self.learned = earlier, ring_owner, list(learned)
        self.brief, self.dial, self.emit, self.released, self.did = brief, dial, emit, [], []
        self.confirmed, self.more = True, {}
        self.transcript = SimpleNamespace(segments=[])
        self.over = asyncio.get_running_loop().create_future()
        self.listener, self.prepare = None, prepare
        FakeCall.made.append(self)

    def listen(self, line):
        self.listener = line

    async def run(self):
        self.emit({"type": "status", "status": "connected"})
        return {"reason": await self.over, "seconds": 5.0, "hangup_confirmed": self.confirmed} | self.more

    def says(self, n, words):
        self.transcript.segments.append(Segment(n, "callee", words, 0))
        self.emit({"type": "partial", "id": n, "side": "callee", "text": words[:2]})
        self.emit({"type": "text", "id": n, "side": "callee", "text": words})
        self.emit({"type": "translation", "id": n, "text": f"<{words}>"})

    def hangup(self, reason="owner"):
        self.over.set_result(reason)

    def __getattr__(self, name):
        if name.startswith("_"):
            raise AttributeError(name)
        return lambda *a: self.did.append((name, *a))


class FakePhone:
    made = []
    elsewhere = False

    def __init__(self, *a):
        self.dialed, self.started, self.stopped, self.answers = [], False, False, None
        FakePhone.made.append(self)

    async def start(self):
        self.started = True

    async def stop(self):
        self.stopped = True

    def moved(self):
        return self.elsewhere

    async def dial(self, number):
        assert self.started
        self.dialed.append(number)


@pytest.fixture
def rig(tmp_path, monkeypatch):
    for module in (desk_module, lessons, profile, voices):
        monkeypatch.setattr(module, "DATA", tmp_path)
    monkeypatch.setattr(desk_module, "Call", FakeCall)
    monkeypatch.setattr(desk_module, "SipPhone", FakePhone)
    monkeypatch.setattr(desk_module, "SimLine", lambda *a, **k: SimpleNamespace(dial="simulated"))
    async def nothing_learned(*a):
        raise TimeoutError
    monkeypatch.setattr(text, "menu", nothing_learned)
    FakeCall.made = []
    profile.save(ME)

    def make(*forms, **k):
        sent = []
        client = FakeClient(*forms, **k)
        return Desk(Config(sip_server="x", sip_user="x", sip_password="x"), client, sent.append), sent, client
    return make


def again(yes=True, reached=False):
    return text.Redial(reached=reached, again=yes, wait_seconds=0, why="线路繁忙")


def choose(desk, said="一直打，直到打通"):
    desk.on_message({"t": "ai.reply", "job": J, "question": desk.jobs[J].question["id"], "text": said})


async def settle():
    for _ in range(20):
        await asyncio.sleep(0)


def last(sent, t):
    return [m for m in sent if m["t"] == t][-1]


READY = dict(number="0312345678", number_source="https://x", needs_ok=["住址"], owner_questions=[
    {"question": "保险？", "why": "w", "suggestions": [], "required": False, "lasting": True}])


async def ready(rig, *forms):
    desk, sent, client = rig(draft(**READY), *forms, notes="TEL 03-1234-5678")
    desk.on_message({"t": "ai.new", "job": J, "request": "预约牙医"})
    assert last(sent, "ai.job")["phase"] == "planning"
    await settle()
    assert last(sent, "ai.job")["phase"] == "ready"
    return desk, sent, client


async def test_from_request_to_summary(rig):
    desk, sent, client = await ready(rig, draft(**READY), changes(items=[Item(label="保险", value="社保", ask_first=False)]), text.Outcome(**OUTCOME))
    job = last(sent, "ai.job")
    assert job["consent"] == [{"label": "住址", "value": "青葉1-2-3"}] and "needs_ok" not in job["brief"]
    assert FakeCall.made == []
    desk.on_message({"t": "ai.answer", "job": J, "answers": [{"q": "保险？", "a": "社保"}, {"q": "x", "a": " "}]})
    await settle()
    proposal = last(sent, "ai.changes")
    assert proposal["items"] == [{"label": "保险", "old": "", "new": "社保", "ask_first": False}]
    desk.on_message({"t": "ai.keep", "id": proposal["id"], "yes": True})
    assert [i["label"] for i in last(sent, "ai.me")["items"]] == ["过敏", "住址", "保险"]

    desk.on_message({"t": "ai.dial", "job": J, "before": 9e9, "number": "0312345678", "allow": [{"label": "住址", "value": "青葉1-2-3"}]})
    await settle()
    call = FakeCall.made[0]
    assert "住址: 青葉1-2-3" in call.brief.facts and call.dial != "simulated"
    call.says(1, "はい、歯科です")
    call.emit({"type": "question", "id": 1, "question": "几点？", "suggestions": ["10点"], "locked": ""})
    assert last(sent, "ai.job")["question"]["suggestions"] == ["10点"]
    assert last(sent, "ai.push")["kind"] == "question" and last(sent, "ai.push")["question"] == 1
    desk.on_message({"t": "ai.reply", "job": J, "question": 1, "text": "10点"})
    call.emit({"type": "owner", "kind": "answer", "text": "10点", "question": 1})
    assert "question" not in last(sent, "ai.job") and last(sent, "ai.job")["notes"][0]["text"] == "10点"
    for t in ("steer", "say"):
        desk.on_message({"t": f"ai.{t}", "job": J, "text": t})
    desk.on_message({"t": "ai.keys", "job": J, "digits": "1#"})
    desk.on_message({"t": "ai.bye", "job": J})
    assert call.did == [("answer", "10点", 1), ("steer", "steer"), ("say", "say"), ("keys", "1#"), ("bye",)]
    assert last(sent, "ai.lines")["items"] == [{"id": 1, "side": "callee", "text": "はい、歯科です", "at": 0.0, "translation": "<はい、歯科です>"}]
    call.over.set_result("finished")
    await settle()
    done = last(sent, "ai.job")
    assert done["phase"] == "done" and done["outcome"]["summary"] == "订好了" and "about_owner" not in done["outcome"]
    assert last(sent, "ai.push")["body"] == "订好了"
    assert last(sent, "ai.jobs")["items"][0]["status"] == "done"
    # The next plan knows about this call, but not what was released only for it.
    assert "0312345678" in profile.earlier_calls(ME)[0] and "订好了" not in profile.earlier_calls(ME)[0]

    again, sent, _ = rig()
    again.on_message({"t": "ai.sync", "device": "d1"})
    assert {m["t"] for m in sent} == {"ai.me", "ai.jobs"} and all(m["device"] == "d1" for m in sent)
    again.on_message({"t": "ai.open", "job": J, "device": "d1"})
    assert last(sent, "ai.job")["outcome"]["agreed"] == ["20:00"] and len(last(sent, "ai.lines")["items"]) == 1
    again.on_message({"t": "ai.dial", "job": J, "before": 9e9, "number": "0312345678"})
    assert "not possible" in last(sent, "ai.error")["message"] and len(FakeCall.made) == 1


@pytest.mark.parametrize("message", [
    {"number": "0399999999"}, {"number": ""}, {}, {"number": "03-1234-5678"}])
async def test_only_the_number_the_owner_saw_is_dialed(rig, message):
    desk, sent, _ = await ready(rig)
    desk.on_message({"t": "ai.dial", "job": J, "before": 9e9} | message)
    await settle()
    assert FakeCall.made == [] and sent[-1]["t"] == "ai.error" and desk.jobs[J].phase == "ready"


async def test_the_owner_can_correct_the_number(rig):
    desk, sent, client = await ready(rig, draft(number="0355556666"))
    desk.on_message({"t": "ai.number", "job": J, "number": "119"})
    assert "emergency" in sent[-1]["message"]
    desk.on_message({"t": "ai.number", "job": J, "number": "03-5555-6666"})
    assert last(sent, "ai.job")["brief"]["number"] == "0355556666"
    desk.on_message({"t": "ai.answer", "job": J, "note": "快一点"})
    await settle()
    assert last(sent, "ai.job")["brief"]["number"] == "0355556666" and "0355556666" in client.private[-1]


async def test_one_call_at_a_time_and_a_rehearsal_is_not_remembered(rig):
    desk, sent, _ = await ready(rig, text.Outcome(**OUTCOME), again(False))
    desk.jobs["other"] = other = desk_module.Job("other", "x")
    other.phase, other.brief = "ready", desk.jobs[J].brief
    desk.on_message({"t": "ai.dial", "job": J, "rehearse": True})
    await settle()
    assert FakeCall.made[0].dial == "simulated" and not any("青葉1-2-3" in f for f in FakeCall.made[0].brief.facts)
    desk.on_message({"t": "ai.dial", "job": "other", "before": 9e9, "number": "0312345678"})
    assert "in progress" in sent[-1]["message"] and len(FakeCall.made) == 1
    desk.on_message({"t": "ai.delete", "job": J})
    assert sent[-1]["t"] == "ai.error" and J in desk.jobs
    FakeCall.made[0].says(1, "はい")
    desk.on_message({"t": "ai.hangup", "job": J})
    await settle()
    assert last(sent, "ai.job")["phase"] == "done" and last(sent, "ai.job")["rehearsal"] and profile.earlier_calls(ME) == []
    desk.on_message({"t": "ai.dial", "job": J, "before": 9e9, "number": "0312345678"})  # after a rehearsal, the call itself
    await settle()
    assert len(FakeCall.made) == 2 and not last(sent, "ai.job")["rehearsal"] and desk.jobs[J].lines == {}
    FakeCall.made[1].over.set_result("busy")
    await settle()
    desk.on_message({"t": "ai.dial", "job": J, "before": 9e9, "number": "0312345678"})  # nobody spoke: again
    await settle()
    assert len(FakeCall.made) == 3 and last(sent, "ai.push")["body"] == "busy" and "busy" in [i["reason"] for m in sent if m["t"] == "ai.jobs" for i in m["items"]]
    await desk.close()
    assert desk.jobs[J].result["reason"] == "interrupted"


async def test_after_a_rehearsal_without_a_number_the_call_can_be_made(rig):
    desk, sent, _ = rig(draft(), notes="n")
    desk.on_message({"t": "ai.new", "job": J, "request": "预约"})
    await settle()
    desk.on_message({"t": "ai.dial", "job": J, "rehearse": True})
    await settle()
    FakeCall.made[0].over.set_result("finished")
    await settle()
    desk.on_message({"t": "ai.number", "job": J, "number": "0312345678"})
    job = last(sent, "ai.job")
    assert job["phase"] == "ready" and job["brief"]["number"] == "0312345678" and "result" not in job


async def test_a_stop_ends_the_call_and_the_summary_is_made_after_the_restart(rig):
    desk, sent, _ = await ready(rig)
    desk.on_message({"t": "ai.dial", "job": J, "before": 9e9, "number": "0312345678"})
    await settle()
    FakeCall.made[0].says(1, "はい、承りました")
    closing = asyncio.create_task(desk.close())
    await asyncio.sleep(0)
    desk.on_message({"t": "ai.new", "job": str(uuid.UUID(int=2)), "request": "x"})
    await closing
    assert len(desk.jobs) == 1 and FakeCall.made[0].over.result() == "interrupted"
    again, sent, _ = rig(text.Outcome(**OUTCOME))
    assert again.jobs[J].phase == "summing"
    again.resume()
    await settle()
    assert last(sent, "ai.job")["phase"] == "done" and last(sent, "ai.push")["body"] == "订好了" and "订好了" in profile.earlier_calls(ME)[0]


@pytest.mark.parametrize("message", [{"allow": True}, {"allow": 5}, {"allow": [None]}, {"allow": ["住址"]}, {"before": "soon"}])
async def test_a_broken_dial_message_does_not_block_the_line(rig, message):
    desk, _, _ = await ready(rig)
    desk.on_message({"t": "ai.dial", "job": J, "before": 9e9, "number": "0312345678"} | message)
    await settle()
    assert desk.jobs[J].phase == "ready" or desk.jobs[J].call


async def test_a_rehearsal_that_crashed_is_still_one(rig):
    desk, _, _ = await ready(rig)
    desk.on_message({"t": "ai.dial", "job": J, "rehearse": True})
    await settle()
    FakeCall.made[0].says(1, "はい")
    again = rig()[0].jobs[J]
    assert again.phase == "summing" and again.rehearsal and len(again.lines) == 1


async def test_an_unreadable_profile_stops_nothing(rig, tmp_path):
    desk, sent, _ = await ready(rig)
    (tmp_path / "profile.json").write_text("{")
    desk.on_message({"t": "ai.sync"})
    assert last(sent, "ai.me")["name"] == ME.name
    desk.on_message({"t": "ai.dial", "job": J, "before": 9e9, "number": "0312345678"})
    await settle()
    FakeCall.made[0].over.set_result("no-answer")
    await settle()
    assert desk.jobs[J].phase == "done"


async def test_corrections_survive_a_restart(rig):
    await ready(rig)
    desk, sent, client = rig(draft(number="0355556666"))
    desk.on_message({"t": "ai.number", "job": J, "number": "0355556666"})
    desk, sent, client = rig(None)
    desk.on_message({"t": "ai.answer", "job": J, "answers": [{"q": "保险？", "a": "社保"}]})  # stopped while it is worked in
    for t in desk._tasks:
        t.cancel()
    desk, sent, client = rig(draft(number="0355556666"))
    assert desk.jobs[J].phase == "failed"
    desk.on_message({"t": "ai.answer", "job": J})
    await settle()
    assert "保险？: 社保" in client.private[-1] and "0355556666" in client.private[-1]
    assert last(sent, "ai.job")["brief"]["number"] == "0355556666"


async def test_an_item_locked_after_the_planning_is_kept_back(rig):
    facts = {"facts": ["过敏：对虾过敏", "4 位"], "opening": "对虾过敏です"}
    desk, sent, client = rig(draft(**READY, **facts), draft(**READY), notes="TEL 03-1234-5678")
    desk.on_message({"t": "ai.new", "job": J, "request": "预约牙医"})
    await settle()
    desk.on_message({"t": "ai.set", "item": {"label": "过敏", "value": "对虾过敏", "ask_first": True}})
    assert {c["label"] for c in last(sent, "ai.job")["consent"]} == {"住址", "过敏"}
    desk.on_message({"t": "ai.answer", "job": J, "note": "快一点"})
    assert "对虾过敏" not in client.private[-1].split("The current brief")[-1]
    desk.jobs[J].brief = desk.jobs[J].brief.model_copy(update=facts)
    await settle()
    desk.jobs[J].brief = desk.jobs[J].brief.model_copy(update=facts)
    desk.on_message({"t": "ai.dial", "job": J, "before": 9e9, "number": "0312345678", "allow": []})
    await settle()
    assert "对虾过敏" not in FakeCall.made[0].brief.model_dump_json() and any("过敏" in x for x in FakeCall.made[0].brief.limits)


async def test_keys_and_an_unconfirmed_hangup_are_told(rig, tmp_path):
    desk, sent, _ = await ready(rig)
    desk.on_message({"t": "ai.dial", "job": J, "before": 9e9, "number": "0312345678"})
    await settle()
    call = FakeCall.made[0]
    for e in ({"digits": "1", "ok": True, "by": "assistant"}, {"digits": "2", "ok": False, "by": "assistant"}, {"digits": "3", "ok": False, "by": "owner"}):
        call.emit({"type": "keys"} | e)
    assert [(n["text"], n["by"]) for n in desk.jobs[J].notes] == [("1", "assistant")] and "keys" in last(sent, "ai.error")["message"]
    call.confirmed = False
    call.over.set_result("owner")
    await settle()
    assert last(sent, "ai.job")["result"]["unconfirmed"] and last(sent, "ai.push")["body"] == "unconfirmed"
    wav = desk.jobs[J].path.with_suffix(".wav")
    wav.write_bytes(b"x")
    desk.on_message({"t": "ai.delete", "job": J})
    assert not wav.exists()


async def test_pushes_wait_for_the_connection():
    gateway, sent = Gateway(Pairing("hedy://pair?device=AAAA&psk=AAAA&direct=x"), lambda m: None), []
    push = {"t": "ai.push", "id": "a", "title": "t", "body": "1", "kind": "question"}
    gateway.send(push)
    gateway.send({"t": "ai.jobs"})
    gateway.send(push | {"kind": "result", "body": "2"})
    gateway.send(push | {"id": "b"})
    gateway._waiting["b"] = (0, push)  # too old

    class Channel:
        send = staticmethod(sent.append)

        async def receive(self):
            raise ConnectionError
    with pytest.raises(ConnectionError):
        await gateway._stay(Channel(), "x")
    assert [(m["t"], m.get("body")) for m in sent] == [("hello", None), ("ai.push", "2")]


async def test_failures_are_told_and_can_be_retried(rig, tmp_path):
    desk, sent, client = rig(draft(), notes="n")
    client.forms.insert(0, None)
    desk.on_message({"t": "ai.new", "job": J, "request": "预约"})
    await settle()
    assert last(sent, "ai.job")["phase"] == "failed" and last(sent, "ai.job")["error"]
    desk.on_message({"t": "ai.answer", "job": J})
    await settle()
    assert last(sent, "ai.job")["phase"] == "ready" and len(client.web) == 1  # the research is not repeated
    desk.on_message({"t": "ai.delete", "job": J})
    assert last(sent, "ai.jobs")["items"] == [] and not list((tmp_path / "calls").iterdir())
    for bad in ({"t": "ai.new"}, {"t": "ai.new", "job": "../x", "request": "a"}, {"t": "ai.open", "job": J}, {"t": "ai.reply", "job": J}, {"t": "ai.set", "voice": "x"},
                {"t": "ai.set", "item": {"label": "密码", "value": "1", "ask_first": True}}, {"t": "ai.keep", "id": "x", "yes": True}, {"t": "ai.new", "job": J, "request": " "}):
        n = len(sent)
        desk.on_message(bad | {"device": "d1"})
        assert [(m["t"], m["device"]) for m in sent[n:]] == [("ai.error", "d1")], bad
    desk.on_message({"t": "ai.unknown"})
    assert desk.jobs == {}


async def test_an_interrupted_call_is_not_left_open(rig, tmp_path):
    desk, _, _ = await ready(rig)
    job = desk.jobs[J]
    for phase, after in (("calling", "done"), ("summing", "done"), ("planning", "failed"), ("ready", "ready")):
        job.phase = phase
        job.save()
        assert rig()[0].jobs[J].phase == after
    (tmp_path / "calls" / "1.json").write_text("{")
    (tmp_path / "calls" / "2.json").write_text('{"brief": {}}')
    again, sent, client = rig(draft(number="0312345678"))
    again.on_message({"t": "ai.answer", "job": J, "note": "改到周日"})
    await settle()
    assert last(sent, "ai.job")["brief"]["number"] == "0312345678" and client.web == []  # planning goes on where it was


async def test_the_profile_can_be_edited_directly(rig):
    desk, sent, _ = rig()
    desk.on_message({"t": "ai.set", "name": " 田中 ", "callback": "080-1111-2222", "voice": "yui", "item": {"label": "过敏", "value": "花生", "ask_first": True}, "forget": "住址"})
    me = last(sent, "ai.me")
    assert (me["name"], me["callback"], me["voice"], me["items"]) == ("田中", "08011112222", "yui", [{"label": "过敏", "value": "花生", "ask_first": True}])
    assert {v["gender"] for v in me["voices"]} == {"f", "m"}
    desk.on_message({"t": "ai.set", "callback": ""})
    assert last(sent, "ai.me")["callback"] == ""


def test_long_messages_go_in_parts():
    assert parts({"t": "ai.me"}) == [{"t": "ai.me"}]
    m = {"t": "ai.lines", "device": "d1", "text": "あ" * 9000}
    out = parts(m)
    assert len(out) == 4 and all(p["device"] == "d1" and p["of"] == 4 and len(json.dumps(p)) < 16000 for p in out)
    joiner = Joiner()
    assert [joiner.add(p) for p in out] == [None, None, None, m]
    assert joiner.add(out[1]) is None and joiner.add(out[0]) is None and joiner.add(out[2]) is None and joiner.add(out[3]) is None
    forged = parts({"t": "ai.new", "device": "other", "request": "x" * 13000})
    assert [joiner.add(p | {"device": "d1"}) for p in forged][-1]["device"] == "d1"


def test_a_pairing_address_is_checked():
    assert Pairing("hedy://pair?v=1&gw=AA&device=AAAA&psk=AAAA&direct=192.168.1.2:7788").direct == ["192.168.1.2:7788"]
    for bad in ("", "https://x", "hedy://pair?device=AA&psk=AA"):
        with pytest.raises(ValueError):
            Pairing(bad)


async def test_a_call_asked_for_too_long_ago_is_not_placed(rig):
    desk, sent, _ = await ready(rig)
    for late in ({"before": time.time() - 1}, {}):
        desk.on_message({"t": "ai.dial", "job": J, "number": "0312345678", "allow": [], "ref": "r1", "device": "d1"} | late)
        await settle()
        assert FakeCall.made == [] and desk.jobs[J].phase == "ready" and (sent[-1]["t"], sent[-1]["ref"], sent[-1]["device"]) == ("ai.error", "r1", "d1")
    desk.on_message({"t": "ai.dial", "job": J, "number": "0312345678", "allow": [], "ref": "r2", "device": "d1", "before": time.time() + 5})
    await settle()
    assert len(FakeCall.made) == 1 and [m for m in sent if m["t"] == "ai.ok"] == [{"t": "ai.ok", "ref": "r2", "device": "d1"}]


async def test_a_yes_holds_only_for_what_the_owner_saw(rig):
    desk, sent, _ = await ready(rig, text.Outcome(**OUTCOME))
    desk.on_message({"t": "ai.dial", "job": J, "rehearse": True})
    await settle()
    FakeCall.made[0].says(1, "はい")
    FakeCall.made[0].over.set_result("remote")
    await settle()
    sent.clear()
    desk.on_message({"t": "ai.set", "item": {"label": "住址", "value": "若葉4-5-6", "ask_first": True}})
    assert last(sent, "ai.job")["consent"] == [{"label": "住址", "value": "若葉4-5-6"}]  # shown again, as it can be called for real now
    old = {"t": "ai.dial", "job": J, "before": 9e9, "number": "0312345678", "allow": [{"label": "住址", "value": "青葉1-2-3"}]}
    desk.on_message(old)
    await settle()
    assert "has changed" in sent[-1]["message"] and len(FakeCall.made) == 1 and desk.jobs[J].outcome
    sent.clear()
    desk.on_message({"t": "ai.set", "language": "English"})
    assert not [m for m in sent if m["t"] == "ai.job"]  # nothing about this call has changed


async def test_the_list_never_misses_a_call_in_progress(rig, monkeypatch):
    monkeypatch.setattr(desk_module, "SHOWN", 2)
    desk, sent, _ = await ready(rig)
    for n in range(3):
        desk.jobs[f"new{n}"] = job = desk_module.Job(f"new{n}", "x")
        job.at, job.phase = desk.jobs[J].at + 10 + n, "done"
    assert [i["job"] for i in desk._list()["items"]] == ["new2", "new1"]
    desk.on_message({"t": "ai.dial", "job": J, "rehearse": True})
    assert [i["job"] for i in last(sent, "ai.jobs")["items"]] == ["new2", "new1", J]


DIAL = {"t": "ai.dial", "job": J, "before": 9e9, "number": "0312345678"}


async def test_it_calls_again_until_it_gets_through(rig, monkeypatch):
    monkeypatch.setattr(desk_module, "REST", 0)
    monkeypatch.setattr(desk_module, "REST_FAILED", 0)
    desk, sent, client = await ready(rig, again(), again(), again(False, reached=True), text.Outcome(**OUTCOME))
    desk.on_message(DIAL)
    await settle()
    one = FakeCall.made[0]
    assert last(sent, "ai.job")["tries"] == 1 and one.earlier == ""
    one.says(1, "日本語は555を")
    one.emit({"type": "keys", "digits": "555", "ok": True, "by": "assistant"})
    desk.on_message({"t": "ai.steer", "job": J, "text": "早上也行"})
    one.over.set_result("busy")
    await asyncio.sleep(0.05)
    asked = last(sent, "ai.job")["question"]
    assert asked["suggestions"] == ["一直打，直到打通", "不打了"] and "线路繁忙" in asked["question"] and len(FakeCall.made) == 1
    assert last(sent, "ai.push")["question"] == asked["id"]
    desk.on_message({"t": "ai.reply", "job": J, "question": asked["id"], "text": asked["suggestions"][0]})
    await asyncio.sleep(0.05)
    waiting = [m for m in sent if m["t"] == "ai.job" and m.get("line") == "waiting" and m.get("next")]
    assert waiting[0]["why"] == "线路繁忙" and waiting[0]["phase"] == "calling"
    two = FakeCall.made[1]
    assert "pressed 555" in two.earlier and "日本語は555を" in two.earlier and "The owner added: 早上也行" in two.brief.facts
    now = last(sent, "ai.job")
    assert now["tries"] == 2 and now["line"] == "connected" and desk.jobs[J].lines == {} and "notes" not in now
    two.over.set_result("unreachable")
    await asyncio.sleep(0.05)
    assert "busy: 线路繁忙" in client.private[-1]
    FakeCall.made[2].says(1, "はい、窓口です")
    FakeCall.made[2].over.set_result("remote")
    await asyncio.sleep(0.05)
    done = last(sent, "ai.job")
    assert done["phase"] == "done" and len(FakeCall.made) == 3 and "again" not in done
    assert [m["kind"] for m in sent if m["t"] == "ai.push"] == ["question", "result"] and "call number 3" in client.private[-1]
    assert len(json.loads(desk.jobs[J].path.read_text())["tries"]) == 2


async def test_the_owner_can_stop_it_between_two_calls(rig):
    desk, sent, _ = await ready(rig, again(), again(False))
    desk.on_message(DIAL)
    await settle()
    FakeCall.made[0].over.set_result("busy")
    await settle()
    choose(desk)
    await settle()
    assert last(sent, "ai.job")["line"] == "waiting" and last(sent, "ai.job")["next"] >= time.time()
    desk.on_message({"t": "ai.keys", "job": J, "digits": "1"})
    assert "tried again" in sent[-1]["message"]
    desk.on_message({"t": "ai.steer", "job": J, "text": "x"})
    desk.on_message({"t": "ai.hangup", "job": J})
    await settle()
    done = last(sent, "ai.job")
    assert done["phase"] == "done" and done["result"]["reason"] == "owner" and done["again"] and len(FakeCall.made) == 1
    desk.on_message(DIAL)
    await settle()
    assert len(FakeCall.made) == 2 and last(sent, "ai.job")["tries"] == 1


async def test_a_hangup_ends_the_series_and_so_does_a_stop_of_the_program(rig):
    desk, sent, _ = await ready(rig, again())
    desk.on_message(DIAL)
    await settle()
    desk.on_message({"t": "ai.hangup", "job": J})
    await settle()
    assert last(sent, "ai.job")["phase"] == "done" and len(FakeCall.made) == 1
    desk.on_message(DIAL)
    await settle()
    FakeCall.made[1].over.set_result("busy")
    await settle()
    assert desk.jobs[J].line == "waiting"
    await asyncio.wait_for(desk.close(), 2)
    assert desk.jobs[J].phase == "done" and desk.jobs[J].result["reason"] == "interrupted" and len(FakeCall.made) == 2


def test_no_more_than_three_more_calls_in_three_minutes():
    assert desk_module.earliest([0]) == desk_module.earliest([0, 40, 80]) == 0
    assert desk_module.earliest([0, 5, 10, 15]) == 190
    assert desk_module.earliest([0, 60, 120, 170, 181]) == 0 and desk_module.earliest([0, 5, 10, 15, 190, 200, 210, 220]) == 380


async def test_after_the_owner_said_so_a_busy_line_is_called_again_at_once(rig, monkeypatch):
    monkeypatch.setattr(desk_module, "REST", 0)
    desk, sent, client = await ready(rig, again())  # one decision, and no more
    desk.on_message(DIAL)
    await settle()
    for n in range(4):
        FakeCall.made[n].over.set_result("busy")
        await asyncio.sleep(0.02)
        if n == 0:
            choose(desk)
            await asyncio.sleep(0.02)
        if n < 3:
            assert len(FakeCall.made) == n + 2
    assert last(sent, "ai.job")["next"] > time.time() + 170  # the fifth within three minutes
    assert [m["kind"] for m in sent if m["t"] == "ai.push"] == ["question"]
    desk.on_message({"t": "ai.hangup", "job": J})
    await settle()
    assert last(sent, "ai.job")["phase"] == "done"


@pytest.mark.parametrize("said", ["不打了", "不用了", None])
async def test_no_and_no_answer_end_it(rig, monkeypatch, said):
    monkeypatch.setattr(desk_module, "CHOOSE", 0.02)
    desk, sent, _ = await ready(rig, again())
    desk.on_message(DIAL)
    await settle()
    FakeCall.made[0].over.set_result("busy")
    await settle()
    if said:
        choose(desk, said)
    await asyncio.sleep(0.05)
    done = last(sent, "ai.job")
    assert done["phase"] == "done" and done["result"]["reason"] == "busy" and done["again"] and len(FakeCall.made) == 1


async def test_the_owner_can_set_terms(rig, monkeypatch):
    monkeypatch.setattr(desk_module, "REST", 0)
    desk, sent, client = await ready(rig, again(), again(), again(False))
    desk.on_message(DIAL)
    await settle()
    FakeCall.made[0].over.set_result("busy")
    await settle()
    choose(desk, "再打一次就算了")
    await asyncio.sleep(0.05)
    assert "再打一次就算了" in client.private[-1] and len(FakeCall.made) == 2
    FakeCall.made[1].over.set_result("busy")
    await asyncio.sleep(0.05)
    assert last(sent, "ai.job")["phase"] == "done" and len(FakeCall.made) == 2


async def test_nobody_who_was_talked_to_is_called_again(rig, monkeypatch):
    monkeypatch.setattr(desk_module, "REST", 0)
    desk, sent, _ = await ready(rig, again(), text.Outcome(**OUTCOME))
    desk.on_message(DIAL)
    await settle()
    FakeCall.made[0].over.set_result("busy")
    await asyncio.sleep(0.05)
    choose(desk)
    await asyncio.sleep(0.05)
    two = FakeCall.made[1]
    two.more = {"talked": True, "answered": True}
    two.says(1, "はい")
    two.over.set_result("remote")
    await asyncio.sleep(0.05)
    done = last(sent, "ai.job")
    assert done["phase"] == "done" and "again" not in done and len(FakeCall.made) == 2
    desk.on_message(DIAL)
    assert sent[-1]["t"] == "ai.error" and len(FakeCall.made) == 2


async def test_a_hangup_does_not_wait_for_the_decision(rig, monkeypatch):
    async def never(*a):
        await asyncio.sleep(99)
    monkeypatch.setattr(text, "redial", never)
    desk, sent, _ = await ready(rig)
    desk.on_message(DIAL)
    await settle()
    FakeCall.made[0].over.set_result("busy")
    await settle()
    assert last(sent, "ai.job")["line"] == "waiting"
    desk.on_message({"t": "ai.hangup", "job": J})
    await settle()
    assert last(sent, "ai.job")["phase"] == "done" and last(sent, "ai.job")["result"]["reason"] == "owner"


async def test_an_item_that_changed_meanwhile_ends_the_series(rig, monkeypatch):
    monkeypatch.setattr(desk_module, "REST", 0)
    desk, sent, _ = await ready(rig, again())
    desk.on_message(DIAL | {"allow": [{"label": "住址", "value": "青葉1-2-3"}]})
    await settle()
    desk.on_message({"t": "ai.set", "forget": "住址"})
    FakeCall.made[0].over.set_result("busy")
    await asyncio.sleep(0.05)
    choose(desk)
    await asyncio.sleep(0.05)
    assert len(FakeCall.made) == 1 and last(sent, "ai.job")["phase"] == "done"


def test_only_the_way_through_the_menu_is_kept():
    def e(at, **k):
        return {"at": at} | k
    log = [e(0, type="status", status="connected"), e(5, type="text", side="callee", text="press 1"), e(6, type="keys", digits="1", ok=True, by="assistant"),
           e(8, type="text", side="callee", text="your PIN please"), e(9, type="keys", digits="4711", ok=True, by="owner"),
           e(12, type="keys", digits="09012345678", ok=True, by="assistant"), e(14, type="text", side="callee", text="putting you through"),
           e(16, type="text", side="assistant", text="青葉1-2-3"), e(17, type="text", side="callee", text="青葉ですね")]
    found = desk_module.way(log)
    assert "6 s pressed 1" in found and "putting you through" in found
    assert not any(x in found for x in ("4711", "090", "青葉"))
    assert desk_module.way(log[:1]) == "" and "press 1" in desk_module.way(log[:2])  # no key, but this is what is heard there
    taken = [*log[:4], e(9, type="handover", state="talking"), e(10, type="text", side="callee", text="田中太郎様ですね"), e(11, type="keys", digits="•", ok=True, by="owner")]
    assert "press 1" in desk_module.way(taken) and "田中" not in desk_module.way(taken)

    log.append(e(18, type="text", side="owner", text="我自己来"))
    assert "我自己来" not in desk_module.way(log) and "the owner took the line and said: 我自己来" in desk_module.story(log)


@pytest.mark.parametrize("rehearse", [False, True])
async def test_the_owner_is_put_through_on_their_own_phone(rig, rehearse):
    desk, sent, _ = await ready(rig)
    desk.on_message(DIAL | {"rehearse": rehearse})
    await settle()
    call, phone = FakeCall.made[0], FakePhone.made[-1]
    desk.on_message({"t": "ai.takeover", "job": J, "before": 9e9})
    assert call.did[-1] == ("take_over",)
    await call.ring_owner()
    assert phone.dialed == ["hedy"]
    call.emit({"type": "handover", "state": "ringing", "by": "owner"})
    assert last(sent, "ai.job")["handover"] == {"state": "ringing", "by": "owner", "from": "x"}
    call.emit({"type": "handover", "state": "talking"})
    assert last(sent, "ai.job")["handover"]["state"] == "talking"
    line = {"say": "はい、本人です。", "read": "はい、ほんにん です。", "means": "是本人。"}
    call.emit({"type": "cue", "lines": [line]})
    assert last(sent, "ai.job")["handover"]["cue"] == [line]
    call.emit({"type": "handover", "state": "talking"})
    assert last(sent, "ai.job")["handover"]["cue"] == [line]  # stays on the screen
    desk.on_message({"t": "ai.back", "job": J})
    assert call.did[-1] == ("give_back",)
    call.emit({"type": "handover", "state": ""})
    assert "handover" not in last(sent, "ai.job")
    call.over.set_result("finished")
    await settle()
    assert phone.stopped


async def test_a_call_cannot_be_taken_over_between_two_calls(rig):
    desk, sent, _ = await ready(rig, again())
    desk.on_message(DIAL)
    await settle()
    FakeCall.made[0].over.set_result("busy")
    await settle()
    desk.on_message({"t": "ai.takeover", "job": J, "before": 9e9})
    assert sent[-1]["t"] == "ai.error"
    desk.on_message({"t": "ai.hangup", "job": J})
    await settle()


async def test_a_second_answer_to_the_choice_does_not_reach_the_next_call(rig, monkeypatch):
    monkeypatch.setattr(desk_module, "REST", 0)
    desk, sent, _ = await ready(rig, again())
    desk.on_message(DIAL)
    await settle()
    FakeCall.made[0].over.set_result("busy")
    await settle()
    number = desk.jobs[J].question["id"]
    choose(desk)
    await asyncio.sleep(0.05)
    desk.on_message({"t": "ai.reply", "job": J, "question": number, "text": "一直打，直到打通"})
    assert sent[-1]["t"] == "ai.error" and FakeCall.made[1].did == []


async def test_the_owner_is_told_that_a_restart_ended_the_series(rig):
    desk, sent, _ = await ready(rig, again())
    desk.on_message(DIAL)
    await settle()
    FakeCall.made[0].over.set_result("busy")
    await settle()
    desk.jobs[J].save()  # and here it crashes
    for times in (1, 0):
        new, sent, _ = rig()
        new.resume()
        assert [m["body"] for m in sent if m["t"] == "ai.push"] == ["interrupted"] * times
        assert new.jobs[J].phase == "done"


async def test_the_way_through_a_menu_is_learned_from_several_calls(rig, monkeypatch):
    monkeypatch.setattr(desk_module, "REST", 0)
    asked = []

    async def learn(cfg, client, goal, runs):
        asked.append((goal, list(runs)))
        return f"send 555 at once ({len(runs)})"
    monkeypatch.setattr(text, "menu", learn)
    (desk_module.DATA / "menus.json").write_text(json.dumps({"0312345678": ["old run"]}))  # as it was written before
    desk, sent, _ = await ready(rig, again())
    desk.on_message(DIAL)
    await settle()
    assert FakeCall.made[0].earlier == "old run"
    for n in range(2):
        FakeCall.made[n].emit({"type": "keys", "digits": "555", "ok": True, "by": "assistant"})
        FakeCall.made[n].over.set_result("busy")
        await settle()
        if not n:
            choose(desk)
        await asyncio.sleep(0.03)
        assert FakeCall.made[n + 1].earlier.startswith("send 555 at once")
    assert [len(runs) for _, runs in asked] == [2, 3] and asked[0][0]
    desk.on_message({"t": "ai.hangup", "job": J})
    await settle()


async def test_a_recording_taken_for_something_else_than_busy_does_not_slow_the_series(rig, monkeypatch):
    monkeypatch.setattr(desk_module, "REST", 0)
    desk, sent, _ = await ready(rig, again(), again())
    desk.on_message(DIAL)
    await settle()
    FakeCall.made[0].says(1, "回線が混み合っております")
    FakeCall.made[0].over.set_result("unreachable")
    await settle()
    assert "。。" not in desk.jobs[J].question["question"]
    choose(desk)
    await asyncio.sleep(0.05)
    assert len(FakeCall.made) == 2
    FakeCall.made[1].over.set_result("unreachable")  # nothing heard: the line itself
    await asyncio.sleep(0.05)
    assert len(FakeCall.made) == 2 and desk.jobs[J].next > time.time() + 5
    desk.on_message({"t": "ai.hangup", "job": J})
    await settle()


@pytest.mark.parametrize("status, again_", [("done", False), ("partly", True), ("callback", True)])
async def test_a_task_that_is_not_settled_can_be_taken_up_again(rig, status, again_):
    desk, sent, _ = await ready(rig, again(False, reached=True), text.Outcome(**OUTCOME | {"status": status}))
    desk.on_message(DIAL)
    await settle()
    FakeCall.made[0].says(1, "はい、総務課です")
    FakeCall.made[0].over.set_result("remote")
    await asyncio.sleep(0.05)
    assert last(sent, "ai.job").get("again", False) == again_ and desk.jobs[J].reached
    if again_:
        desk.on_message(DIAL)
        await settle()
        assert len(FakeCall.made) == 2 and desk.jobs[J].phase == "calling"
        FakeCall.made[1].over.set_result("owner")
        await settle()


async def called(desk, n, said, over="remote", **m):
    desk.on_message(DIAL | m)
    await settle()
    for k, words in enumerate(said, 1):
        FakeCall.made[n].says(k, words)
    FakeCall.made[n].over.set_result(over)
    await asyncio.sleep(0.05)


PARTLY = OUTCOME | {"status": "partly", "follow_ups": ["周五前带上诊察券"]}
DONE = {"t": "ai.answer", "job": J, "note": "已经办妥了，不过说话有点啰嗦"}


async def test_a_task_that_the_owner_calls_settled_is_not_planned_again(rig):
    desk, sent, _ = await ready(rig, again(False, reached=True), text.Outcome(**PARTLY), draft(**READY, objective="再问停车"), draft(**READY, settled=True))
    await called(desk, 0, ["はい、総務課です", "承りました"])
    before = last(sent, "ai.job")
    assert before["again"]
    desk.on_message({"t": "ai.answer", "job": J, "note": "再问一下停车"})
    await settle()
    assert last(sent, "ai.job")["phase"] == "ready"
    desk.on_message(DONE)
    await settle()
    after, job = last(sent, "ai.job"), desk.jobs[J]
    assert after["phase"] == "done" and "again" not in after and after["outcome"] == before["outcome"] | {"status": "done"}
    assert after["brief"] == before["brief"] and after["result"] == before["result"] and not after["rehearsal"]
    assert [x["text"] for x in last(sent, "ai.lines")["items"]] == ["はい、総務課です", "承りました"] and job.tries == []
    assert not desk_module.Job.load(job.path).repeatable
    desk.on_message(DIAL)
    await settle()
    assert len(FakeCall.made) == 1


async def test_settled_after_a_rehearsal_or_a_restart_it_is_the_real_call_that_counts(rig):
    desk, sent, _ = await ready(rig, again(False, reached=True), text.Outcome(**PARTLY | {"summary": "真的"}), text.Outcome(**OUTCOME | {"summary": "彩排"}))
    await called(desk, 0, ["はい、総務課です"])
    await called(desk, 1, ["練習です"], rehearse=True)
    assert last(sent, "ai.job")["rehearsal"] and last(sent, "ai.job")["outcome"]["summary"] == "彩排"
    desk.on_message(DONE)  # the program ends while it plans
    desk.jobs[J].task.cancel()
    desk, sent, _ = rig(draft(**READY, settled=True))
    desk.on_message({"t": "ai.answer", "job": J})
    await settle()
    after = last(sent, "ai.job")
    assert after["phase"] == "done" and not after["rehearsal"] and after["outcome"]["summary"] == "真的"
    assert [x["text"] for x in desk.jobs[J].lines.values()] == ["はい、総務課です"]


async def test_a_recording_never_overwrites_an_earlier_one(rig):
    desk, _, _ = await ready(rig)
    job = desk.jobs[J]
    first = job.recording()
    first.write_bytes(b"x")
    job.reopen()  # a new series counts its calls from one again
    second = job.recording()
    assert second != first and first.exists()
    second.write_bytes(b"y")
    desk.on_message({"t": "ai.delete", "job": J})
    assert not first.exists() and not second.exists()


def unsettled(desk):
    job = desk.jobs[J]
    job.phase, job.starts, job.dialed, job.reached = "done", [time.time() - 60], job.brief.number, True
    job.lines = {1: {"id": 1, "side": "callee", "text": "はい", "at": 1}}
    job.result = {"reason": "finished", "seconds": 60}
    job.outcome = {"status": "partly", "summary": "Booked.", "answers": [], "agreed": ["table on Saturday at 8, told them 青葉1-2-3"], "follow_ups": ["ask 佐藤 about parking"], "about_owner": []}
    return job


async def test_a_refused_message_leaves_the_result_alone(rig):
    desk, sent, _ = await ready(rig)
    job = unsettled(desk)
    for m in ({"t": "ai.number", "job": J, "number": "119"}, DIAL | {"number": "0399999999"}, {k: v for k, v in DIAL.items() if k != "number"}):
        desk.on_message(m)
        assert job.phase == "done" and job.outcome["summary"] == "Booked." and job.lines, m
    assert not FakeCall.made


async def test_the_next_call_knows_what_the_last_one_has_settled(rig):
    desk, sent, _ = await ready(rig)
    desk.on_message({"t": "ai.set", "item": {"label": "住址", "value": "青葉1-2-3", "ask_first": True}})
    job = unsettled(desk)
    desk.on_message(DIAL)
    await settle()
    facts = "\n".join(FakeCall.made[0].brief.facts)
    assert "Already agreed, do not ask for it again: table on Saturday at 8" in facts and "Still open: ask 佐藤 about parking" in facts
    assert "青葉1-2-3" not in facts and not any("parking" in f for f in job.brief.facts)
    assert job.outcome is None and len(job.past()) == 1
    job.save()
    assert desk_module.Job.load(job.path).past() == job.past()
    planner = desk._planner(job)
    assert "do not ask for it again: table" in planner._known() and "青葉1-2-3" not in planner._known()


def test_what_a_person_says_is_not_kept_with_the_menu():
    def e(at, **k):
        return {"at": at} | k
    log = [e(0, type="status", status="connected"), e(1, type="who", who="menu"), e(5, type="text", side="callee", text="ご用件は1を"), e(6, type="keys", digits="1", ok=True, by="owner"),
           e(9, type="text", side="callee", text="0901234 5678、ですね。よろしければ1を"), e(10, type="keys", digits="0412", ok=True, by="assistant"),
           e(20, type="text", side="callee", text="田中太郎様ですね"), e(21, type="who", who="person"), e(25, type="text", side="callee", text="1990年4月12日生まれ"),
           e(30, type="who", who="menu"), e(31, type="text", side="callee", text="内線番号を"), e(32, type="keys", digits="231", ok=True, by="assistant"),
           e(35, type="who", who="person"), e(36, type="text", side="callee", text="総務の鈴木です"), e(50, type="status", status="ended", reason="remote")]
    found = desk_module.way(log, ["田中", "太郎", "生年月日: 1990年4月12日"])
    assert not any(x in found for x in ("5678", "0412", "田中", "1990", "鈴木")), found
    assert all(x in found for x in ("6 s pressed 1", "内線番号を", "32 s pressed 231", "then a person was on the line", "the call ended: remote")), found
    long = [log[0], *(e(n, type="text", side="callee", text="お" * 100) for n in range(1, 50)), e(51, type="keys", digits="731", ok=True, by="assistant")]
    assert "pressed 731" in desk_module.way(long) and len(desk_module.way(long)) < 2600
    assert desk_module.way([log[0], log[-1]]) == ""


async def test_a_learned_way_is_told_together_with_what_came_after_it(rig, monkeypatch):
    async def fails(*a):
        raise OSError
    monkeypatch.setattr(text, "menu", fails)
    (desk_module.DATA / "menus.json").write_text(json.dumps({"0312345678": {"runs": ["a"], "way": "Press nothing"}}))
    desk, sent, _ = await ready(rig)
    assert desk._earlier("0312345678") == "Press nothing"
    desk.on_message(DIAL)
    await settle()
    for event in ({"type": "status", "status": "connected"}, {"type": "text", "id": 1, "side": "callee", "text": "press 5 for an operator"}, {"type": "status", "status": "ended", "reason": "remote"}):
        FakeCall.made[0].emit(event)
    FakeCall.made[0].over.set_result("remote")
    await asyncio.sleep(0.05)
    assert "Press nothing" in desk._earlier("0312345678") and "press 5 for an operator" in desk._earlier("0312345678")


class Ear:
    def __init__(self):
        self.ended, self.out, self.rtp = asyncio.get_running_loop().create_future(), [], SimpleNamespace(wrote=0.0)

    def write(self, frame):
        self.out.append(frame)
        self.rtp.wrote = time.monotonic()

    async def hangup(self):
        if not self.ended.done():
            self.ended.set_result("local")


async def test_between_two_calls_the_line_carries_silence_without_holes():
    ear = Ear()
    task = asyncio.create_task(Desk._keep_open(ear))
    await asyncio.sleep(0.5)
    assert 22 <= len(ear.out) <= 27  # every 20 ms: fewer, and the owner's app takes them for a bad network
    ear.out.clear()
    for _ in range(20):  # a call sends its own
        ear.write(b"call")
        await asyncio.sleep(0.02)
    assert ear.out.count(desk_module.SILENCE) <= 1
    ear.ended.set_result("remote")
    await asyncio.wait_for(task, 1)


async def test_the_owner_listens_through_all_calls_of_a_series(rig, monkeypatch):
    monkeypatch.setattr(desk_module, "REST", 0)
    desk, sent, _ = await ready(rig, again())
    desk.on_message(DIAL)
    await settle()
    assert "listen" not in last(sent, "ai.job")  # not registered yet
    call = FakeCall.made[0]
    await call.prepare()
    phone, user = FakePhone.made[-1], desk._cfg.sip_user
    m = last(sent, "ai.job")
    assert m["listen"] == user and m["listening"] is False and phone.answers[0] == "hedy"
    first, ear = Ear(), Ear()
    phone.answers[1](first)
    phone.answers[1](ear)  # called in again: the old line is closed
    await asyncio.sleep(0.05)
    assert first.ended.done() and call.listener is ear and last(sent, "ai.job")["listening"] is True and ear.out
    call.over.set_result("busy")
    await settle()
    choose(desk)
    await asyncio.sleep(0.05)
    assert FakeCall.made[1].listener is ear and not phone.stopped and FakePhone.made[-1] is phone
    await FakeCall.made[1].prepare()
    await ear.hangup()
    await settle()
    assert last(sent, "ai.job")["listening"] is False
    desk.on_message({"t": "ai.hangup", "job": J})
    await asyncio.sleep(0.05)
    assert phone.stopped and desk.jobs[J].phone is None and "listen" not in last(sent, "ai.job")


def test_a_way_is_neither_wrong_nor_private():
    def e(at, **k):
        return {"at": at} | k

    def heard(at, text):
        return e(at, type="text", side="callee", text=text)

    def who(at, who):
        return e(at, type="who", who=who)

    def key(at, digits):
        return e(at, type="keys", digits=digits, ok=True, by="assistant")
    on, over = e(0, type="status", status="connected"), e(60, type="status", status="ended", reason="remote")
    # A recording that is taken for a person for a moment is no success, and what it said is kept.
    found = desk_module.way([on, who(1, "menu"), heard(5, "番号を押してください"), key(6, "1"), heard(12, "入力が確認できませんでした。"), who(12.8, "person"), who(13.6, "announcement"), over])
    assert "確認できません" in found and "a person was on the line" not in found
    # Somebody who has the caller wait is still a person.
    found = desk_module.way([on, who(1, "menu"), heard(5, "総務は1を"), key(6, "1"), who(10, "person"), heard(12, "はい、総務課です"), who(20, "hold"), heard(21, "お生まれは4月12日ですね、少々お待ちください。"),
                             who(30, "menu"), heard(33, "内線番号を"), key(35, "23"), over])
    assert "4月12日" not in found and "総務課です" not in found and "内線番号を" in found and "pressed 23" in found
    # Judged as waiting from the start: the name gives it away.
    assert "田中" not in desk_module.way([on, who(1, "hold"), heard(3, "田中様、お待ちください"), key(9, "1"), over], ["田中", "太郎"])
    # A code from the menu can be learned, a birthday cannot, nor its echo.
    assert "pressed 1117*" in desk_module.way([on, who(1, "menu"), key(8, "1117*"), over], ["受付番号 12345678"])
    found = desk_module.way([on, who(1, "menu"), key(8, "0412"), heard(12, "0412、4月12日ですね。よろしければ1を"), key(14, "1"), over], ["生年月日: 1990年4月12日"])
    assert "0412" not in found and "4月12日" not in found and "pressed 1" in found


async def test_what_was_allowed_for_one_call_stays_there_when_it_is_called_again(rig):
    desk, sent, _ = await ready(rig)
    desk.on_message({"t": "ai.set", "item": {"label": "住址", "value": "青葉1-2-3", "ask_first": True}})
    job = unsettled(desk)
    job.outcome, job.released, job.dialed = job.outcome | {"summary": "已登记地址：青葉一丁目2番3号。"}, ["住址"], "0312345678"
    job.save()
    desk.on_message(DIAL)
    await settle()
    assert "一丁目" not in profile.earlier_calls(desk._owner())[0] and "一丁目" not in desk._planner(job)._known()
    facts = "\n".join(FakeCall.made[0].brief.facts)
    assert "一丁目" not in facts and "An earlier call about this" in facts


async def test_a_phone_that_is_registered_too_late_is_given_up(rig):
    desk, sent, _ = await ready(rig)
    await desk._registering.acquire()  # the background check waits for a slow PBX
    desk.on_message(DIAL | {"rehearse": True})
    await settle()
    FakeCall.made[0].over.set_result("owner")
    await settle()
    phone = FakePhone.made[-1]
    phone.stopped = False
    desk._registering.release()
    await settle()
    assert (not phone.started or phone.stopped) and desk.jobs[J].listen == ""


async def test_the_phone_registers_anew_when_this_computer_has_moved(rig, monkeypatch):
    desk, sent, _ = await ready(rig)
    desk.on_message(DIAL)
    await settle()
    call, phone = FakeCall.made[0], FakePhone.made[-1]
    await call.prepare()
    monkeypatch.setattr(phone, "elsewhere", True, raising=False)
    answers = phone.answers
    await call.prepare()
    assert phone.stopped and phone.answers == answers


def on_the_line(*events):
    return [{"at": 0.0, "type": "status", "status": "connected"}] + [{"at": float(at), "type": kind} | more for at, kind, more in events]


def heard(at, text):
    return at, "text", {"side": "callee", "text": text}


def typed(at, digits, by="owner"):
    return at, "keys", {"digits": digits, "ok": True, "by": by}


def test_a_number_typed_key_by_key_is_not_kept():
    pin = [typed(20 + n, d) for n, d in enumerate("9876")]
    told = desk_module.way(on_the_line((1, "who", {"who": "menu"}), heard(2, "日本語は1を押してください"), typed(5, "1"), heard(8, "暗証番号を押してください"), *pin,
                                       heard(26, "9876ですね。よろしければ1を"), typed(28, "1"), heard(30, "お問い合わせは2を押してください")))
    assert "9876" not in told and "pressed 9" not in told and "pressed 1" in told
    assert "お問い合わせは2を" in told  # what the next key is for is still there


def test_a_code_typed_key_by_key_stays_whole():
    told = desk_module.way(on_the_line((1, "who", {"who": "menu"}), heard(2, "日本語は555を押してください"), typed(5, "5"), typed(6, "5"), typed(7, "5"), heard(9, "内線番号をどうぞ"), typed(12, "240", "assistant")))
    assert told.count("pressed 5\n") == 3 and "pressed 240" in told


def test_steps_of_a_known_menu_stay_apart():
    told = desk_module.way(on_the_line((1, "who", {"who": "menu"}), typed(5, "1", "assistant"), typed(13, "3", "assistant"), typed(21, "2", "assistant"), heard(24, "配達状況は2を押してください")))
    assert "5 s pressed 1\n" in told and "13 s pressed 3\n" in told and "21 s pressed 2\n" in told


def test_a_queue_that_is_taken_for_a_person_for_a_moment_is_still_heard():
    told = desk_module.way(on_the_line((1.0, "who", {"who": "person"}), (1.8, "who", {"who": "hold"}), heard(4, "ただいま電話が混み合っております"), heard(8, "しばらくたってからおかけ直しください"),
                                       (12, "status", {"status": "ended", "reason": "busy"})))
    assert "混み合って" in told and "おかけ直し" in told


async def test_each_call_takes_the_way_whose_turn_it_is(rig, monkeypatch):
    monkeypatch.setattr(desk_module, "REST", 0)
    goals = []

    async def learn(cfg, client, goal, runs):
        goals.append(goal)
        return f"learned: {goal.splitlines()[-1]}"
    monkeypatch.setattr(text, "menu", learn)
    ways = [{"how": "extension 240", "calls": 2}, {"how": "switchboard 999", "calls": 3}]
    (desk_module.DATA / "menus.json").write_text(json.dumps({"0312345678": {"runs": ["a"], "way": "for any way"}}))
    desk, sent, _ = rig(draft(**READY, ways=ways), again(), notes="TEL 03-1234-5678")
    desk.on_message({"t": "ai.new", "job": J, "request": "x"})
    await settle()
    shown = last(sent, "ai.job")["brief"]
    assert shown["ask"][:2] == ["[1–2] extension 240", "[3–] switchboard 999"] and "ways" not in shown
    desk.on_message(DIAL)
    await settle()
    for n in range(4):
        one = FakeCall.made[n]
        one.emit({"type": "status", "status": "connected"})
        one.emit({"type": "keys", "digits": "555", "ok": True, "by": "assistant"})
        one.over.set_result("busy")
        await settle()
        if not n:
            choose(desk)
        await asyncio.sleep(0.03)
    assert [[w.how for w in c.brief.ways] for c in FakeCall.made] == [["extension 240"]] * 2 + [["switchboard 999"]] * 2  # the fifth has to wait
    assert [c.earlier for c in FakeCall.made[:4]] == ["", "learned: extension 240", "", "learned: switchboard 999"]
    assert desk._earlier("0312345678") == "for any way" and len(desk.jobs[J].brief.ways) == 2
    desk.on_message({"t": "ai.hangup", "job": J})
    await settle()


def test_the_only_way_is_taken_by_every_call_and_no_way_changes_nothing():
    from hedy_agent.brief import Way, in_turn, this_way
    one = [Way(how="a", calls=0)]
    assert this_way(one, 1) == this_way(one, 9) == one and this_way([], 3) == [] and in_turn([]) == [] and in_turn(one) == ["[1–] a"]
    assert in_turn([*one, Way(how="b", calls=1)]) == ["[1] a", "[2–] b"]
