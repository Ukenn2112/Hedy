import Foundation
import Network

public enum TransportError: Error, Equatable {
    case closed, timeout, frameTooLarge, connectFailed(String)
}

/// A reliable stream of frames (protocol §2): TCP with a 2-byte length prefix, or a
/// WebSocket through the relay.
public protocol FrameTransport: AnyObject, Sendable {
    var label: String { get }
    func send(_ frame: Data) async throws
    func receive() async throws -> Data
    func close()
}

/// Waits for `operation`, failing with `TransportError.timeout` after `seconds`.
/// The group ends only when the operation has ended as well, and waiting for a
/// connection is not something that a cancelled task gives up: `stop` has to make
/// it end (by closing the connection). It is not called after a success.
func withTimeout<T: Sendable>(_ seconds: Double, stop: @escaping @Sendable () -> Void, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    let once = Once()
    return try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            do { try await Task.sleep(for: .seconds(seconds)) } catch {
                once.run(stop)
                throw error
            }
            once.run(stop)
            throw TransportError.timeout
        }
        defer { group.cancelAll() }
        let value = try await group.next()!
        once.run {}
        return value
    }
}

/// TCP transport on Network.framework.
public final class TCPFrameTransport: FrameTransport, @unchecked Sendable {
    public let label: String
    let connection: NWConnection
    let queue = DispatchQueue(label: "hedy.tcp")
    private var buffer = Data()
    private let lock = NSLock()

    private init(connection: NWConnection, label: String) {
        self.connection = connection
        self.label = label
    }

    /// Connects to `host:port`; `interface` restricts the path when set.
    public static func connect(_ target: Pairing.HostPort, timeout: Double = 5, prohibit: [NWInterface.InterfaceType] = []) async throws -> TCPFrameTransport {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 20
        tcp.keepaliveInterval = 10
        tcp.keepaliveCount = 3
        tcp.connectionTimeout = Int(timeout.rounded(.up))
        let params = NWParameters(tls: nil, tcp: tcp)
        params.prohibitedInterfaceTypes = prohibit
        params.serviceClass = .responsiveData
        guard let port = NWEndpoint.Port(rawValue: target.port) else { throw TransportError.connectFailed("port") }
        let conn = NWConnection(host: NWEndpoint.Host(target.host), port: port, using: params)
        let t = TCPFrameTransport(connection: conn, label: "tcp \(target)")
        try await withTimeout(timeout, stop: { conn.cancel() }) {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let once = Once()
                conn.stateUpdateHandler = { state in
                    switch state {
                    case .ready: once.run { cont.resume() }
                    case .failed(let e): once.run { cont.resume(throwing: TransportError.connectFailed("\(e)")) }
                    case .waiting(let e): once.run { cont.resume(throwing: TransportError.connectFailed("\(e)")) }
                    case .cancelled: once.run { cont.resume(throwing: TransportError.closed) }
                    default: break
                    }
                }
                conn.start(queue: t.queue)
            }
        }
        conn.stateUpdateHandler = nil
        return t
    }

    public func send(_ frame: Data) async throws {
        guard frame.count <= 0xffff else { throw TransportError.frameTooLarge }
        var d = Data()
        d.appendBE16(UInt16(frame.count))
        d.append(frame)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: d, completion: .contentProcessed { e in
                if let e { cont.resume(throwing: TransportError.connectFailed("\(e)")) } else { cont.resume() }
            })
        }
    }

    private func readMore() async throws {
        let chunk: Data = try await withCheckedThrowingContinuation { cont in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
                if let data, !data.isEmpty { cont.resume(returning: data) } else if let error { cont.resume(throwing: TransportError.connectFailed("\(error)")) } else if complete { cont.resume(throwing: TransportError.closed) } else { cont.resume(returning: Data()) }
            }
        }
        lock.withLock { buffer.append(chunk) }
    }

    public func receive() async throws -> Data {
        while true {
            let frame: Data? = lock.withLock {
                guard buffer.count >= 2 else { return nil }
                let b = buffer.startIndex
                let n = Int(buffer[b]) << 8 | Int(buffer[b + 1])
                guard buffer.count >= 2 + n else { return nil }
                let f = Data(buffer[(b + 2)..<(b + 2 + n)])
                buffer.removeFirst(2 + n)
                return f
            }
            if let frame { return frame }
            try await readMore()
        }
    }

    public func close() { connection.cancel() }

    /// The interface the connection actually uses (Wi-Fi, cellular, VPN …).
    public var interfaceDescription: String {
        guard let path = connection.currentPath else { return "?" }
        if path.usesInterfaceType(.other) { return "vpn" }
        if path.usesInterfaceType(.wifi) { return "wifi" }
        if path.usesInterfaceType(.wiredEthernet) { return "ethernet" }
        if path.usesInterfaceType(.cellular) { return "cellular" }
        return "other"
    }
}

