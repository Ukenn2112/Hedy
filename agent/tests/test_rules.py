import pytest

from hedy_agent.audio import FRAME, SILENCE
from hedy_agent.brief import check_number
from hedy_agent.live import Playback, chunks
from hedy_agent.rules import Rules
from hedy_agent.transcript import Transcript

LOUD = b"\x10" * FRAME


def run(r: Rules, start: float, end: float, step: float = 0.1, each=None) -> list[tuple[float, tuple]]:
    out, n = [], round((end - start) / step)
    for i in range(1, n + 1):
        now = start + i * step
        if each:
            each(now)
        if action := r.tick(now):
            out.append((round(now, 1), action))
            if action[0] == "hangup":
                break
    return out


def acts(*a, **kw):
    return [x for _, x in run(*a, **kw)]


def near(t):
    return pytest.approx(t, abs=0.11)


def talking(who="person", disclosed=1.0, goodbye=0.0, checking=0.0) -> Rules:
    """They spoke at 1 s (words 1), the assistant at 2 s (words 2)."""
    r = Rules(max_seconds=600)
    r.connect(0)
    r.heard_callee(1)
    r.callee_words(1, 1)
    r.judge_callee(1, 1, who, 0)
    r.heard_assistant(2)
    r.judge_assistant(2, 2, disclosed, goodbye, checking)
    return r


def test_silent_pickup():
    r = Rules(max_seconds=600)
    r.connect(0)
    assert acts(r, 0, 80) == [("nudge", "hello"), ("nudge", "quiet"), ("nudge", "give_up"), ("hangup", "silence")]


def test_goodbye_ends_the_call_after_quiet():
    assert run(talking(goodbye=0.95), 2, 10) == [(near(4.5), ("hangup", "finished"))]


def test_a_request_after_goodbye_keeps_the_call_even_if_an_older_score_arrives_later():
    r = talking()
    r.callee_words(3, 4)
    r.judge_callee(3.2, 4, "person", 0.95)
    r.judge_assistant(3.3, 3, 1, 0.95, 0)  # the goodbye (words 3) was said before “one moment” (words 4)
    assert run(r, 3.3, 12) == []
    r.judge_assistant(12, 5, 1, 0.95, 0)
    assert acts(r, 12, 20) == [("hangup", "finished")]


def test_goodbye_waits_for_the_latest_words_to_be_judged():
    r = talking(goodbye=0.95)
    r.callee_words(3, 3)
    assert run(r, 3, 20) == [(near(6.0), ("hangup", "finished"))]


def test_the_owner_who_wants_the_end_gets_it():
    r = talking()
    r.leaving = 5.0
    def chatter(now):  # it does not come to an end by itself
        if now < 18:
            r.heard_assistant(now)
    assert run(r, 5, 40, each=chatter) == [(near(18.9), ("hangup", "finished"))]
    r = talking()
    r.leaving = 5.0
    assert run(r, 5, 60, each=r.heard_assistant) == [(near(29), ("hangup", "finished"))]


def test_thanks_after_goodbye_does_not_keep_the_call():
    r = talking(goodbye=0.95)
    r.callee_words(4, 3)
    r.judge_callee(4.1, 3, "person", 0.05)
    assert run(r, 4.1, 10) == [(near(6.5), ("hangup", "finished"))]


def test_noise_is_not_speech_and_a_quiet_voice_is():
    r = talking(goodbye=0.95)
    assert run(r, 2, 60, each=r.heard_callee) == [(near(10.5), ("hangup", "finished"))]
    r, seq = talking(goodbye=0.95), iter(range(3, 1000))

    def murmur(now):  # words, but never loud enough to count as sound
        n = next(seq)
        r.callee_words(now, n)
        r.judge_callee(now, n, "person", 0.1)
    assert run(r, 2, 20, each=murmur) == []


def test_only_words_rearm_the_silence_nudge():
    r = talking()
    assert acts(r, 2, 90, each=lambda now: r.heard_callee(now) if now % 16 < 0.2 else None).count(("nudge", "quiet")) == 1


