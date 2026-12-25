import pytest

from hedy_agent.audio import FRAME, SILENCE
from hedy_agent.live import Playback
from hedy_agent.turn import HOLD, SOUNDLESS, Turn, nods

LOUD = b"\x10" * FRAME


class Talk:
    """A callee and a model on one clock. The model's audio comes in as it is spoken, its words a little before or after."""

    def __init__(self, lead=0.2):
        self.turn, self.play, self.now, self.seq, self.lead = Turn(), Playback(), 100.0, 0, lead
        self.out, self.passed = [], []
        self.run(0.1)

    def callee(self, text="それで、", **scores):
        self.seq += 1
        self.turn.callee_words(self.now, self.seq, text)
        self.turn.judge(self.now, self.seq, scores.get("more"), scores.get("aloud"), scores.get("wait"))
        return self

    def words(self, text):
        if not self.turn.holds({"delta": text}, self.now):
            self.passed.append(text)

    def run(self, seconds, model=SILENCE, at=None):
        first = len(self.out)
        for i in range(round(seconds * 50)):
            self.now += 0.02
            self.play.put(model)
            if at and i == at[0]:
                self.words(at[1])
            self.out.append(self.turn.frame(self.now, self.play, True))
            self.passed += [e["delta"] for e in self.turn.released() if "delta" in e]
        return sum(f == LOUD for f in self.out[first:])

    def say(self, seconds, text, then=0.0):
        """How many frames of this the callee hears, up to `then` seconds after its end."""
        if self.lead > 0:
            self.words(text)
            return self.run(self.lead) + self.run(seconds, LOUD) + self.run(then)
        return self.run(seconds, LOUD, (round(-self.lead * 50), text)) + self.run(then)


@pytest.fixture(params=[0.5, 0.2, -0.2], ids=["words long before", "words before", "words after"])
def talk(request):
    return Talk(request.param)


def test_a_reply_that_is_due_is_not_delayed(talk):
    talk.callee(more=0.05, aloud=0.0).run(1.2)
    assert talk.say(1.0, "返品届が届いているか伺いたいんですけど") == 50 and talk.passed


def test_a_summary_in_the_middle_of_an_explanation_is_not_heard(talk):
    talk.callee(more=0.99).run(0.8)
    assert talk.say(1.0, "はい、配送状況の照会から受付番号を") == 0
    talk.callee(more=0.99)  # they go on
    assert talk.run(0.4, LOUD) + talk.run(1.0) == 0  # nor is the rest of the sentence
    assert talk.passed == [] and talk.turn.unheard == "はい、配送状況の照会から受付番号を"
    talk.callee(more=0.0).run(1.0)
    assert talk.say(1.0, "承知しました。ログインして") == 50 and talk.passed == ["承知しました。ログインして"]


def test_what_is_held_back_is_said_when_they_turn_out_to_be_done(talk):
    talk.callee(more=0.9).run(0.7)
    assert talk.say(1.0, "では、いつから予約できますか") == 0
    assert talk.run(HOLD["more"]) == 50 and talk.passed == ["では、いつから予約できますか"]


def test_a_late_score_lets_the_reply_through_at_once(talk):
    talk.callee(more=0.9).run(1.0)
    heard = talk.say(0.3, "火曜日でお願いします")
    talk.turn.judge(talk.now, talk.seq, 0.0, 0.0, 0.0)
    assert heard + talk.run(0.3, LOUD) + talk.run(0.5) == 30 and talk.passed == ["火曜日でお願いします"]


def test_a_short_yes_passes_while_they_explain_but_not_what_follows(talk):
    talk.callee(more=0.99).run(0.2)
    assert talk.say(0.4, "はい", 0.36) == 20 and talk.passed == ["はい"]
    assert talk.say(0.4, "配送状況の") <= 1 and talk.passed == ["はい"]  # 20 ms, if the words come late


def test_what_follows_a_yes_in_one_breath_is_cut_off_after_it():
    for lead in (0.2, 0.05):
        talk = Talk(lead)
        talk.callee(more=0.99).run(0.5)
        heard = talk.say(0.4, "はい")
        heard += talk.run(0.02)
        talk.words("、配送状況の")
        heard += talk.run(0.1) + talk.run(0.6, LOUD)
        assert heard == 20 and talk.passed == ["はい"]
        talk.callee(more=0.99)
        assert talk.turn.unheard == "はい、配送状況の" and talk.run(0.3, LOUD) + talk.run(1) == 0