/// WebSocket transport through the relay (protocol §6).
public final class WebSocketFrameTransport: FrameTransport, @unchecked Sendable {
    public let label: String
    let task: URLSessionWebSocketTask
    let session: URLSession

    private init(task: URLSessionWebSocketTask, session: URLSession, label: String) {
        self.task = task
        self.session = session
        self.label = label
    }

    static func url(relay: URL, gatewayID: Data) -> URL {
        var c = URLComponents(url: relay, resolvingAgainstBaseURL: false)!
        c.scheme = "wss"
        c.path = (c.path.hasSuffix("/") ? String(c.path.dropLast()) : c.path) + "/v1/app/\(gatewayID.base64URL)"
        return c.url!
    }

    public static func connect(relay: URL, gatewayID: Data, timeout: Double = 8) async throws -> WebSocketFrameTransport {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.networkServiceType = .responsiveData
        let session = URLSession(configuration: config)
        let task = session.webSocketTask(with: url(relay: relay, gatewayID: gatewayID))
        task.maximumMessageSize = 70_000
        task.resume()
        let t = WebSocketFrameTransport(task: task, session: session, label: "relay")
        // The relay sends nothing before our first frame; a ping proves the upgrade worked.
        try await withTimeout(timeout, stop: { t.close() }) {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                task.sendPing { e in if let e { cont.resume(throwing: TransportError.connectFailed("\(e)")) } else { cont.resume() } }
            }
        }
        return t
    }

    public func send(_ frame: Data) async throws {
        do { try await task.send(.data(frame)) } catch { throw TransportError.connectFailed("\(error)") }
    }

    public func receive() async throws -> Data {
        while true {
            let m: URLSessionWebSocketTask.Message
            do { m = try await task.receive() } catch { throw TransportError.closed }
            if case .data(let d) = m {
                if d.isEmpty { throw TransportError.closed }
                return d
            }
        }
    }

    public func close() {
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }
}

/// The same over Network.framework, which can keep off a kind of interface: for a
/// Wi-Fi that is joined but leads nowhere, while there is a cellular line.
final class OtherLineTransport: FrameTransport, @unchecked Sendable {
    let label = "relay"
    private let connection: NWConnection

    private init(_ c: NWConnection) { connection = c }

    static func connect(relay: URL, gatewayID: Data, avoiding: NWInterface.InterfaceType, timeout: Double) async throws -> OtherLineTransport {
        let params = NWParameters.tls
        params.prohibitedInterfaceTypes = [avoiding]
        params.serviceClass = .responsiveData
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 70_000
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        let conn = NWConnection(to: .url(WebSocketFrameTransport.url(relay: relay, gatewayID: gatewayID)), using: params)
        let t = OtherLineTransport(conn)
        try await withTimeout(timeout, stop: { conn.cancel() }) {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let once = Once()
                conn.stateUpdateHandler = { state in
                    switch state {
                    case .ready: once.run { cont.resume() }
                    case .failed(let e), .waiting(let e): once.run { cont.resume(throwing: TransportError.connectFailed("\(e)")) }
                    case .cancelled: once.run { cont.resume(throwing: TransportError.closed) }
                    default: break
                    }
                }
                conn.start(queue: DispatchQueue(label: "hedy.otherline"))
            }
        }
        conn.stateUpdateHandler = nil
        return t
    }

    func send(_ frame: Data) async throws {
        let context = NWConnection.ContentContext(identifier: "frame", metadata: [NWProtocolWebSocket.Metadata(opcode: .binary)])
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: frame, contentContext: context, isComplete: true, completion: .contentProcessed { e in
                if let e { cont.resume(throwing: TransportError.connectFailed("\(e)")) } else { cont.resume() }
            })
        }
    }

    func receive() async throws -> Data {
        while true {
            let (data, opcode): (Data?, NWProtocolWebSocket.Opcode?) = try await withCheckedThrowingContinuation { cont in
                connection.receiveMessage { data, context, _, error in
                    if error != nil { return cont.resume(throwing: TransportError.closed) }
                    let m = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                    cont.resume(returning: (data, m?.opcode))
                }
            }
            switch opcode {
            case .binary:
                guard let data, !data.isEmpty else { throw TransportError.closed }
                return data
            case .close, nil: throw TransportError.closed
            default: continue
            }
        }
    }

    func close() { connection.cancel() }
}

final class Once: @unchecked Sendable {
    private var done = false
    private let lock = NSLock()
    func run(_ f: () -> Void) {
        let first: Bool = lock.withLock { defer { done = true }; return !done }
        if first { f() }
    }
}
