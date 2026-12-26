import CryptoKit
import Foundation
import Network
import Testing
@testable import HedyKit

/// A TCP server on this machine; `serve` gets each connection once it is up.
private final class LocalServer: @unchecked Sendable {
    let port: UInt16
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.server")
    private let lock = NSLock()
    private var connections: [NWConnection] = []

    init(_ serve: @escaping @Sendable (NWConnection) async throws -> Void) async throws {
        listener = try NWListener(using: .tcp, on: .any)
        let l = listener, q = queue
        let up = AsyncStream.makeStream(of: UInt16.self)
        l.stateUpdateHandler = { if case .ready = $0 { up.continuation.yield(l.port!.rawValue) } }
        let box = Box()
        l.newConnectionHandler = { c in
            box.server?.keep(c)
            c.start(queue: q)
            Task { try? await serve(c) }
        }
        l.start(queue: q)
        var it = up.stream.makeAsyncIterator()
        port = await it.next()!
        box.server = self
    }

    private final class Box: @unchecked Sendable { weak var server: LocalServer? }
    private func keep(_ c: NWConnection) { lock.withLock { connections.append(c) } }
    deinit {
        listener.cancel()
        connections.forEach { $0.cancel() }
    }
}

private extension NWConnection {
    func read(_ n: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { c in
            receive(minimumIncompleteLength: n, maximumLength: n) { d, _, _, e in
                if let d, d.count == n { c.resume(returning: d) } else { c.resume(throwing: e ?? .posix(.ECONNRESET)) }
            }
        }
    }

    func write(_ d: Data) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            send(content: d, completion: .contentProcessed { e in if let e { c.resume(throwing: e) } else { c.resume() } })
        }
    }

    /// Reads the request; the answer that accepts the WebSocket.
    func upgrade() async throws -> Data {
        var head = Data()
        while !head.suffix(4).elementsEqual(Data("\r\n\r\n".utf8)) { head += try await read(1) }
        let key = String(decoding: head, as: UTF8.self).split(separator: "\r\n")
            .first { $0.lowercased().hasPrefix("sec-websocket-key:") }!.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)
        let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
        return Data("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n".utf8)
    }
}

/// The close frame the relay sends when its gateway goes: 4004.
private let closeFrame = Data([0x88, 0x02, 0x0f, 0xa4])
private let psk = Data(repeating: 7, count: 32)

private func pairing(port: UInt16) throws -> Pairing {
    Pairing(gatewayID: Data(count: 16), gatewayName: "T", deviceID: Data(count: 16), psk: psk, direct: [.init(host: "127.0.0.1", port: port)], relay: nil)
}

/// Runs `body`, but does not wait for it for more than `seconds`: these tests are about waits without an end.
private func ends(within seconds: Double, _ body: @escaping @Sendable () async -> Void) async -> Bool {
    let done = AsyncStream.makeStream(of: Bool.self)
    Task { await body(); done.continuation.yield(true) }
    Task { try? await Task.sleep(for: .seconds(seconds)); done.continuation.yield(false) }
    var it = done.stream.makeAsyncIterator()
    return await it.next() ?? false
}

