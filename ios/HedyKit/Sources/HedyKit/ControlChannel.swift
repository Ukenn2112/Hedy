import Foundation

/// An authenticated, encrypted control session with a gateway (protocol §2).
public actor ControlChannel {
    public nonisolated let transport: FrameTransport
    private var tx: FrameCipher
    private var rx: FrameCipher

    private init(transport: FrameTransport, keys: ControlHandshake.Keys) {
        self.transport = transport
        tx = FrameCipher(key: keys.c2s)
        rx = FrameCipher(key: keys.s2c)
    }

    /// Runs the handshake over an already connected transport.
    public static func open(over transport: FrameTransport, pairing: Pairing, timeout: Double = 4) async throws -> ControlChannel {
        let hs = ControlHandshake(deviceID: pairing.deviceID, psk: pairing.psk)
        do {
            let keys = try await withTimeout(timeout, stop: { transport.close() }) {
                try await transport.send(hs.clientHello)
                return try hs.finish(serverHello: try await transport.receive())
            }
            return ControlChannel(transport: transport, keys: keys)
        } catch {
            transport.close()
            throw error
        }
    }

    public func send(_ message: JSON) async throws {
        let frame = try tx.seal(message.encoded())
        try await transport.send(frame)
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