def test_disclosure_is_asked_for_until_it_is_said():
    r = talking(disclosed=0)
    seen = run(r, 2, 14.9)
    assert seen == [(near(7), ("nudge", "disclose"))]
    r.heard_assistant(18)
    assert run(r, 18, 25) == [(near(19), ("nudge", "disclose"))]
    r.judge_assistant(25, 3, 0.9, 0, 0)
    r.callee_words(25, 4)
    assert run(r, 25, 39) == []


def test_a_disclosure_to_a_recording_does_not_count():
    r = talking(who="voicemail", disclosed=1)
    assert not r.disclosed
    r = talking(who="menu", disclosed=0)
    r.key_pressed()
    r.callee_words(20, 3)
    r.judge_callee(20, 3, "person", 0.9)
    assert run(r, 20, 30) == [(near(20.2), ("nudge", "greeted"))]  # the assistant has not spoken to this person yet
    r.heard_assistant(30)
    assert run(r, 30, 37) == [(near(35), ("nudge", "disclose"))]
    r = talking(who="person", disclosed=1)
    r.judge_callee(5, 3, "hold", 0)
    r.judge_callee(9, 4, "person", 0)
    assert r.disclosed  # the same people after a hold


def test_hold_is_silent_and_long_and_a_lookup_gets_more_patience():
    r = Rules(max_seconds=2000)
    r.connect(0)
    r.callee_words(1, 1)
    r.judge_callee(1, 1, "hold", 0)
    assert run(r, 1, 700) == [(near(601), ("hangup", "silence"))]
    r = talking()
    r.callee_words(3, 3)
    r.judge_callee(3, 3, "hold", 1)
    r.callee_words(10, 4)
    r.judge_callee(10, 4, "person", 0)  # an aside while still looking
    assert run(r, 10, 280) == [(near(70), ("nudge", "quiet")), (near(250), ("nudge", "give_up")), (near(260), ("hangup", "silence"))]


def test_hold_music_after_a_person_asked_to_wait_is_waited_out_in_silence():
    """A real switchboard: “ちょっと待ってくださいね”, a sigh, then 195 s of music, with short gaps in it."""
    def wait(until, music):
        r = talking(who="person", disclosed=1)
        r.max_seconds = 2000
        r.judge_callee(3, 3, "person", 1, 0.9)
        r.callee_words(9, 4)
        r.judge_callee(9, 4, "person", 0.1, 0.5)  # “どうしようかなぁ”, to themselves
        out = []
        for k in range(100, until * 10):
            now = k / 10
            if music(now):
                r.heard_callee(now)
            if a := r.tick(now):
                out.append((round(now), a))
                if a[0] == "hangup":
                    break
        return out
    assert wait(205, lambda t: t % 30 > 4) == []
    # It may also be a room in which the phone was put down and forgotten: asked twice, then it is over.
    assert wait(800, lambda t: True) == [(pytest.approx(255, abs=2), ("nudge", "quiet")), (pytest.approx(501, abs=6), ("nudge", "quiet")), (pytest.approx(609, abs=2), ("hangup", "silence"))]
    ended = wait(500, lambda t: t < 100)  # the music stops and nobody comes
    assert [a for _, a in ended] == [("nudge", "quiet"), ("nudge", "give_up"), ("hangup", "silence")] and ended[0][0] >= 107


def test_coming_back_after_giving_up_keeps_the_call():
    r = talking()
    assert acts(r, 2, 48) == [("nudge", "quiet"), ("nudge", "give_up")]
    r.callee_words(48, 3)
    r.judge_callee(48, 3, "person", 0.9)
    assert run(r, 48, 62) == []


def test_menu_and_unasked_question_are_delegated_by_force():
    assert run(talking(who="menu"), 2, 5) == [(near(3), ("delegate", "menu"))]
    r = talking(checking=0.9)
    assert run(r, 2, 6) == [(near(4), ("delegate", "checking"))]
    r = talking(checking=0.9)
    r.delegation_started(2.5)
    assert run(r, 2.5, 14) == []  # already at work


def test_a_backend_that_never_asks_ends_in_a_plain_answer():
    r = talking(checking=0.9)
    seen = []
    for t in range(2, 9):
        seen += acts(r, t, t + 1)
        r.delegation_ended()
    assert seen == [("delegate", "checking"), ("delegate", "checking"), ("nudge", "cannot_ask")]


