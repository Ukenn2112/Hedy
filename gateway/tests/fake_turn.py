"""A small TURN server (UDP, long-term credentials) for tests on this machine.

Allocations relay between each other in memory. While an address is in `dead` the server is deaf and mute for it,
like a line that has gone; as on a real server a channel stays bound to its peer."""

import hashlib, heapq, hmac, os, socket, struct, threading, time

from hedy_client import recv_tos, want_tos

MAGIC, REALM = 0x2112A442, b"test"
USER, PASS = "user", "secret"


def attr(t, v):
    return struct.pack(">HH", t, len(v)) + v + b"\0" * (-len(v) % 4)


def xor(ip, port):
    return struct.pack(">BBHI", 0, 1, port ^ (MAGIC >> 16), struct.unpack(">I", socket.inet_aton(ip))[0] ^ MAGIC)


def unxor(v):
    p, i = struct.unpack(">HI", v[2:8])
    return socket.inet_ntoa(struct.pack(">I", i ^ MAGIC)), p ^ (MAGIC >> 16)


def attrs(d):
    a, i = {}, 20
    while i + 4 <= len(d):
        t, l = struct.unpack(">HH", d[i:i + 4])
        a[t] = d[i + 4:i + 4 + l]
        i += 4 + l + (-l % 4)
    return a


class FakeTurn(threading.Thread):
    def __init__(self, port=0):
        super().__init__(daemon=True)
        self.k = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.k.bind(("127.0.0.1", port))
        self.port = self.k.getsockname()[1]
        self.alloc = {}  # client address -> {"relayed": port, "ch": {channel: peer}, "of": {peer: channel}}
        self.by_relayed, self.dead, self.count, self.next = {}, set(), {}, 40000
        self.spared = set()  # ports of clients that share an address with a dead line but are elsewhere
        self.slow = {}  # address -> seconds that everything from it takes longer
        self.mute = set()  # addresses whose packets do not arrive, while they still get theirs
        self.refuse = 0  # so many channels are refused as if the server were busy
        self.late, self.cv = [], threading.Condition()
        self.tos = want_tos(self.k)  # of what gateways send through a channel
        self.start()
        threading.Thread(target=self.deliver, daemon=True).start()

    def receive(self):
        while True:
            d, src, tos = recv_tos(self.k)
            if d[0] >> 6 == 1 and src[1] not in self.spared:
                self.tos.add(tos)
            if src[1] not in self.spared and src[0] in self.mute:
                continue
            wait = 0 if src[1] in self.spared else self.slow.get(src[0], 0)
            with self.cv:
                heapq.heappush(self.late, (time.time() + wait, self.n, d, src))
                self.n += 1
                self.cv.notify()

    n = 0

    def deliver(self):
        while True:
            with self.cv:
                while not self.late or self.late[0][0] > time.time():
                    self.cv.wait(self.late[0][0] - time.time() if self.late else None)
                _, _, d, src = heapq.heappop(self.late)
            self.handle(d, src)

    def gone(self, a):
        return a[0] in self.dead and a[1] not in self.spared

    def run(self):
        self.receive()

    def handle(self, d, src):
        for _ in (0,):
            p = src
            if self.gone(p):
                continue
            if d[0] >= 0x40:
                a = self.alloc.get(p)
                ch, l = struct.unpack(">HH", d[:4])
                peer = a and a["ch"].get(ch)
                to = self.by_relayed.get(peer[1]) if peer else None
                if to is None or self.gone(to):
                    continue
                back = self.alloc[to]["of"].get(("127.0.0.1", a["relayed"]))
                self.count[p] = self.count.get(p, 0) + 1
                if back:
                    self.k.sendto(struct.pack(">HH", back, l) + d[4:4 + l], to)
                continue
            m, _, _ = struct.unpack(">HHI", d[:8])
            tid, a = d[8:20], attrs(d)

            def reply(cls, body, key=None):
                if key:
                    h = struct.pack(">HHI", m | cls, len(body) + 24, MAGIC) + tid + body
                    body += attr(8, hmac.new(key, h, hashlib.sha1).digest())
                self.k.sendto(struct.pack(">HHI", m | cls, len(body), MAGIC) + tid + body, src)

            def error(code):
                reply(0x110, attr(9, bytes([0, 0, code // 100, code % 100])) + attr(0x14, REALM) + attr(0x15, b"nonce"))

            if m == 1:
                reply(0x100, attr(0x20, xor(*src)))
                continue
            key = hashlib.md5(f"{USER}:{REALM.decode()}:{PASS}".encode()).digest()
            at = d.find(attr(8, a.get(8, b"")))
            if 8 not in a or hmac.new(key, d[:2] + struct.pack(">H", at - 20 + 24) + d[4:at], hashlib.sha1).digest() != a[8]:
                error(401)
                continue
            mine = self.alloc.get(p)
            if m == 3:
                if not mine:
                    self.next += 1
                    mine = self.alloc[p] = {"relayed": self.next, "ch": {}, "of": {}, "at": time.time()}
                    self.by_relayed[self.next] = p
                reply(0x100, attr(0x16, xor("127.0.0.1", mine["relayed"])) + attr(0x20, xor(*src)), key)
            elif not mine:
                error(437)
            elif m == 4:
                if a.get(0xD) == b"\0\0\0\0":
                    self.by_relayed.pop(mine["relayed"], None)
                    del self.alloc[p]
                reply(0x100, b"", key)
            elif m == 9:
                ch, peer = struct.unpack(">H", a[0xC][:2])[0], unxor(a[0x12])
                if self.refuse:
                    self.refuse -= 1
                    error(500)
                    continue
                if mine["ch"].get(ch, peer) != peer or mine["of"].get(peer, ch) != ch:
                    error(400)
                    continue
                mine["ch"][ch], mine["of"][peer] = peer, ch
                reply(0x100, b"", key)
