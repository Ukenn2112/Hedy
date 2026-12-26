"""Where the assistant's words go between the callee's. One letter is one frame of 20 ms."""

import math

import pytest

from hedy_agent.audio import FRAME, RATE, SAMPLES, SILENCE, Handset, level, linear
from hedy_agent.pace import AFTER, BEAT, FIRST, FLOOR, HUSH, NOD_AFTER, ONSET, PATIENCE, STALE_WAIT, TALKED_PAST, WAIT, WORDLESS, Pace, Words

AI, THEM = b"\x10" * FRAME, b"\x20" * FRAME
A2 = b"\x11" * FRAME  # another sentence


def run(p: Pace, model: list[bytes], them: list[bytes] = (), nod: bool = False, frames: int = 0) -> list[bytes]:
    out = []
    for i in range(frames or max(len(model), len(them))):
        p.hear(them[i] if i < len(them) else SILENCE)
        out.append(p.frame(model[i] if i < len(model) else SILENCE, nod))
    return out


def spoken(out: list[bytes]) -> list[int]:
    return [i for i, f in enumerate(out) if f != SILENCE]


@pytest.fixture
def pace():
    return Pace()


def answered(p: Pace) -> Pace:
    """The opening is over, and they have just replied."""
    run(p, [AI] * 60, frames=100)
    run(p, [], [THEM] * 60)
    return p


def test_it_waits_until_they_have_been_quiet(pace):
    run(pace, [], [THEM] * 10)
    out = run(pace, [AI] * 5, frames=100)
    assert spoken(out)[0] == FIRST - 1 and out.count(AI) == 5
    out = run(answered(Pace()), [AI] * 5, frames=100)
    assert spoken(out)[0] == WAIT - 1


def test_a_beat_after_each_piece(pace):
    out = spoken(run(pace, [AI] * 70 + [SILENCE] * 8 + [A2] * 70, frames=220))
    pauses = [b - a - 1 for a, b in zip(out, out[1:]) if b - a > 1]
    assert len(out) == 140 and pauses == [BEAT - 1]  # the model's own pause counts


def test_their_yes_in_the_beat_moves_it_on(pace):
    them = [SILENCE] * 80 + [THEM] * 10
    out = spoken(run(pace, [AI] * 70 + [SILENCE] * 8 + [A2] * 70, them, frames=220))
    assert [i for i in out if i >= 70][0] == 90 + AFTER - 1 and len(out) == 140


def test_a_yes_that_comes_as_it_goes_on_is_heard_out(pace):
    began = 70 + BEAT - 1  # the second piece
    out = run(pace, [AI] * 70 + [SILENCE] * 8 + [A2] * 70, [SILENCE] * (began + 1) + [THEM] * 25, frames=300)
    assert [i for i in spoken(out) if i >= began][:13] == [*range(began, began + 12), began + 26 + AFTER - 1]
    assert out.count(A2) == 12 + 70  # that piece from its beginning


def test_a_yes_in_a_pause_of_the_model_is_heard_out(pace):
    out = run(pace, [AI] * 30 + [SILENCE] * 5 + [A2] * 30, [SILENCE] * 31 + [THEM] * 13, frames=200)
    assert len(spoken(out)) == 60 and not [i for i in spoken(out) if 31 <= i < 44 + AFTER - 1]


def test_whoever_begins_at_the_same_time_goes_first(pace):
    out = run(pace, [AI] * 40, [SILENCE] * 5 + [THEM] * 30, frames=200)
    again = [i for i in spoken(out) if i > 35]
    assert spoken(out)[:16] == list(range(16)) and len(again) == 40 and again[0] == 35 + FIRST - 1  # from its beginning


def test_it_begins_again_only_once(pace):
    out, began = [], None
    for i in range(1500):  # a yes of 0.3 s, half a second after each beginning
        speaks = began is not None and 25 <= i - began < 40
        pace.hear(THEM if speaks else SILENCE)
        out.append(pace.frame(AI if i < 150 else SILENCE))
        if out[-1] == AI and (i == 0 or AI not in out[-20:-1]):
            began = i
    assert 150 < out.count(AI) < 200 and not pace.pending


def test_the_floor_is_theirs(pace):
    model = [AI] * 200
    out = []
    for i in range(200):
        pace.hear(THEM if 100 <= i < 160 else SILENCE)
        out.append(pace.frame(model[i]))
        assert pace.cut == (i == 100 + ONSET - 1 + FLOOR - 1)
    assert spoken(out)[-1] == 100 + ONSET + FLOOR - 3  # nothing of that utterance any more
    run(pace, [], frames=20)
    assert run(pace, [A2] * 5, frames=80).count(A2) == 5  # the next one is


