import asyncio
import json
from types import SimpleNamespace as NS

from hedy_agent import cli, desk as desk_module, profile, prompts, text
from hedy_agent.brief import Brief, Way
from hedy_agent.call import Call
from hedy_agent.config import Config
from hedy_agent.profile import Item
from test_desk import OUTCOME, FakeCall, J, READY, again, choose, rig, settle  # noqa: F401
from test_profile import BRIEF, ME, draft

LOCKED = ME.model_copy(update={"items": [*ME.items, Item(label="会员号", value="88127734", ask_first=True)]})


async def series(rig, monkeypatch, ways, calls=2, allow=(), first=None, me=ME, forms=()):
    monkeypatch.setattr(desk_module, "REST", 0)
    goals = []

    async def learn(cfg, client, goal, runs):
        goals.append(goal)
        return "learned"
    monkeypatch.setattr(text, "menu", learn)
    desk, sent, client = rig(draft(**READY | {"needs_ok": []}, ways=ways), *(forms or [again()] * 6), notes="TEL 03-1234-5678")
    profile.save(me)
    desk.on_message({"t": "ai.new", "job": J, "request": "x"})
    await settle()
    desk.on_message({"t": "ai.dial", "job": J, "before": 9e9, "number": "0312345678", "allow": list(allow)})
    await settle()
    for n in range(calls - 1):
        one = FakeCall.made[n]
        one.emit({"type": "status", "status": "connected"})
        one.emit({"type": "keys", "digits": "2", "ok": True, "by": "assistant"})
        if first and not n:
            first(desk)
        one.over.set_result("busy")
        await settle()
        if not n:
            choose(desk)
        await asyncio.sleep(0.03)
    return desk, sent, client, goals


async def stop(desk):
    desk.on_message({"t": "ai.hangup", "job": J})
    await settle()

W = [{"how": "按2，输入会员号88127734", "calls": 3}, {"how": "按0找人工", "calls": 3}]


async def test_a_refused_item_in_a_way_stays_private_and_the_notes_are_read(rig, monkeypatch):
    desk, sent, client, goals = await series(rig, monkeypatch, W, me=LOCKED)
    stored = (desk_module.DATA / "menus.json").read_text()
    problems = []
    if "88127734" in stored: problems.append("refused locked value is in menus.json")
    if any("88127734" in g for g in goals): problems.append("refused locked value went to the model")
    if FakeCall.made[1].earlier != "learned": problems.append("notes of call 1 not read by call 2")
    await stop(desk)
    assert not problems, problems


async def test_the_notes_about_a_menu_name_nobody(rig, monkeypatch):
    desk, sent, client, goals = await series(rig, monkeypatch, [{"how": "按1后输入回拨号码09012345678，说是林的预约", "calls": 3}, W[1]])
    stored, own = (desk_module.DATA / "menus.json").read_text(), desk._own(desk.jobs[J])
    await stop(desk)
    assert "林" in own and "林" not in stored and "09012345678" not in stored


async def test_a_long_extension_in_way_can_be_pressed():
    said = []
    b = Brief(**BRIEF | {"ways": [Way(how="总机接通后输入内线 24055", calls=3)]})
    async def dial(): ...
    for name, brief in (("facts", b.model_copy(update={"ways": [], "facts": ["内线 24055"]})), ("ways", b)):
        c = Call(Config(), None, ME, brief, dial, lambda e: None)
        c.keys = lambda *a: True
        said.append((name, c._press("24055")))
    assert "error" not in said[0][1] and "error" not in said[1][1]


def test_the_key_trigger_knows_the_way():
    b = Brief(**BRIEF | {"ways": [Way(how="extension 240", calls=3)]})
    assert "240" in prompts.live(b, ME) and "240" in prompts.backend(b, ME)
    assert "240" in json.dumps(prompts.triggers(b, "", True), ensure_ascii=False)