def test_waiting_for_the_owner_never_hangs_up_on_silence():
    r = talking(checking=0.9)
    r.question_asked(2)
    assert set(acts(r, 2, 80)) == {("nudge", "waiting")}
    r.question_closed()
    r.judge_assistant(80, 3, 1, 0, 0.9)  # “…and will call back” still scored as checking
    r.heard_assistant(80)
    assert run(r, 80, 90) == []


def test_voicemail_ends_after_the_message():
    r = talking(who="voicemail")
    for i in range(150):
        r.heard_assistant(5 + i * 0.02)
    assert run(r, 8, 20) == [(near(11), ("hangup", "voicemail"))]
    assert acts(talking(who="voicemail"), 2, 100) == [("hangup", "silence")]


def test_refused_scores_are_ignored():
    r = talking(goodbye=0.95)
    r.judge_callee(2.1, 3, None, None)
    r.judge_assistant(2.1, 3, None, None, None)
    assert r.who == "person" and acts(r, 2.1, 10) == [("hangup", "finished")]


def test_time_limit():
    r = Rules(max_seconds=180)
    r.connect(0)
    r.callee_words(1, 1)
    r.judge_callee(1, 1, "person", 0)
    n = iter(range(2, 10000))
    assert acts(r, 0, 200, each=lambda now: r.callee_words(now, next(n))) == [("nudge", "wrap_up"), ("hangup", "time-limit")]


def test_long_messages_are_split_not_cut():
    text = "改成五个人。" * 200 + "end"
    parts = chunks(text)
    assert "".join(parts) == text and len(parts) == 3 and max(map(len, parts)) <= 420
    assert chunks("a" * 1000) == ["a" * 1000] and chunks("") == [""]


def test_playback_catches_up_in_pauses_only():
    p = Playback()
    p.put(LOUD * 10 + SILENCE * 50 + LOUD * 10)
    out = [p.get() for _ in range(40)]
    assert out[:10] == [LOUD] * 10 and out.count(LOUD) == 20
    assert out[10:18] == [SILENCE] * 8 and out[18] == LOUD
    p.put(SILENCE * 3)  # no backlog: a pause is left alone
    assert [p.get() for _ in range(3)] == [SILENCE] * 3 and p.depth == 0 and p.get() == SILENCE


@pytest.mark.parametrize("raw,number", [
    ("03-1234-5678", "0312345678"), ("+81 90 1234 5678", "09012345678"), ("（03）1234−5678", "0312345678"), ("０３１２３４５６７８", "0312345678"),
    ("184-03-1234-5678", "1840312345678"), ("0120-000-000", "0120000000"), ("050 1234 5678", "05012345678"), ("600", "600"), ("701", "701")])
def test_numbers(raw, number):
    assert check_number(raw) == (number, "")


@pytest.mark.parametrize("raw", ["110", "１１９", "184110", "186184110", "+81110", "1190000", "911", "*21*0312345678#", "1420", "1421", "14210312345678",
                                 "117", "0990-123-456", "184-0990-123-456", "0033-0990-123456", "122-0990-123456", "0077-7-0312345678",
                                 "١١٩", "٠٣١٢٣٤٥٦٧٨", "", "abc", "12", "0312345", "+0312345678"])
def test_blocked_numbers(raw):
    with pytest.raises(ValueError):
        check_number(raw)


@pytest.mark.parametrize("raw", ["0570-000-000", "0180-99-1234", "+1 212 555 0100", "010-1-212-555-0100", "184-010-82-2-1234-5678"])
def test_costly_numbers_warn(raw):
    assert check_number(raw)[1]


