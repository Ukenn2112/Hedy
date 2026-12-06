"""Test a gateway on a real router: call an echo extension and check audio.

    python test_device.py PAIR_URI_FILE [extension=600]

Only dials local extensions (an echo test such as Asterisk's Echo(); 600 by default) and,
with --message EXT, sends a SIP MESSAGE to a local phone account.
"""

import os
import sys
import time
import uuid

sys.path.insert(0, os.path.dirname(__file__))
from hedy_client import Client, Media, Pairing  # noqa: E402
from test_local import audio_roundtrip, probe  # noqa: E402


def main():
    uri = open(sys.argv[1]).read().strip()
    ext = sys.argv[2] if len(sys.argv) > 2 and not sys.argv[2].startswith("--") else "600"
    p = Pairing(uri)
    host = p.direct[0].rpartition(":")[0].strip("[]")
    c = Client(p)
    c.send({"t": "hello", "app": "device-test", "os": "macOS"})
    st = c.wait("state")
    print("state:", {k: v for k, v in st.items() if k != "line"}, "line registered:", st["line"].get("registered"),
          "access:", st["line"].get("access"))
    if "--message" in sys.argv:
        to = sys.argv[sys.argv.index("--message") + 1]
        mid = str(uuid.uuid4()).upper()
        c.send({"t": "msg.send", "id": mid, "to": to, "body": "hedy gateway test"})
        print("message:", c.wait("msg.status", id=mid))
    if "--incoming" in sys.argv:
        # Waits for a call from the PBX, e.g. `asterisk -rx "channel originate PJSIP/hedy application Echo"`.
        print("waiting for an incoming call...")
        inc = c.wait("call.incoming", timeout=60)
        print("incoming from", inc["from"])
        c.send({"t": "call.ack", "id": inc["id"]})
        time.sleep(1)
        media = Media(host, inc["media"])
        c.send({"t": "call.answer", "id": inc["id"]})
        c.wait("call.connected", id=inc["id"])
        level, n = audio_roundtrip(media, 3.0)
        print(f"incoming echo: rms {level:.0f} over {n} samples")
        c.send({"t": "call.end", "id": inc["id"]})
        time.sleep(0.5)
        assert level > 500, "no echo audio"
        print("incoming device test: ok")
        return
    cid = str(uuid.uuid4()).upper()
    t0 = time.time()
    c.send({"t": "call.dial", "id": cid, "to": ext})
    md = c.wait("call.media", id=cid)
    media = Media(host, md["media"])
    print("probe reply:", probe(media))
    c.wait("call.connected", id=cid, timeout=15)
    print(f"connected after {time.time() - t0:.2f}s")
    level, n = audio_roundtrip(media, 3.0)
    print(f"echo: rms {level:.0f} over {n} samples")
    c.send({"t": "call.dtmf", "id": cid, "digits": "123"})
    time.sleep(1)
    c.send({"t": "call.end", "id": cid})
    time.sleep(0.5)
    c.close()
    assert level > 500, "no echo audio"
    print("device test: ok")


if __name__ == "__main__":
    main()