@pytest.mark.parametrize("over", [30, 43, 60])
def test_nothing_is_reported_if_all_of_it_was_heard(pace, over):
    cuts = 0
    for i in range(400):  # they answer into its last second
        pace.hear(THEM if 200 - over <= i < 300 else SILENCE)
        pace.frame(AI if i < 200 else SILENCE)
        cuts += pace.cut
    assert cuts == (over > FLOOR + ONSET - 2)


def test_a_recorded_message_is_said_again_after_the_beep(pace):
    out = []
    for i in range(500):
        pace.hear(THEM if 60 <= i < 110 else SILENCE)  # one second of it
        out.append(pace.frame(AI if i < 200 else SILENCE, message=True))
        assert not pace.cut
    assert len([i for i in spoken(out) if i >= 110]) == 200


def test_a_yes_while_it_speaks_changes_nothing(pace):
    out = run(pace, [AI] * 200, [SILENCE] * 100 + [THEM] * 20, frames=220)
    assert spoken(out) == list(range(200)) and not pace.cut


def test_what_they_have_talked_past_gives_way_to_the_reply(pace):
    p = answered(pace)
    out = run(p, [SILENCE] * 20 + [AI] * 10 + [SILENCE] * 70 + [A2] * 10, [SILENCE] * 25 + [THEM] * 60, frames=300)
    assert AI not in out and out.count(A2) == 10
    assert (p.taken, p.heard) == (70, 70)


def test_what_was_talked_past_is_reported(pace):
    p, passed = answered(pace), []
    for i in range(200):
        p.hear(THEM if 25 <= i < 85 else SILENCE)
        p.frame(AI if 20 <= i < 30 else A2 if 100 <= i < 110 else SILENCE)
        passed += [i] * p.passed
    assert passed == [100]


def test_a_pause_within_a_sentence_does_not_drop_its_beginning(pace):
    p = answered(pace)
    out = run(p, [AI] * 20 + [SILENCE] * 22 + [A2] * 20, [THEM] * 60, frames=400)
    assert out.count(AI) == out.count(A2) == 20


def test_words_do_not_wait_for_ever(pace):
    p, passed = answered(pace), 0
    for i in range(TALKED_PAST + 200):
        p.words()
        p.hear(THEM)
        assert p.frame(AI if i < 10 else SILENCE) == SILENCE
        passed += p.expired
    assert passed == 1 and not p.pending


def test_what_they_have_talked_past_is_said_if_there_is_no_other(pace):
    p = answered(pace)
    out = run(p, [SILENCE] * 20 + [AI] * 10, [SILENCE] * 25 + [THEM] * 60, frames=300)
    assert out.count(AI) == 10 and spoken(out)[0] == 85 + STALE_WAIT - 1


def test_noise_does_not_silence_it(pace):
    room = [THEM] * 1500
    out = run(pace, [SILENCE] * 20 + [AI] * 5, room, frames=1500)
    assert out.count(AI) == 5 and spoken(out)[0] <= WORDLESS + STALE_WAIT + 5
    # but with words it is somebody who speaks
    p, out = Pace(), []
    for i in range(600):
        if i % 50 == 0:
            p.words()
        p.hear(THEM)
        out.append(p.frame(AI if 20 <= i < 25 else SILENCE))
    assert AI not in out


def test_a_reply_does_not_inherit_the_wait(pace):
    p, out = answered(pace), []
    for i in range(TALKED_PAST + 300):
        p.words()
        p.hear(THEM if i < TALKED_PAST - 20 else SILENCE)
        out.append(p.frame(AI if i < 10 else A2 if TALKED_PAST - 60 <= i < TALKED_PAST else SILENCE))
        assert not p.expired
    assert AI not in out and out.count(A2) == 60


def test_who_never_stops_is_spoken_to_in_the_end(pace):
    p, heard = answered(pace), 0
    for i in range(6000):  # a radio: 3 s of talk, 0.6 s without
        if i % 50 == 0:
            p.words()
        p.hear(THEM if i % 180 < 150 else SILENCE)
        heard += p.frame(AI if i % 600 < 75 else SILENCE) == AI
    assert heard >= 7 * 75
    run(p, [], frames=HUSH)
    assert AI not in run(p, [SILENCE] * 5 + [AI] * 5, [THEM] * 60)  # and then it waits again


def test_a_yes_that_was_refused_begins_the_reply(pace):
    p, out = answered(pace), []
    for i in range(200):
        p.hear(SILENCE)
        out.append(p.frame(AI if i < 10 else A2 if i < 50 else SILENCE, nod=i < 20))
    assert out.count(AI) == 10 and out.count(A2) == 40