async def test_transcript_segments_and_translation():
    events = []

    async def translate(text, context):
        if "bad" in text:
            raise RuntimeError("no")
        return f"<{text}|{len(context)}>"

    t = Transcript(events.append, translate)
    for d in ("はい、", "さくら亭で", "す。ご予約", "でしょうか"):
        t.add("callee", d, 0, 1.0)
    t.add("assistant", "もしもし", 5, 1.5)
    t.tick(2.0)
    assert [s.text for s in t.segments] == ["はい、さくら亭です。"]
    t.tick(3.0)
    t.add("callee", "申し訳ございません、19時は満席でして、二十時でしたらご用意できます、いかが", 9, 3.0)
    t.add("assistant", "bad.", 9, 3.0)
    await t.finish()
    assert [s.text for s in t.segments] == ["はい、さくら亭です。", "ご予約でしょうか", "もしもし", "申し訳ございません、19時は満席でして、二十時でしたらご用意できます、", "bad.", "いかが"]
    assert t.segments[0].translation == "<はい、さくら亭です。|0>" and t.segments[4].translation == ""
    assert [e for e in events if e.get("error")] == [{"type": "translation", "id": 6, "text": "", "error": "no"}]
    assert [m["role"] for m in t.history()][:3] == ["user", "user", "assistant"]


async def test_translation_drops_a_trailing_comma():
    from types import SimpleNamespace

    from hedy_agent import text
    from hedy_agent.config import Config
    asked = []

    async def create(**k):
        asked.append(k["input"])
        return SimpleNamespace(output_text=" 好的。 ")
    client = SimpleNamespace(responses=SimpleNamespace(create=create))
    assert await text.translator(Config(), client, SimpleNamespace(language="中文"), SimpleNamespace(callee="店"))("はい、", []) == "好的。"
    assert "<line>はい</line>" in asked[0]


def test_the_answer_waits_for_a_pause():
    r = Rules(max_seconds=600)
    r.connect(0)
    r.question_asked(10)
    assert not r.answer_due(11)
    r.answer_arrived(11)
    assert not r.answer_due(11)  # “one moment, please” has not been said yet
    r.heard_assistant(12)
    assert not r.answer_due(13)
    r.heard_callee(13.2)  # “sure”
    assert not r.answer_due(15) and r.answer_due(15.3)
    r.heard_callee(18.9)
    assert r.answer_due(19)  # but not for ever
    r.heard_assistant(19)  # it has begun to talk by itself: not into its sentence
    assert not r.answer_due(19.5) and r.answer_due(20.3)
    r.heard_assistant(27)
    assert r.answer_due(27.1)
    r.question_closed()
    assert not r.answer_due(19)


def test_a_person_who_asked_to_wait_is_not_pestered():
    for wait, nudged in ((0.9, False), (0.1, True)):
        r = Rules(max_seconds=600)
        r.connect(0)
        r.heard_assistant(1)
        r.callee_words(2, 1)
        r.judge_callee(2, 1, "person", 1, wait)
        r.disclosed = True
        assert (r.tick(20) == ("nudge", "quiet")) == nudged
        assert nudged or r.tick(55) is None and r.tick(63) == ("nudge", "quiet")


def test_patience_ends_when_they_are_back():
    r = talking(who="person", disclosed=1)
    r.judge_callee(3, 3, "person", 1, 0.9)  # “one moment”
    r.callee_words(10, 4)
    r.judge_callee(10, 4, "person", 1, 0.0)  # “thanks for waiting, what name is it?”
    assert run(r, 10, 27)[0] == (near(25), ("nudge", "quiet"))


def test_a_goodbye_leaves_time_for_what_the_owner_added():
    r = talking(who="person", disclosed=1)
    r.judge_assistant(3, 3, 1, 0.95, 0)
    r.owner_told(4)
    assert run(r, 4, 12) == [(near(10), ("hangup", "finished"))]


def test_no_apology_for_waiting_once_the_answer_is_here():
    r = talking(who="person", disclosed=1)
    r.question_asked(14.5)
    r.answer_arrived(16.5)
    assert run(r, 16.5, 18.4) == []


def test_a_late_one_moment_still_gets_its_pause():
    r = talking(who="person", disclosed=1)
    r.question_asked(10)
    r.answer_arrived(12)
    for t in range(12, 20):
        r.heard_callee(t)  # they talk on
    r.heard_assistant(19.8)
    r.judge_assistant(19.8, 5, 1, 0, 0.9)  # only now “one moment, please”
    assert not r.answer_due(20.5) and r.answer_due(21.9)