async def test_the_terminal_program_shows_the_ways_and_takes_the_first(monkeypatch):
    seen, shown = [], []
    class C:
        released = []
        transcript = NS(segments=[])
        def __init__(self, cfg, client, me, b, *a, **k): seen.append(b)
        def hangup(self): ...
        async def run(self): return {"reason": "busy", "live_seconds": 0}
    monkeypatch.setattr(cli, "Call", C); monkeypatch.setattr(cli, "show", lambda *p: shown.append("".join(t for _, t in p)))
    monkeypatch.setattr(cli, "private", lambda p, t: p)
    async def owner_input(*a): ...
    monkeypatch.setattr(cli, "owner_input", owner_input)
    b = Brief(**BRIEF | {"ways": [Way(how="extension 240", calls=3), Way(how="switchboard 999", calls=3)]})
    cli.show_brief(b)
    await cli.place(Config(), None, ME, b, None, None, False, "0312345678")
    p = prompts.live(seen[0], ME)
    assert any("240" in s for s in shown), "the owner is not shown the ways"
    assert "switchboard 999" not in p


async def test_the_owner_can_steer_to_another_way(rig, monkeypatch):
    desk, sent, client, goals = await series(rig, monkeypatch, [{"how": "extension 240", "calls": 3}, {"how": "switchboard 999", "calls": 3}],
        first=lambda d: d.on_message({"t": "ai.steer", "job": J, "text": "别打240了，直接打总机999"}))
    p = prompts.live(FakeCall.made[1].brief, ME)
    await stop(desk)
    assert not ("别打240了" in p and "whatever else is written here" in p and "unless the owner has added something else" in p)


async def test_the_summary_sees_only_the_way_taken(rig, monkeypatch):
    desk, sent, client, goals = await series(rig, monkeypatch, [{"how": "extension 240", "calls": 3}, {"how": "switchboard 999", "calls": 3}], calls=1, forms=[text.Outcome(**OUTCOME)])
    one = FakeCall.made[0]
    one.says(1, "はい"); one.over.set_result("finished")
    await settle()
    assert "extension 240" in client.private[-1] and "switchboard 999" not in client.private[-1]


async def test_notes_survive_a_reworded_plan(rig, monkeypatch):
    desk, sent, client, goals = await series(rig, monkeypatch, [{"how": "extension 240", "keys": "240", "calls": 3}, {"how": "switchboard 999", "calls": 3}],
        forms=[again(), draft(**READY | {"needs_ok": []}, ways=[{"how": "ask for extension 240 (facilities)", "keys": " 240", "calls": 3}, {"how": "switchboard 999", "calls": 3}])])
    assert FakeCall.made[1].earlier == "learned"
    await stop(desk)
    desk.on_message({"t": "ai.answer", "job": J, "note": "ask about parking as well"})
    await settle()
    desk.on_message({"t": "ai.dial", "job": J, "before": 9e9, "number": "0312345678"})
    await settle()
    new = FakeCall.made[-1]; assert len(FakeCall.made) == 3
    await stop(desk)
    assert new.earlier == "learned"


async def test_a_typed_owner_number_of_a_way(rig, monkeypatch):
    log = [{"at": 1.0, "type": "status", "status": "connected"}, {"at": 5.0, "type": "text", "side": "callee", "text": "番号を"}, {"at": 6.0, "type": "keys", "digits": "4711", "ok": True, "by": "assistant"}]
    desk, sent, client, goals = await series(rig, monkeypatch, [], calls=1)
    job = desk.jobs[J]
    job.brief = job.brief.model_copy(update={"facts": ["受付番号 4711"]})
    in_facts = desk_module.way(log, desk._own(job))
    job.brief = job.brief.model_copy(update={"facts": [], "ways": [Way(how="输入受付番号 4711", calls=3)]})
    in_ways = desk_module.way(log, desk._own(job))
    await stop(desk)
    assert "4711" not in in_facts and "4711" not in in_ways


def test_a_part_of_a_code_is_completed_until_the_code_was_sent():
    sent = []
    async def dial(): ...
    c = Call(Config(), None, ME, Brief(**BRIEF | {"ways": [Way(how="x", keys="555 999 4", calls=3)]}), dial, lambda e: None)
    c.keys = lambda digits, by: sent.append(digits) or True
    for digits in ("5", "5", "99", "4", "5", "3"):  # the second 5 means the same 555; after the last step nothing is changed any more
        c._press(digits)
    assert sent == ["555", "999", "4", "5", "3"]