def test_a_thought_spoken_aloud_gets_no_reply_at_all(talk):
    talk.callee(aloud=0.8).run(1.0)
    assert talk.say(0.6, "はい、お願いします", 3) == 0 and talk.passed == [] and not talk.turn.unheard
    talk.callee(wait=0.99, aloud=0.8).run(0.8)  # “please wait a moment” does
    assert talk.say(0.6, "はい、お願いします", 1) == 30 and talk.passed == ["はい、お願いします"]


def test_whoever_was_asked_to_wait_says_nothing_into_the_silence(talk):
    talk.callee(wait=0.99).run(1.0)
    assert talk.say(1.0, "ところで、来週の予約の件ですが", 12) == 0
    assert talk.turn.unheard and talk.passed == []


def test_no_score_means_no_waiting(talk):
    talk.callee(more=0.99)
    talk.seq += 1
    talk.turn.callee_words(talk.now, talk.seq, "それから")
    talk.run(1.1)
    assert talk.say(0.5, "来週の火曜日です") == 25


def test_what_the_application_asks_for_is_not_held_back(talk):
    talk.callee(more=0.99).run(0.5)
    talk.turn.order(talk.now)
    assert talk.say(0.5, "本人に代わりますので") == 25


def test_its_own_sentence_goes_on_over_a_yes(talk):
    talk.callee(more=0.0).run(1.0)
    talk.say(0.5, "返品届の件で、")
    talk.callee("はい").run(0.4)
    assert talk.say(0.5, "修理部門をお願いします") == 25


def test_words_without_any_sound_do_not_block_what_comes_later():
    talk = Talk()
    talk.callee(more=0.99).run(0.2)
    talk.words("返品分の件は")
    talk.run(SOUNDLESS + 0.1)
    assert talk.turn.unheard == "返品分の件は"
    talk.callee(more=0.0).run(1.0)
    assert talk.say(0.5, "承知しました。では") == 25 and talk.passed == ["承知しました。では"]


def test_the_end_of_an_explanation_lets_the_reply_through(talk):
    """Their last words are written down after the model has begun: they are done, not going on."""
    talk.callee("当日お待ちしておりますので、", more=0.8).run(1.0)
    assert talk.say(0.8, "ありがとうございました。失礼いたします。") == 0
    talk.callee("失礼いたします。", more=0.0)
    assert talk.run(1.5) == 40 and talk.passed and not talk.turn.unheard


def test_a_goodbye_after_please_wait_is_heard(talk):
    talk.callee("担当から折り返しますので、お待ちくださいませ。", wait=0.9).run(1.0)
    assert talk.say(0.6, "それでは失礼いたします。") == 0
    talk.turn.holds({"event": {"decision": {"answers": [{"name": "goodbye", "probability": 0.95}]}}}, talk.now)
    assert talk.run(1.0) == 30 and talk.passed


@pytest.mark.parametrize("gap", [0.1, 0.4, 0.8])
def test_an_ordered_sentence_right_after_a_dropped_one_is_heard(talk, gap):
    talk.callee(more=0.99).run(0.5)
    talk.say(0.6, "配送状況の照会ですね、")
    talk.turn.order(talk.now)
    assert talk.turn.unheard == "配送状況の照会ですね、"
    talk.run(gap)
    assert talk.run(1.0, LOUD) >= 45


def test_each_group_of_a_number_gets_its_yes(talk):
    for group in ("03の、", "1234の、", "5678の、"):
        talk.callee(group, more=0.95).run(0.5)
        assert talk.say(0.3, "はい", 0.7) == 15


def test_the_first_letter_of_a_sentence_is_no_yes():
    talk = Talk()
    talk.callee(more=0.95).run(0.5)
    talk.words("お")
    heard = talk.run(0.2) + talk.run(0.2, LOUD)
    talk.words("時間は")
    assert heard + talk.run(0.6, LOUD) == 0 and talk.passed == []


def test_what_is_let_through_late_stops_when_they_speak(talk):
    talk.callee("どこがいいかな", aloud=0.9).run(1.0)
    talk.say(4.0, "ご都合のよろしいお時間を教えていただけますか")
    heard = talk.run(1.5)
    assert 0 < heard < 80
    talk.callee("えっと、では三時で", more=0.0)
    assert talk.run(3) <= 1 and talk.turn.unheard


