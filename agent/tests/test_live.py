"""The way to the model: over the home line, through the gateway when that is dead."""

import asyncio
import base64
import ssl
import subprocess
from types import SimpleNamespace as NS

import pytest

import hedy_agent.call as call_module
import hedy_agent.live as live_module
from hedy_agent.audio import FRAME, SILENCE
from hedy_agent.live import Live, LiveError, Unreachable, reachable
from test_call import FakeLive, rig  # noqa: F401


@pytest.fixture(scope="module")
def cert(tmp_path_factory):
    d = tmp_path_factory.mktemp("tls")
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", d / "k.pem", "-out", d / "c.pem", "-days", "2",
                    "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost"], check=True, capture_output=True)
    return d


@pytest.fixture
async def model_host(cert, monkeypatch):
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(cert / "c.pem", cert / "k.pem")
    monkeypatch.setattr(live_module, "_tls", lambda: ssl.create_default_context(cafile=cert / "c.pem"))
    s = await asyncio.start_server(lambda r, w: None, "127.0.0.1", 0, ssl=ctx)
    yield s.sockets[0].getsockname()[1]
    s.close()


@pytest.fixture
async def proxy():
    """Accepts anything by itself, like the transparent proxy of a router whose line is dead."""
    s = await asyncio.start_server(lambda r, w: None, "127.0.0.1", 0)
    yield s.sockets[0].getsockname()[1]
    s.close()


async def test_only_the_models_own_host_counts_as_reachable(model_host, proxy):
    assert await reachable("localhost", "127.0.0.1", model_host)
    assert not await reachable("api.example.com", "127.0.0.1", model_host)
    assert not await reachable("localhost", "127.0.0.1", proxy, 0.2)
    assert not await reachable("localhost", "127.0.0.1", 1)


class Conn:
    def __init__(self):
        self.sent, self.events = [], asyncio.Queue()
        self.events.put_nowait({"type": "session.started"})

    async def __aenter__(self):
        return self

    async def __aexit__(self, *_):
        pass

    async def send(self, e):
        self.sent.append(e)

    def __aiter__(self):
        return self

    async def __anext__(self):
        d = await self.events.get()
        return NS(model_dump=lambda: d)

    def speak(self):
        self.events.put_nowait({"type": "session.output_audio.delta", "delta": base64.b64encode(SILENCE * 5).decode()})

    @property
    def audio(self):
        return [len(base64.b64decode(e["audio"])) for e in self.sent if e["type"] == "session.input_audio.append"]


class Client:
    base_url = NS(host="localhost", port=None)

    def __init__(self):
        self.live, self.made = self, []

    def connect(self, websocket_connection_options=None):
        self.made.append((websocket_connection_options, Conn()))
        return self.made[-1][1]


async def test_the_home_line_is_used_while_it_works(model_host, monkeypatch):
    monkeypatch.setattr(Live, "HOME", {"host": "127.0.0.1", "port": model_host})
    c = Client()
    live = Live(c, {}, print, detour="192.0.2.1:7792")
    await live.start()
    live.audio(SILENCE)
    await asyncio.sleep(0.02)
    assert c.made[0][0] == Live.HOME and not live.detoured and c.made[0][1].audio == [FRAME]
    live.closing = True
    await live.close()


async def test_a_dead_home_line_leads_through_the_gateway(proxy, monkeypatch):
    monkeypatch.setattr(Live, "HOME", {"host": "127.0.0.1", "port": proxy})
    monkeypatch.setattr(live_module, "ANSWERS", 0.1)
    monkeypatch.setattr(live_module.reachable, "__defaults__", (0.1,))
    c = Client()
    live = Live(c, {}, print, detour="192.0.2.1:7792")
    await live.start()
    for _ in range(12):
        live.audio(SILENCE)
    await asyncio.sleep(0.02)
    assert c.made[0][0] == {"host": "192.0.2.1", "port": 7792} and live.detoured
    assert c.made[0][1].audio == [800, 800]  # fewer, larger messages


async def test_without_a_detour_nothing_is_tested(proxy, monkeypatch):
    async def never(*a):
        raise AssertionError("tested")

    monkeypatch.setattr(live_module, "reachable", never)
    c = Client()
    await Live(c, {}, print).start()
    assert c.made[0][0] is None


@pytest.mark.parametrize("alive", [True, False])
async def test_silence_from_the_model_makes_it_test_the_line(model_host, proxy, monkeypatch, alive):
    monkeypatch.setattr(Live, "HOME", {"host": "127.0.0.1", "port": model_host})
    monkeypatch.setattr(live_module, "DOUBT", 0.1)
    monkeypatch.setattr(live_module.reachable, "__defaults__", (0.1,))
    c = Client()
    live = Live(c, {}, print, detour="192.0.2.1:7792")
    await live.start()
    if not alive:
        monkeypatch.setattr(Live, "HOME", {"host": "127.0.0.1", "port": proxy})
    for _ in range(25):
        live.audio(SILENCE)
        await asyncio.sleep(0.02)
    assert live.lost.done() == (not alive)
    if not alive:
        assert live.lost.result() == "the home line is dead"


async def test_a_refusal_is_not_a_dead_line():
    class Refused(Exception):
        status_code = 401

    for error, kind in ((Refused(), LiveError), (ConnectionResetError(), Unreachable), (TimeoutError(), Unreachable)):
        def connect(error=error):
            raise error
        with pytest.raises(LiveError) as e:
            await Live(NS(live=NS(connect=connect)), {}, print).start()
        assert type(e.value) is kind