def test_waiting_before_the_answer_does_not_use_up_the_call():
    r = Rules(max_seconds=300)
    r.connect(0, answered=False)
    for n, t in enumerate(range(10, 1200, 90), 1):  # the queue speaks every 90 s, in between there is music
        r.callee_words(t, n)
        r.judge_callee(t, n, "announcement", 0.1)
        assert run(r, t, t + 89, 1, each=lambda now: (r.heard_callee(now), r.heard_voice(now))) == [] or t + 89 > 1200
    assert r.tick(1201) == ("hangup", "time-limit")
    r.answered = 1000
    assert r.left(1201) == 99


def test_only_music_before_the_answer_is_an_unanswered_call():
    r = Rules(max_seconds=300)
    r.connect(0, answered=False)
    r.heard_callee(59)
    assert r.tick(59) is None and r.tick(60) == ("hangup", "no-answer")


def test_an_answer_after_a_long_queue_starts_the_clocks_anew():
    for who in ("menu", "announcement"):
        r = Rules(max_seconds=300)
        r.connect(0, answered=False)
        r.callee_words(5, 1)
        r.judge_callee(5, 1, who, 0.1)
        r.key_pressed()
        assert run(r, 5, 160, 1, each=r.heard_voice) == []
        r.answer(160)
        assert run(r, 160, 170, 1, each=r.heard_callee) == []


def test_only_ringback_after_a_notice_is_no_answer():
    r = Rules(max_seconds=300)
    r.connect(0, answered=False)
    r.callee_words(5, 1)
    r.judge_callee(5, 1, "announcement", 0.1)
    assert run(r, 5, 200, 1, each=r.heard_callee) == [(75, ("hangup", "no-answer"))]


def test_a_recording_that_says_call_later_ends_the_call():
    r = Rules(max_seconds=300)
    r.connect(0, answered=False)
    r.callee_words(5, 1)
    r.judge_callee(5, 1, "announcement", 0.1, over="busy")
    r.callee_words(7, 2)
    r.judge_callee(7, 2, "hold", 0.1, over="no")  # “… please hold the line”
    assert run(r, 7, 30, each=r.heard_voice) == []
    r.callee_words(30, 3)
    r.judge_callee(30, 3, "announcement", 0.1, over="busy")
    assert run(r, 30, 40, each=r.heard_voice) == [(near(34), ("hangup", "busy"))]


def test_a_person_who_says_they_are_closed_is_not_cut_off():
    r = talking()
    r.callee_words(3, 3)
    r.judge_callee(3, 3, "person", 0.1, over="closed")
    assert run(r, 3, 12) == []


def test_a_key_that_is_clear_is_chosen_while_the_recording_speaks():
    r = Rules(max_seconds=300)
    r.connect(0, answered=False)
    each = lambda now: (r.heard_callee(now), r.heard_voice(now))
    r.callee_words(5, 1)
    r.judge_callee(5, 1, "menu", 0.1, key=0.2)
    assert run(r, 5, 6, each=each) == []
    r.callee_words(6, 2)
    r.judge_callee(6, 2, "menu", 0.1, key=0.9)
    assert run(r, 6, 8, each=each) == [(near(6), ("delegate", "menu"))]
    r.judge_callee(8, 2, "menu", 0.1, key=0.9)
    assert run(r, 8, 9, each=each) == []  # the first one has not come back yet
    r.key_pressed()
    r.delegation_ended()
    assert run(r, 9, 11, each=each) == []


def test_music_in_a_queue_before_the_answer_is_waited_out():
    r = Rules(max_seconds=300)
    r.connect(0, answered=False)
    r.callee_words(5, 1)
    r.judge_callee(5, 1, "menu", 0.1)
    r.key_pressed()
    music = lambda now: (r.heard_callee(now), r.heard_voice(now))
    assert run(r, 5, 1300, 1, each=music) == [(1200, ("hangup", "time-limit"))]
    r.answer(1000)
    assert run(r, 1000, 1010, 1, each=music) == []


def test_whoever_picks_up_is_not_cut_off_by_what_a_recording_said_before():
    r = Rules(max_seconds=300)
    r.connect(0, answered=False)
    r.callee_words(5, 1)
    r.judge_callee(5, 1, "menu", 0.1, over="busy", key=0.9)
    r.answer(6)
    assert run(r, 6, 20, each=r.heard_callee) == []
    r.callee_words(20, 2)
    r.judge_callee(20, 2, "hold", 0.1, over="closed")  # somebody went to look
    assert run(r, 20, 60) == []