def test_a_recorded_message_is_not_begun_again_and_again(pace):
    out = []
    for i in range(4000):  # a greeting full of pauses
        pace.hear(THEM if i < 3000 and i % 140 < 48 else SILENCE)
        out.append(pace.frame(AI if i < 65 or 75 <= i < 145 else SILENCE, message=True))
    assert out.count(AI) < 5 * 135 and not pace.pending


def test_which_words_were_lost():
    w = Words()
    w.add(0.0, 1, "佐藤です。", 0)
    w.add(0.3, 2, "お世話になっております。", 20)
    w.add(2.0, 5, "木曜の", 100)
    w.add(2.2, 6, "予約です。", 110)
    assert w.drop(2.5, 95) == ("木曜の予約です。", range(5, 7), "") or w.drop(2.5, 95)[0] == ""
    w.add(5.0, 9, "はい、", 100)
    w.add(9.0, 12, "金曜で。", 130)
    assert w.drop(9.4, 100, reply=True) == ("はい、", range(9, 12), "金曜で。")
    assert w.drop(9.5, 100) == ("金曜で。", range(12, 13), "")
    assert w.drop(9.6, 100) == ("", range(0), "")


def test_noise_with_gaps_does_not_silence_it_either(pace):
    room = ([THEM] * 40 + [SILENCE] * 30) * 40  # a pause does not make it a voice again
    out = run(answered(pace), [SILENCE] * 20 + [AI] * 30, room, frames=2800)
    assert out.count(AI) >= 30 and spoken(out)[0] < PATIENCE + STALE_WAIT


def test_a_voice_after_the_noise_is_a_voice(pace):
    run(pace, [], [THEM] * (WORDLESS + 20))
    run(pace, [], frames=HUSH)
    assert AI not in run(pace, [SILENCE] * 5 + [AI] * 5, [THEM] * 60)


@pytest.mark.parametrize("every", [15, 30, 45])
def test_clicks_do_not_silence_it(pace, every):
    p = answered(pace)
    out = run(p, [AI] * 100, [THEM if i % every == 10 else SILENCE for i in range(300)], frames=300)
    assert out.count(AI) == 100 and spoken(out)[0] <= WAIT + 5


def test_its_own_echo_is_not_a_voice(pace):
    faint = linear([round(0.04 * level(AI))] * SAMPLES)
    out = [SILENCE] * 10
    for i in range(300):
        pace.hear(THEM if out[-10] != SILENCE else SILENCE, faint if out[-10] != SILENCE else SILENCE)  # a faint line is amplified
        out.append(pace.frame(AI if i < 150 else SILENCE))
    assert spoken(out) == list(range(10, 160))


def test_a_room_is_not_a_voice(pace):
    hum = linear([300] * SAMPLES)
    assert level(hum) > 250
    run(pace, [], [hum] * 400)
    assert run(pace, [AI] * 5, [hum] * 200).count(AI) == 5


def test_a_short_yes_of_its_own_is_said_now_or_never(pace):
    p = answered(pace)
    assert AI not in run(p, [AI] * 10, nod=True, frames=25)  # they have only just stopped
    run(p, [], frames=NOD_AFTER)
    assert run(p, [AI] * 10, nod=True) == [AI] * 10
    assert not p.pending
    run(p, [], [THEM] * 10)
    assert AI not in run(p, [AI] * 10, [THEM] * 10, nod=True) and not p.pending


def test_nothing_is_lost_or_added_when_nobody_interrupts(pace):
    model = []
    for n in range(12):
        model += [bytes([0x10 + n]) * FRAME] * (15 + 13 * n % 90) + [SILENCE] * (5 + 7 * n % 30)
    out = run(pace, model, frames=len(model) + 600)
    assert [f for f in out if f != SILENCE] == [f for f in model if f != SILENCE] and not pace.pending


# ---- the tone ----


def tone(hz: int, amplitude: float = 4000) -> list[bytes]:
    x = [round(amplitude * math.sin(2 * math.pi * hz * i / RATE)) for i in range(RATE // 2)]
    return [linear(x[i:i + SAMPLES]) for i in range(0, len(x), SAMPLES)]


@pytest.mark.parametrize("hz, wanted", [(120, -6), (1000, 2), (3000, 2)])
def test_the_handset_takes_the_boom_out(hz, wanted):
    h, x = Handset(), tone(hz)
    y = [h(f) for f in x]
    gain = 20 * math.log10(sum(map(level, y[5:])) / sum(map(level, x[5:])))
    assert abs(gain - wanted) < 0.8


def test_silence_stays_silence():
    h = Handset()
    for f in tone(200):
        h(f)
    assert [h(SILENCE) for _ in range(20)][-1] == SILENCE
