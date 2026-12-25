import Foundation
import Testing
@testable import HedyKit

/// Accepts everything and never answers, like a relay whose gateway is gone; only closing it ends a wait.
private final class Mute: FrameTransport, @unchecked Sendable {
    let label = "mute"
    private let lock = NSLock()
    private var waiting: CheckedContinuation<Data, Error>?
    private(set) var closed = false

    func send(_ frame: Data) async throws {}
    func receive() async throws -> Data {
        try await withCheckedThrowingContinuation { c in lock.withLock { waiting = c } }
    }
    func close() {
        let c = lock.withLock { () -> CheckedContinuation<Data, Error>? in
            defer { waiting = nil; closed = true }
            return waiting
        }
        c?.resume(throwing: TransportError.closed)
    }
}

@Suite struct LinesTests {
    private func pairing() throws -> Pairing {
        try Pairing(uri: "hedy://pair?v=1&name=T&gw=AAAAAAAAAAAAAAAAAAAAAA&device=AAAAAAAAAAAAAAAAAAAAAA&psk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&direct=127.0.0.1:1")
    }

    /// It used to hang for good, and with it every later attempt to reconnect.
    @Test(.timeLimit(.minutes(1))) func aHandshakeWithoutAnAnswerIsGivenUp() async throws {
        let t = Mute(), began = Date(), p = try pairing()
        await #expect(throws: TransportError.self) { _ = try await ControlChannel.open(over: t, pairing: p, timeout: 0.2) }
        #expect(t.closed && Date().timeIntervalSince(began) < 2)
    }

    @Test(.timeLimit(.minutes(1))) func acancelledHandshakeEndsAtOnce() async throws {
        let t = Mute(), began = Date(), p = try pairing()
        let task = Task { try await ControlChannel.open(over: t, pairing: p, timeout: 30) }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        await #expect(throws: (any Error).self) { _ = try await task.value }
        #expect(t.closed && Date().timeIntervalSince(began) < 5)
    }

    @Test func nothingIsStoppedAfterASuccess() async throws {
        let stopped = Mute()
        let v = try await withTimeout(0.1, stop: { stopped.close() }) { 7 }
        try await Task.sleep(for: .milliseconds(250))
        #expect(v == 7 && !stopped.closed)
    }

    @Test func standbyIsAnEvent() {
        let id = UUID()
        guard case .relayStandby(let i, let a)? = GatewayClient.event(["t": "relay.standby", "id": .string(id.uuidString), "addr": "192.0.2.1:5"]) else {
            Issue.record("not understood")
            return
        }
        #expect(i == id && a == "192.0.2.1:5")
    }

    @Test func onlySilenceIsSpared() {
        #expect(CallSession.silent([Int16](repeating: 0, count: 320)))
        #expect(CallSession.silent([Int16](repeating: 100, count: 320)))
        #expect(!CallSession.silent([Int16](repeating: 700, count: 320)))
    }
}