def test_talking_with_a_person_is_remembered():
    r = Rules(max_seconds=300)
    r.connect(0, answered=False)
    r.judge_callee(1, 1, "person", 0.1)
    r.heard_assistant(9)
    r.answer(10)
    r.judge_callee(11, 2, "person", 0.1)
    r.heard_assistant(12)
    assert not r.talked
    r.heard_assistant(18)
    assert r.talked


def test_while_the_owners_phone_rings_nothing_ends_the_call():
    r = Rules(max_seconds=300)
    r.connect(0)
    r.callee_words(1, 1)
    r.judge_callee(1, 1, "person", 0.1)
    r.heard_assistant(2)
    r.hand_over()
    r.judge_assistant(3, 2, 0.9, 0.95, 0.9)  # “I will put them on” may sound like a goodbye, or like a look-up
    assert [what for _, what in run(r, 3, 40)] == [("nudge", "waiting")] * 2
    r.back(40, 30)
    assert r.left(40) == 290 and run(r, 40, 50) == []


def test_a_busy_line_that_lets_the_caller_wait_is_not_left():
    r = Rules(max_seconds=300)
    r.connect(0, answered=False)
    r.callee_words(5, 1)
    r.judge_callee(5, 1, "announcement", 0.1, over="busy", stay=0.8)  # “… hold the line, or call again later”
    assert run(r, 5, 30, each=r.heard_voice) == []
    r.callee_words(30, 2)
    r.judge_callee(30, 2, "announcement", 0.1, over="busy", stay=0.1)
    assert run(r, 30, 40, each=r.heard_voice)[0][1] == ("hangup", "busy")


def test_the_owners_time_in_a_queue_does_not_count():
    r = Rules(max_seconds=300)
    r.connect(0, answered=False)
    r.back(1260, 1200)
    assert r.left(1260) == 1140
    r.hand_over()
    assert r.tick(5000) != ("hangup", "time-limit")


def test_a_busy_recording_is_nothing_to_ask_the_owner_about():
    r = Rules(max_seconds=300)
    r.connect(0, answered=False)
    r.judge_callee(1, 1, "menu", 0, over="no", stay=0)
    assert not r.nobody_asks  # it can ask for a number that only the owner knows
    r.judge_callee(2, 2, "menu", 0, over="busy", stay=0)
    assert r.nobody_asks
    r.answer(3)
    assert not r.nobody_asks


def test_a_busy_recording_that_begins_again_has_said_everything():
    for looped, now in ((False, None), (True, ("hangup", "busy"))):
        r = Rules(max_seconds=300)
        r.connect(0, answered=False)
        r.callee_words(10, 1)
        r.judge_callee(10.2, 1, "announcement", 0, over="busy", stay=0)
        r.looped = looped
        r.callee_words(12.5, 2)
        r.judge_callee(12.6, 2, "announcement", 0, over="busy", stay=0)
        assert r.given_up == "busy" and r.tick(12.7) == now
        r.judge_callee(12.8, 3, "announcement", 0, over="busy", stay=0.9)
        assert r.tick(12.9) != ("hangup", "busy")  # whoever may wait stays


@pytest.mark.parametrize("stay, who", [(0.9, "announcement"), (None, "hold")])
def test_a_queue_that_repeats_its_recording_is_not_left(stay, who):
    r = Rules(max_seconds=300)
    r.connect(0, answered=False)
    r.callee_words(5, 1)
    r.judge_callee(5.2, 1, who, 0, over="busy" if stay else "", stay=stay)  # "all lines are busy, please hold"
    r.looped = True
    r.callee_words(12.5, 2)
    r.judge_callee(12.6, 2, who, 0, over="busy", stay=0.0)  # only the first half of it again
    r.callee_words(15, 3)
    assert r.tick(15.1) != ("hangup", "busy")


