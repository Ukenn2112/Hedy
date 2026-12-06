"""Check tests/vectors.json with an independent implementation (cryptography)."""

import json
import os
import struct
import sys

sys.path.insert(0, os.path.dirname(__file__))
from hedy_client import ChaCha20Poly1305, X25519PrivateKey, X25519PublicKey, control_nonce, derive, media_nonce, pub_of, push_key  # noqa: E402

v = json.load(open(os.path.join(os.path.dirname(__file__), "vectors.json")))
h = {k: bytes.fromhex(x) for k, x in v["handshake"].items()}

assert pub_of(h["eph_c_private"]) == h["eph_c_public"]
assert pub_of(h["eph_s_private"]) == h["eph_s_public"]
shared = X25519PrivateKey.from_private_bytes(h["eph_c_private"]).exchange(X25519PublicKey.from_public_bytes(h["eph_s_public"]))
assert shared == h["shared"]
ch = b"HDY1\x01" + h["device"] + h["eph_c_public"] + h["rand_c"]
assert ch == h["client_hello"]
th, c2s, s2c, kconf, confirm = derive(h["psk"], ch, h["eph_s_public"], h["rand_s"], shared)
assert (th, c2s, s2c, kconf, confirm) == (h["th"], h["k_c2s"], h["k_s2c"], h["k_confirm"], h["confirm"])
assert h["server_hello"] == b"HDY1\x02" + h["eph_s_public"] + h["rand_s"] + confirm

for f in v["control_frames"]:
    key = c2s if f["direction"] == "c2s" else s2c
    ct = ChaCha20Poly1305(key).encrypt(control_nonce(f["counter"]), f["plaintext"].encode(), None)
    assert ct.hex() == f["frame"], f

for m in v["media_packets"]:
    hdr = struct.pack(">BII", m["type"], m["session"], m["seq"])
    pkt = hdr + ChaCha20Poly1305(bytes.fromhex(m["key"])).encrypt(media_nonce(m["direction"], m["seq"]), bytes.fromhex(m["plaintext"]), hdr)
    assert pkt.hex() == m["packet"], m

p = v["push"]
kp = push_key(h["psk"])
assert kp.hex() == p["k_push"]
nonce = bytes.fromhex(p["nonce"])
box = nonce + ChaCha20Poly1305(kp).encrypt(nonce, p["plaintext"].encode(), h["device"])
assert box.hex() == p["box"]
print("vectors: ok")
