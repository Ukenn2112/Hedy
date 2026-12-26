import Foundation

/// An authenticated, encrypted control session with a gateway (protocol §2).
public actor ControlChannel {
    public nonisolated let transport: FrameTransport
    private var tx: FrameCipher
    private var rx: FrameCipher

    private let sendLimit: Double
    /// The frame that went out last. The gateway takes them in the order they were sealed in only.
    private var last: Task<Void, Error>?

    private init(transport: FrameTransport, keys: ControlHandshake.Keys, sendLimit: Double) {
        self.transport = transport
        self.sendLimit = sendLimit
        tx = FrameCipher(key: keys.c2s)
        rx = FrameCipher(key: keys.s2c)
    }

    /// Runs the handshake over an already connected transport. A later send that takes
    /// longer than `sendLimit` ends the session, so that whoever waits for it (the
    /// pings that prove the path works, for one) does not wait for good.
    public static func open(over transport: FrameTransport, pairing: Pairing, timeout: Double = 4, sendLimit: Double = 10) async throws -> ControlChannel {
        let hs = ControlHandshake(deviceID: pairing.deviceID, psk: pairing.psk)
        do {
            let keys = try await withTimeout(timeout, stop: { transport.close() }) {
                try await transport.send(hs.clientHello)
                return try hs.finish(serverHello: try await transport.receive())
            }
            return ControlChannel(transport: transport, keys: keys, sendLimit: sendLimit)
        } catch {
            transport.close()
            throw error
        }
    }

    public func send(_ message: JSON) async throws {
        let frame = try tx.seal(message.encoded())
        let limit = Task { [transport, sendLimit] in
            try await Task.sleep(for: .seconds(sendLimit))
            transport.close()
        }
        defer { limit.cancel() }
        let mine = Task { [transport, last] in
            _ = await last?.result
            try await transport.send(frame)
        }
        last = mine
        try await mine.value
    }

    /// The next message; throws when the session ends.
    public func receive() async throws -> JSON {
        while true {
            let frame = try await transport.receive()
            let plain = try rx.open(frame)
            if let m = JSON.decode(plain), m["t"]?.string != nil { return m }
        }
    }

    public nonisolated func close() { transport.close() }
}