def test_the_callee_who_asks_for_the_owner_gets_them_without_the_model():
    r = talking(who="person", disclosed=1)
    r.callee_words(10, 5)
    r.judge_callee(10.1, 5, "person", 1, 0, wants=0.9)
    r.heard_callee(10.3)
    assert r.tick(10.4) is None  # they are still speaking
    assert r.tick(10.8) == ("put_through", "") and r.tick(10.9) is None
    r.hand_over()
    r.callee_words(12, 6)
    r.judge_callee(12.1, 6, "person", 0, 0, wants=0.9)  # “I am waiting for them”
    assert r.tick(13) is None
    r.back(30, 15)
    r.judge_callee(30.1, 6, "person", 0, 0, wants=0.9)  # a late score of words from before
    assert r.tick(31) is None
    r.callee_words(40, 7)
    r.judge_callee(40.1, 7, "person", 1, 0, wants=0.9)
    assert r.tick(41) == ("put_through", "")


def test_a_recording_or_a_wish_taken_back_does_not_ring_the_owner():
    r = talking(who="person", disclosed=1)
    r.callee_words(10, 5)
    r.judge_callee(10.1, 5, "person", 1, 0, wants=0.8)
    r.heard_callee(10.3)
    r.callee_words(10.4, 6)
    assert r.tick(11.2) is None  # what they have added is not judged yet
    r.judge_callee(11.3, 6, "person", 1, 0, wants=0.1)
    assert r.tick(11.5) is None
    r.callee_words(12, 7)
    r.judge_callee(12.1, 7, "announcement", 0, 0, wants=0.9)
    assert r.tick(13) is None


def test_the_assistants_return_is_not_taken_for_a_promise():
    r = talking(who="person", disclosed=1)
    r.back(30, 15)
    r.judge_assistant(33, 9, None, 0, 0.95)  # “AIアシスタントに代わりました”
    r.heard_assistant(33)
    assert [r.tick(t) for t in (36, 40, 44)] == [None, None, None]
    r.judge_assistant(45, 10, None, 0, 0.95)
    r.heard_assistant(45)
    assert r.tick(47.5) == ("delegate", "checking")


def test_a_wish_outlasts_a_late_scrap_of_its_sentence():
    r = talking(who="person", disclosed=1)
    r.callee_words(10, 5)
    r.heard_callee(10.2)
    r.callee_words(10.5, 6)
    r.judge_callee(10.6, 5, "person", 1, 0, wants=0.95)
    r.heard_assistant(10.8)
    r.judge_callee(11, 6, "person", 0.5, 0, wants=0.1)  # scored after the assistant has begun
    assert r.tick(11.1) == ("put_through", "")


def test_nobody_asks_for_the_owner_they_believe_to_talk_with():
    r = Rules(max_seconds=600)
    r.connect(0)
    r.callee_words(1, 1)
    r.judge_callee(1.1, 1, "person", 1, 0)
    r.hand_over()
    r.back(30, 20, heard=True)
    r.callee_words(33, 2)
    r.judge_callee(33.2, 2, "person", 0, 0, wants=0.9)  # “火曜日の15時、空いてますよ”
    assert r.tick(34) is None
    r.heard_assistant(35)
    r.callee_words(38, 3)
    r.judge_callee(38.2, 3, "person", 1, 0, wants=0.9)
    assert r.tick(39) == ("put_through", "")


def test_nobody_hangs_up_on_a_thought():
    r = Rules(max_seconds=600)
    r.connect(0)
    r.callee_words(1, 1)
    r.judge_callee(1.1, 1, "person", 0, 0)
    r.judge_assistant(4, 2, 0.9, 0.95, 0)
    r.heard_assistant(4)
    r.callee_words(5, 3)
    r.judge_callee(5.2, 3, "person", 0.4, 0)
    r.floor = True
    assert r.tick(8) is None
    r.floor = False
    assert r.tick(8.1) == ("hangup", "finished")


# ---- the greeting ----


def picked_up(who="person", seconds=1.5):
    r = Rules(max_seconds=300)
    r.connect(0)
    assert run(r, 0.5, 0.5 + seconds, each=r.heard_callee) == []
    r.callee_words(0.5 + seconds, 1)
    r.judge_callee(0.6 + seconds, 1, who, 1)
    return r


def greetings(r, start, end, **more):
    return [t for t, what in run(r, start, end, **more) if what == ("nudge", "greeted")]