def test_a_reply_that_was_dropped_is_asked_for_again(talk):
    talk.callee(more=0.99).run(0.8)
    talk.say(0.8, "いつから予約できますか")
    talk.callee("それで終わりです", more=0.99)
    talk.turn.judge(talk.now, talk.seq, 0.0, 0.0, 0.0)
    talk.run(2.5)
    assert not talk.turn.overdue(talk.now)
    talk.run(0.8)
    assert talk.turn.overdue(talk.now) and not talk.turn.overdue(talk.now)


@pytest.mark.parametrize("text, yes", [
    ("はい", True), ("はい、お願い", True), ("はい、お願いします。", True), ("承知しました、ありがとうございます", True), ("Okay, thank you.", True), ("好的，谢谢", True),
    ("はい、注文", False), ("お願いがあります", False), ("Okay, so", False), ("予約", False)])
def test_what_is_only_a_yes(text, yes):
    assert nods(text) is yes


def test_a_pause_in_an_explanation_asks_for_no_reply(talk):
    talk.callee(more=0.99).run(0.8)
    talk.say(0.8, "いつから予約できますか")
    talk.callee("次に受付番号ですが、", more=0.95).run(6)
    assert not talk.turn.overdue(talk.now)
    talk.callee("以上です", more=0.0).run(3.2)
    assert talk.turn.overdue(talk.now)


def test_a_thank_you_settles_what_was_dropped(talk):
    talk.callee(more=0.99).run(0.8)
    talk.say(0.8, "いつから予約できますか")
    talk.callee("それも", more=0.99).run(0.5)
    talk.callee("以上です", more=0.0).run(0.5)
    assert talk.say(0.8, "承知しました。ありがとうございます。", 1) == 40
    talk.run(4)
    assert not talk.turn.overdue(talk.now)


@pytest.mark.parametrize("text", ["もしもし？", "もし", "あ、はい。", "あ", "Oh, hello?"])
def test_a_late_reply_goes_on_over_a_mere_call(talk, text):
    talk.callee("空いておりますが、", more=0.7).run(0.5)
    heard = talk.say(3.0, "では、10時でお願いしたいです") + talk.run(0.4)
    assert 0 < heard < 100
    talk.callee(text)
    assert heard + talk.run(4) >= 148


@pytest.mark.parametrize("pieces, passes", [(("お日にちを", "いつに", "なさいますか。"), True), (("お日にちは", "こちらで", "決めますので、"), False)])
def test_the_newest_words_decide(talk, pieces, passes):
    """Their sentence comes in pieces, and each score belongs to one of them."""
    talk.callee("ご予約ですね、それでは、", more=0.8).run(0.5)
    talk.say(0.6, "来週の火曜日で")
    for i, piece in enumerate(pieces):
        talk.seq += 1
        talk.turn.callee_words(talk.now, talk.seq, piece)
        if i:
            talk.turn.judge(talk.now, talk.seq - 1, 0.85, 0.0, 0.0)
        assert talk.run(0.2) == 0
    talk.turn.judge(talk.now, talk.seq, 0.02 if passes else 0.9, 0.0, 0.0)
    assert (talk.run(1) == 30) == passes and bool(talk.turn.unheard) != passes


def test_who_goes_on_for_long_does_not_wait_for_the_old_reply(talk):
    talk.callee("まず、", more=0.95).run(0.5)
    talk.say(0.8, "窓口は何階ですか")
    talk.seq += 1
    talk.turn.callee_words(talk.now, talk.seq, "会員専用オンラインシステムにログインしていただいて、")
    assert talk.turn.unheard == "窓口は何階ですか"
    talk.turn.judge(talk.now, talk.seq, 0.0, 0.0, 0.0)
    assert talk.run(1) == 0 and talk.say(0.6, "はい、ログインします", 1) == 30


def test_an_order_while_the_rest_is_skipped_is_heard(talk):
    talk.callee(more=0.99).run(0.5)
    talk.say(0.6, "配送状況の照会ですね、")
    talk.callee("それから", more=0.99)
    talk.run(0.3, LOUD)
    talk.turn.order(talk.now)
    talk.run(0.2, LOUD), talk.run(0.2)
    talk.words("駐車場はありますか")
    assert talk.run(1.0, LOUD) == 50


def test_the_rest_of_a_dropped_sentence_does_not_use_up_the_order(talk):
    talk.callee(more=0.99).run(0.5)
    talk.say(0.6, "配送状況の照会ですね、")
    talk.turn.order(talk.now)
    talk.run(0.2, LOUD), talk.run(0.08)
    talk.words("たので次をお願いします")
    talk.run(0.4, LOUD), talk.run(0.4)
    talk.words("駐車場はありますか")
    assert talk.run(1.0, LOUD) == 50