/// The app stayed at "connecting" until it was sent to the background and
/// back: one attempt that never ended kept every later one from starting.
@Suite(.timeLimit(.minutes(1))) struct ReconnectTests {
    @Test func aRelayThatClosesDuringTheOpeningIsAFailure() async throws {
        let server = try await LocalServer { c in
            try await c.write(try await c.upgrade() + closeFrame)
            _ = try await c.read(1 << 20)
        }
        let url = URL(string: "ws://127.0.0.1:\(server.port)/")!, p = try pairing(port: 1)
        // Long before the time limits: the closing itself is noticed.
        #expect(await ends(within: 5) {
            await #expect(throws: (any Error).self) {
                let t = try await WebSocketFrameTransport.connect(to: url, timeout: 20)
                _ = try await ControlChannel.open(over: t, pairing: p, timeout: 20)
            }
        })
    }

    @Test func aRelayThatOpensIsConnected() async throws {
        let server = try await LocalServer { c in
            try await c.write(try await c.upgrade())
            _ = try await c.read(6) // the masked header of a binary frame
            try await c.write(Data([0x82, 0x01, 0x2a]))
            _ = try await c.read(1 << 20)
        }
        let t = try await WebSocketFrameTransport.connect(to: URL(string: "ws://127.0.0.1:\(server.port)/")!, timeout: 5)
        try await t.send(Data([1]))
        #expect(try await t.receive() == Data([0x2a]))
        t.close()
    }

    @Test func aRelayThatRefusesOrSaysNothingIsAFailure() async throws {
        let refusing = try await LocalServer { c in
            _ = try await c.upgrade()
            try await c.write(Data("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n".utf8))
        }
        let silent = try await LocalServer { c in _ = try await c.read(1 << 20) }
        let urls = [refusing.port, silent.port].map { URL(string: "ws://127.0.0.1:\($0)/")! }
        for url in urls {
            #expect(await ends(within: 4) {
                await #expect(throws: (any Error).self) { _ = try await WebSocketFrameTransport.connect(to: url, timeout: 1) }
            })
        }
    }

    @Test func aTimeLimitHoldsForWhatNeverEnds() async {
        #expect(await ends(within: 3) {
            await #expect(throws: TransportError.self) {
                try await withTimeout(0.2, stop: {}) { try await withUnsafeThrowingContinuation { (_: UnsafeContinuation<Void, Error>) in } }
            }
        })
    }

    @Test func aRaceEndsWithoutTheAttemptThatNeverDoes() async {
        #expect(await ends(within: 3) {
            await #expect(throws: (any Error).self) {
                _ = try await GatewayClient.first(of: [
                    { throw TransportError.closed },
                    { try await withUnsafeThrowingContinuation { (_: UnsafeContinuation<GatewayClient.Way, Error>) in } },
                ], within: 0.3)
            }
        })
    }

    /// Stopped in the middle of an attempt: a session that came up after that
    /// would look like a live phone to the gateway, which then sends no pushes.
    @Test func whatIsStoppedDoesNotConnectAnyMore() async throws {
        let asked = AsyncStream.makeStream(of: Void.self)
        let server = try await LocalServer { c in try await answer(c, after: 0.6) { asked.continuation.yield() } }
        let client = GatewayClient(pairing: try pairing(port: server.port))
        await client.start()
        var it = asked.stream.makeAsyncIterator()
        await it.next()
        await client.stop()
        try await Task.sleep(for: .milliseconds(1200))
        #expect(await !client.isConnected)
        // The same server does connect a client that is left alone.
        let other = GatewayClient(pairing: try pairing(port: server.port))
        try await other.connectOnce()
        #expect(await other.isConnected)
        await other.stop()
    }

    /// Replaced by another client (unpaired, paired again): nobody holds this one any more.
    @Test func whatIsRetiredNeverConnects() async throws {
        let asked = AsyncStream.makeStream(of: Void.self)
        let server = try await LocalServer { c in try await answer(c, after: 0.4) { asked.continuation.yield() } }
        let client = GatewayClient(pairing: try pairing(port: server.port))
        let connecting = Task { try await client.connectOnce() }
        var it = asked.stream.makeAsyncIterator()
        await it.next()
        await client.retire()
        await #expect(throws: (any Error).self) { try await connecting.value }
        await client.start()
        try await Task.sleep(for: .milliseconds(800))
        #expect(await !client.isConnected)
    }

    /// The network came back during an attempt that was made on the old one.
    @Test func aChangeDuringAnAttemptIsNotForgotten() async throws {
        let n = Counter()
        let server = try await LocalServer { c in
            if n.next() == 1 { _ = try await c.read(1 << 20) } // the first one never gets an answer
            try await answer(c)
        }
        let client = GatewayClient(pairing: try pairing(port: server.port))
        await client.start()
        try await Task.sleep(for: .milliseconds(1500))
        await client.networkChanged()
        var failed: Date?, connected: Date?
        for await e in client.events {
            if case .disconnected = e { failed = failed ?? Date() }
            if case .connected = e { connected = Date(); break }
        }
        let pause = try #require(connected).timeIntervalSince(try #require(failed))
        #expect(pause < 0.8, "waited \(pause) s although the network had changed")
        await client.stop()
    }

    /// The app comes to the front with a session that died while it was suspended.
    @Test func aDeadSessionIsReplacedOnStart() async throws {
        let n = Counter()
        let server = try await LocalServer { c in
            if n.next() == 1 { return try await answer(c, pongs: false) }
            try await answer(c)
        }
        let client = GatewayClient(pairing: try pairing(port: server.port))
        try await client.connectOnce()
        await client.start()
        try await Task.sleep(for: .seconds(3))
        #expect(n.value == 2)
        #expect(await client.isConnected)
        // One that is alive stays.
        await client.start()
        try await Task.sleep(for: .seconds(2))
        #expect(n.value == 2)
        await client.stop()
    }

    @Test func framesGoOutInTheirOrder() async throws {
        let t = Slow { n in try await Task.sleep(for: .milliseconds(n == 1 ? 80 : 1)) }
        let ch = try await ControlChannel.open(over: t, pairing: try pairing(port: 1))
        await withTaskGroup(of: Void.self) { g in
            for i in 0..<20 { g.addTask { try? await ch.send(["t": "x", "n": .number(Double(i))]) } }
        }
        let sent = t.sent.dropFirst()
        #expect(sent.count == 20)
        var rx = FrameCipher(key: t.key!)
        for f in sent { _ = try rx.open(f) } // throws when one is out of order
    }

    @Test func aSendThatIsStuckEndsTheSession() async throws {
        let t = Slow { _ in }
        let ch = try await ControlChannel.open(over: t, pairing: try pairing(port: 1), sendLimit: 0.3)
        t.stuck = true
        #expect(await ends(within: 3) { await #expect(throws: (any Error).self) { try await ch.send(["t": "ping"]) } })
        #expect(t.closed)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var value: Int { lock.withLock { n } }
    func next() -> Int { lock.withLock { n += 1; return n } }
}