def test_it_is_told_to_begin_once_a_person_has_greeted():
    assert greetings(picked_up(), 2.1, 3) == [near(2.2)]
    assert greetings(picked_up("menu"), 2.1, 9) == greetings(picked_up("voicemail"), 2.1, 9) == []
    r = picked_up()
    r.saying = True  # it has begun by itself
    assert greetings(r, 2.1, 3) == []
    r = picked_up()
    r.heard_assistant(2.1)
    assert greetings(r, 2.1, 9) == []


def test_after_an_announcement_it_does_not_wait_for_the_judge():
    r = picked_up("announcement")
    assert greetings(r, 2.1, 5) == []  # that was the announcement itself
    assert greetings(r, 5, 5.5, each=r.heard_callee) == [] and greetings(r, 5.5, 8) == []  # a click, or a first syllable
    assert greetings(r, 10, 12, each=r.heard_callee) == []
    assert greetings(r, 12, 14) == [near(12.2)]
    r.callee_words(12.6, 2)
    r.judge_callee(12.7, 2, "person", 1)  # the judge says so, too, and it has been told already
    assert greetings(r, 14, 20) == []
    assert greetings(r, 20, 21, each=r.heard_callee) == [] and greetings(r, 21, 25) == [near(21.2)]  # but it has not begun, and they ask again


def test_what_was_not_heard_was_not_said():
    r = talking(who="person", disclosed=1)
    r.judge_assistant(3, 8, 1, 0, 0)
    r.unsaid(range(7, 9))
    assert r.disclosed  # it was in what they have heard before
    r = picked_up()
    r.heard_assistant(3)
    r.judge_assistant(3, 4, 1, 1, 0)
    r.unsaid(range(4, 6), goodbye=False)
    assert not r.disclosed and r.goodbye
    r.unsaid(range(4, 6))
    assert not r.goodbye
    r.judge_assistant(4, 5, 1, 1, 0)  # a score that comes late
    assert not r.disclosed and not r.goodbye
    r.judge_assistant(5, 6, 1, 0, 0)
    assert r.disclosed


def test_a_queue_is_not_greeted_again_and_again():
    r, told = picked_up("announcement"), []
    for start in range(20, 200, 20):
        told += greetings(r, start, start + 5, each=r.heard_callee) + greetings(r, start + 5, start + 20)
    assert len(told) == 2


def test_a_tone_is_no_greeting():
    r = picked_up("hold")
    assert greetings(r, 10, 12, each=lambda now: r.heard_callee(now, tone=True)) == greetings(r, 12, 14) == []


def test_a_greeting_that_sounded_like_a_recording_is_not_answered_twice():
    for spoken, again in ((3, 0), (0, 1)):
        r = picked_up("announcement")
        assert greetings(r, 10, 12, each=r.heard_callee) == [] and len(greetings(r, 12, 14)) == 1
        run(r, 14, 14 + spoken, each=lambda now: r.heard_assistant(now, 0.1))
        run(r, 18, 18.4, each=r.heard_callee)
        r.callee_words(18.4, 5)
        r.judge_callee(18.5, 5, "person", 1)
        assert len(greetings(r, 18.5, 25)) == again


def test_who_asks_to_wait_is_not_greeted():
    r = picked_up()
    r.judge_callee(2.1, 1, "person", 0.2, 0.9)
    assert greetings(r, 2.1, 20) == []


def test_somebody_new_after_the_hold_is_told_who_calls():
    r = picked_up("hold")
    r.judge_assistant(3, 2, 1, 0, 0)
    assert not r.disclosed
    r.callee_words(20, 5)
    r.judge_callee(20, 5, "person", 1)
    r.heard_assistant(21)
    assert ("nudge", "disclose") in [what for _, what in run(r, 21, 30)]


def test_the_owner_has_done_the_greeting():
    r = picked_up()
    r.hand_over()
    r.back(30, 20, heard=True)
    r.callee_words(33, 2)
    r.judge_callee(33.2, 2, "person", 0, 0)
    assert greetings(r, 34, 60) == []


def test_what_waits_to_be_said_counts_as_speech():
    r = talking(who="person", disclosed=1)
    r.judge_assistant(3, 9, 0.9, 0.95, 0)  # a goodbye
    r.saying = True
    assert run(r, 3, 12) == []
    r.saying = False
    assert run(r, 12, 13) == [(near(12), ("hangup", "finished"))]