async def test_it_goes_on_trying_while_both_lines_are_dead(rig, monkeypatch):  # noqa: F811
    call, line, events, task = rig
    line.answered.set()
    await asyncio.sleep(0.05)
    tries = 0

    async def start(self):
        nonlocal tries
        tries += 1
        if tries < 5:
            raise Unreachable("dead")

    monkeypatch.setattr(FakeLive, "start", start)
    real = asyncio.sleep
    monkeypatch.setattr(call_module.asyncio, "sleep", lambda s, *a: real(min(s, 0.02), *a))
    FakeLive.made[0].lost.set_result("gone")
    await real(0.5)
    assert tries == 5 and not task.done() and not line.hung


async def test_it_gives_up_when_they_stay_dead(rig, monkeypatch):  # noqa: F811
    call, line, events, task = rig
    line.answered.set()
    await asyncio.sleep(0.05)

    async def start(self):
        raise Unreachable("dead")

    monkeypatch.setattr(FakeLive, "start", start)
    monkeypatch.setattr(call_module, "PATIENCE", 0.1)
    monkeypatch.setattr(call_module, "PATIENCE_QUEUE", 0.1)
    FakeLive.made[0].lost.set_result("gone")
    assert (await asyncio.wait_for(task, 3))["reason"] == "model-lost"


async def test_losses_far_apart_do_not_add_up(rig, monkeypatch):  # noqa: F811
    call, line, events, task = rig
    line.answered.set()
    await asyncio.sleep(0.05)
    monkeypatch.setattr(call_module, "CALM", 0.05)
    for n in range(5):
        FakeLive.made[n].lost.set_result("gone")
        await asyncio.sleep(0.15)
    assert len(FakeLive.made) == 6 and not task.done()


async def test_the_gateway_tells_its_way_to_the_model():
    from hedy_agent.gateway import Gateway, Pairing

    class Channel:
        def __init__(self):
            self.sent, self.come = [], asyncio.Queue()
            self.receive = self.come.get

        def send(self, m):
            self.sent.append(m)

    g, c = Gateway(Pairing("hedy://pair?device=AAAA&psk=AAAA&direct=x"), print, "api.example.com:443"), Channel()
    assert g.detour == ""
    c.come.put_nowait({"t": "forward", "port": 41234})
    task = asyncio.create_task(g._stay(c, "192.0.2.7"))
    await asyncio.sleep(0.02)
    task.cancel()
    assert c.sent[0]["forward"] == "api.example.com:443" and g.detour == "192.0.2.7:41234"


async def test_a_model_lost_while_it_rings_is_replaced_in_silence(rig):  # noqa: F811
    call, line, events, task = rig
    line.ringing.set()
    await asyncio.sleep(0.05)
    FakeLive.made[0].lost.set_result("the home line is dead")
    await asyncio.sleep(0.1)
    assert len(FakeLive.made) == 2 and not task.done() and not FakeLive.made[1].told
    line.answered.set()
    await asyncio.sleep(0.05)
    assert [c for _, c in FakeLive.made[1].told][0] == call_module.PICKED_UP


async def test_it_goes_on_ringing_while_the_model_is_replaced(rig, monkeypatch):  # noqa: F811
    call, line, events, task = rig
    line.ringing.set()
    await asyncio.sleep(0.05)

    async def slow(self):
        await asyncio.sleep(0.4)

    monkeypatch.setattr(FakeLive, "start", slow)
    FakeLive.made[0].lost.set_result("the home line is dead")
    await asyncio.sleep(0.2)
    assert not task.done()
    line.answered.set()  # they pick up before the new one is there
    await asyncio.sleep(0.4)
    assert not task.done() and [c for _, c in FakeLive.made[1].told][0] == call_module.PICKED_UP


async def test_who_picks_up_late_is_given_time(rig, monkeypatch):  # noqa: F811
    call, line, events, task = rig
    line.ringing.set()
    await asyncio.sleep(0.05)

    async def dead(self):
        raise Unreachable("dead")

    monkeypatch.setattr(FakeLive, "start", dead)
    monkeypatch.setattr(call_module, "PATIENCE", 1.0)
    FakeLive.made[0].lost.set_result("gone")
    await asyncio.sleep(1.2)
    line.answered.set()
    await asyncio.sleep(0.6)
    assert not task.done()
    assert (await asyncio.wait_for(task, 3))["reason"] == "model-lost"


async def test_a_line_known_to_be_dead_is_not_tested_again(monkeypatch):
    async def never(*a):
        raise AssertionError("tested")

    monkeypatch.setattr(live_module, "reachable", never)
    c = Client()
    live = Live(c, {}, print, detour="192.0.2.1:7792", home=False)
    await live.start()
    assert c.made[0][0]["host"] == "192.0.2.1" and live.detoured


async def test_the_first_try_after_a_dead_line_is_the_detour_and_then_home_again(rig, monkeypatch):  # noqa: F811
    call, line, events, task = rig
    line.answered.set()
    await asyncio.sleep(0.05)
    made = FakeLive.made

    async def start(self):
        if len(made) < 3:
            raise Unreachable("dead")

    monkeypatch.setattr(FakeLive, "start", start)
    made[0].home_dead = True
    made[0].lost.set_result("the home line is dead")
    await asyncio.sleep(0.8)
    assert [m.home for m in made[1:]] == [False, True] and not task.done()