/// A gateway: answers the hello after `seconds`, then every frame with a pong.
private func answer(_ c: NWConnection, after seconds: Double = 0, pongs: Bool = true, asked: () -> Void = {}) async throws {
    func frame() async throws -> Data {
        let n = try await c.read(2)
        return try await c.read(Int(n[0]) << 8 | Int(n[1]))
    }
    func put(_ d: Data) async throws { try await c.write(Data([UInt8(d.count >> 8), UInt8(d.count & 0xff)]) + d) }
    let hello = try await frame()
    asked()
    try await Task.sleep(for: .seconds(seconds))
    let (sh, keys) = try serverHelloAndKeys(to: hello)
    try await put(sh)
    var tx = FrameCipher(key: keys.s2c)
    while true {
        _ = try await frame()
        if pongs { try await put(try tx.seal(Data(#"{"t":"pong","n":0}"#.utf8))) }
    }
}

/// Answers the handshake; then `pace` is how long each frame takes, and `stuck` never ends by itself.
private final class Slow: FrameTransport, @unchecked Sendable {
    let label = "slow"
    private let lock = NSLock()
    private let pace: @Sendable (Int) async throws -> Void
    private var frames: [Data] = []
    private var waiting: CheckedContinuation<Void, Error>?
    private(set) var key: SymmetricKey?
    private(set) var closed = false
    var stuck = false

    init(_ pace: @escaping @Sendable (Int) async throws -> Void) { self.pace = pace }
    var sent: [Data] { lock.withLock { frames } }

    func send(_ frame: Data) async throws {
        if stuck { try await withCheckedThrowingContinuation { c in lock.withLock { waiting = c } } }
        let n = lock.withLock { frames.count }
        try await pace(n)
        lock.withLock { frames.append(frame) }
    }

    func receive() async throws -> Data {
        let (sh, keys) = try serverHelloAndKeys(to: sent[0])
        key = keys.c2s
        return sh
    }

    func close() {
        let w = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            closed = true
            defer { waiting = nil }
            return waiting
        }
        w?.resume(throwing: TransportError.closed)
    }
}

private func serverHelloAndKeys(to ch: Data) throws -> (Data, ControlHandshake.Keys) {
    let key = Curve25519.KeyAgreement.PrivateKey(), eph = key.publicKey.rawRepresentation, rand = Data(repeating: 9, count: 16)
    let keys = try ControlHandshake.derive(psk: psk, ownPrivate: key, peerPublic: Data(ch[21..<53]), clientHello: ch, ephS: eph, randS: rand)
    var sh = ControlHandshake.magic
    sh.append(2)
    sh.append(eph)
    sh.append(rand)
    sh.append(ControlHandshake.confirmTag(keys))
    return (sh, keys)
}
