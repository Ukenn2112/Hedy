"""The app's end of the relayed media (protocol §5): one allocation, a channel for each address of the gateway."""

import hashlib, hmac, os, socket, struct, time

from fake_turn import MAGIC, attr, attrs, unxor, xor


class TurnMedia:
    """Used as the socket of a hedy_client.Media: sendto() goes to every bound peer, recvfrom() takes from all."""

    def __init__(self, t):
        self.srv = (socket.gethostbyname(t["host"]), t["port"])
        self.user, self.password = t["username"], t["credential"]
        self.realm = self.nonce = None
        self.k = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.peers, self.channels, self.early = {}, {}, []  # address -> channel, now and ever
        self.addr = "%s:%d" % unxor(self._request(3, attr(0x19, b"\x11\0\0\0"))[0x16])
        self.copies, self.last = {}, {}

    def _request(self, m, body):
        self.k.settimeout(0.6)
        for _ in range(8):
            tid, b = os.urandom(12), body
            if self.realm:
                b += attr(6, self.user.encode()) + attr(0x14, self.realm) + attr(0x15, self.nonce)
                key = hashlib.md5(f"{self.user}:{self.realm.decode()}:{self.password}".encode()).digest()
                b += attr(8, hmac.new(key, struct.pack(">HHI", m, len(b) + 24, MAGIC) + tid + b, hashlib.sha1).digest())
            self.k.sendto(struct.pack(">HHI", m, len(b), MAGIC) + tid + b, self.srv)
            end = time.time() + 0.6
            while time.time() < end:
                try:
                    d = self.k.recv(2000)
                except OSError:
                    break
                if d[0] >= 0x40:
                    self.early.append(d)
                    continue
                if d[8:20] != tid:
                    continue
                a = attrs(d)
                if struct.unpack(">H", d[:2])[0] & 0x110 == 0x100:
                    return a
                if a[9][2] * 100 + a[9][3] not in (401, 438):
                    raise RuntimeError(f"TURN request {m} refused: {a[9][2]}{a[9][3]:02d}")
                self.realm, self.nonce = a[0x14], a[0x15]
                break
        raise RuntimeError("no answer from the TURN server")

    def set_peers(self, addresses):
        self.peers = {a: c for a, c in self.peers.items() if a in addresses}
        for a in addresses:
            if a not in self.peers:
                h, _, p = a.rpartition(":")
                self._request(9, attr(0xC, struct.pack(">HH", self.channels.setdefault(a, 0x4000 + len(self.channels)), 0)) + attr(0x12, xor(h, int(p))))
                self.peers[a] = self.channels[a]
        self.k.settimeout(0.001)

    def sendto(self, d, _):
        for c in self.peers.values():
            self.k.sendto(struct.pack(">HH", c, len(d)) + d, self.srv)

    def recvfrom(self, n):
        while True:
            d = self.early.pop(0) if self.early else self.k.recv(n)
            if d[0] >= 0x40:
                c, l = struct.unpack(">HH", d[:4])
                self.copies[c] = self.copies.get(c, 0) + 1
                self.last[c] = time.time()
                return d[4:4 + l], None

    def fresh(self, a):
        """Is something heard from this address now?"""
        return time.time() - self.last.get(self.peers.get(a), 0) < 0.5
