"""Control session through the relay WebSocket against a running gateway.

    python test_relay.py PAIR_URI_FILE [--relay https://...] [--fake-push]

--fake-push registers a fake VoIP/alert token for this device in `hello`, so a
following `hedy-gateway push-test` (or an incoming call/SMS while the app is
offline) exercises the relay's APNs path; APNs answers BadDeviceToken and the
gateway clears the token again.
"""

import os
import sys
import time

sys.path.insert(0, os.path.dirname(__file__))
from hedy_client import Client, Pairing  # noqa: E402


def main():
    p = Pairing(open(sys.argv[1]).read().strip())
    if "--relay" in sys.argv:
        p.relay = sys.argv[sys.argv.index("--relay") + 1]
    assert p.relay, "no relay in the pairing URI (use --relay)"
    t0 = time.time()
    c = Client(p, transport="relay")
    print(f"relay handshake ok in {time.time() - t0:.2f}s")
    hello = {"t": "hello", "app": "relay-test", "os": "macOS"}
    if "--fake-push" in sys.argv:
        hello["push"] = {"voip": "ab" * 32, "alert": "cd" * 32, "topic": "com.meikenn.hedy", "sandbox": True}
    c.send(hello)
    st = c.wait("state")
    print("state:", st["gateway"], "line registered:", st["line"].get("registered"))
    c.send({"t": "msg.sync", "after": 0})
    b = c.wait("msg.batch")
    print(f"msg.batch: {len(b['items'])} item(s), last {b['last']}, more {b['more']}")
    rtts = []
    for n in range(5):
        t = time.time()
        c.send({"t": "ping", "n": n})
        c.wait("pong", n=n)
        rtts.append((time.time() - t) * 1000)
    print("ping via relay: " + ", ".join(f"{r:.0f}" for r in rtts) + " ms")
    c.close()
    print("relay test: ok")


if __name__ == "__main__":
    main()
