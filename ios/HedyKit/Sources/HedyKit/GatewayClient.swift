import Foundation
import Network

public struct LineState: Sendable, Equatable, Codable {
    public var gatewayName: String = ""
    public var registered = false
    public var number: String?
    public var access: String?
    public var version: String?
    /// An assistant is connected (protocol §9); nil from a gateway that knows
    /// nothing of assistants.
    public var agent: Bool?
    public init() {}
}

public struct IncomingCall: Sendable, Equatable {
    public var id: UUID
    public var from: String
    public var name: String?
    public var media: MediaParams?
}

public struct TextMessage: Sendable, Equatable, Codable, Identifiable {
    public var seq: Int64
    public var from: String
    public var body: String
    public var time: Date
    public var id: Int64 { seq }

    init?(_ j: JSON) {
        guard let s = j["seq"]?.int64, let f = j["from"]?.string, let b = j["body"]?.string else { return nil }
        seq = s
        from = f
        body = b
        time = Date(timeIntervalSince1970: j["time"]?.double ?? Date().timeIntervalSince1970)
    }
}

public enum GatewayEvent: Sendable {
    case connected(via: String)
    case disconnected(String)
    case state(LineState)
    case incomingCall(IncomingCall)
    case callProgress(id: UUID, state: String)
    case callMedia(id: UUID, media: MediaParams)
    case relayCandidate(id: UUID, addr: String)
    case relayStandby(id: UUID, addr: String)
    case callConnected(id: UUID)
    case callEnded(id: UUID, reason: String, code: Int?)
    case message(TextMessage)
    case messageBatch([TextMessage], last: Int64)
    case messageStatus(id: UUID, status: String, error: String?)
    case assistant(AssistantMessage)
}

/// Keeps a control session to one gateway, racing the direct addresses and the
/// relay, and reconnecting while `run()` is active. When the network changes
/// (Wi-Fi ↔ cellular, another Wi-Fi, a VPN) it races the paths again at once and
/// moves the session to the winner, so it leaves a path that broke and returns
/// to the direct path when the phone gets home; a session that stops answering
/// is dropped when `maxUnanswered` pings got no answer.
public actor GatewayClient {
    public let pairing: Pairing
    public nonisolated let events: AsyncStream<GatewayEvent>
    private let continuation: AsyncStream<GatewayEvent>.Continuation
    private var channel: ControlChannel?
    private var runner: Task<Void, Never>?
    private var reader: Task<Void, Never>?
    private var rerace: Task<Void, Never>?
    private var watcher: NetworkWatcher?
    private var hello: JSON
    public private(set) var via: String?
    /// Host of the direct address in use (media for direct paths goes there).
    public private(set) var directHost: String?
    /// When the current channel last delivered a frame.
    private var lastRx = Date.distantPast
    /// Bumped to cut the reconnect backoff short (network change).
    private var kicks = 0
    private var stops = 0
    private var retired = false

    static let pingEvery: Double = 10
    /// Counted, not timed: the app may be suspended between a ping and its answer.
    static let maxUnanswered = 2
    private var unanswered = 0
    private func pinged() { unanswered += 1 }
    /// While a call is on, or the assistant reports one: a dead path must not
    /// cost the owner the controls and the transcript for long.
    static let pingBusy: Double = 3
    static let busyFor: Double = 30
    private var calls: Set<UUID> = []
    private var lastNews = Date.distantPast
    private var busy: Bool { !calls.isEmpty || Date().timeIntervalSince(lastNews) < Self.busyFor }
    /// How often a session on the relay checks whether the direct path works again.
    static let retryDirectEvery: Double = 60

    public init(pairing: Pairing, hello: JSON = ["t": "hello", "wants": ["calls", "messages"]]) {
        self.pairing = pairing
        self.hello = hello
        (events, continuation) = AsyncStream.makeStream(of: GatewayEvent.self, bufferingPolicy: .unbounded)
    }

    public func setHello(_ h: JSON) async {
        hello = h
        if let channel { try? await channel.send(h) }
    }

    public var isConnected: Bool { channel != nil }

    /// Starts connecting (and reconnecting) in the background.
    public func start() {
        guard !retired else { return }
        watchNetwork()
        guard runner == nil else {
            // Already running: repeat the current state for a caller that reset its UI.
            // Not connected: try now instead of after the pause.
            guard let current = channel, let via else {
                kicks += 1
                return
            }
            continuation.yield(.connected(via: via))
            // It may have died while the app was suspended.
            if racing == 0 {
                rerace?.cancel()
                rerace = Task { if !(await answers(current, within: 1.5)) { await moveIfBetter(from: current) } }
            }
            return
        }
        runner = Task { await self.loop() }
    }

    /// Stops for good: this pairing or this client is not used any more. (After
    /// `stop()` a `connectOnce` that is on still connects: something waits for it.)
    public func retire() {
        retired = true
        stop()
    }

    public func stop() {
        stops += 1
        runner?.cancel()
        runner = nil
        rerace?.cancel()
        rerace = nil
        watcher?.cancel()
        watcher = nil
        let ch = channel
        channel = nil
        via = nil
        directHost = nil
        ch?.close()
    }

    /// Connects once, returning when the session is ready (or throwing).
    public func connectOnce(timeout: Double = 8) async throws {
        if channel != nil { return }
        guard !retired else { throw TransportError.closed }
        let (ch, label, host) = try await Self.race(pairing: pairing, timeout: timeout, avoiding: watcher?.toAvoid)
        if channel != nil {
            ch.close() // the background loop connected meanwhile
            return
        }
        try await adopt(ch, label: label, host: host, evenIfStopped: true)
        watchNetwork()
        if runner == nil { runner = Task { await self.loop() } }
    }

    public func send(_ message: JSON) async throws {
        guard let channel else { throw TransportError.closed }
        try await channel.send(message)
    }

    /// Re-evaluates the paths now (the app calls this when it has its own reason
    /// to think the network changed; the client also watches by itself).
    public func networkChanged(satisfied: Bool = true, description: String = "") {
        HedyLog.log("network changed: \(description.isEmpty ? "?" : description)")
        kicks += 1
        guard satisfied, runner != nil, let current = channel else { return }
        rerace?.cancel()
        rerace = Task { await self.moveIfBetter(from: current) }
    }

    /// A call hears nothing any more: the same, unless it is being done already.
    public func mediaIsSilent() {
        if racing == 0 { networkChanged(description: "no media") }
    }
    /// The number of the race that is on; one that was cancelled still runs to its end.
    private var racing = 0, races = 0

    private func watchNetwork() {
        guard watcher == nil else { return }
        watcher = NetworkWatcher(queue: DispatchQueue(label: "hedy.network")) { [weak self] satisfied, description in
            Task { await self?.networkChanged(satisfied: satisfied, description: description) }
        }
    }

    /// Makes `ch` the session: says hello, closes the one it replaces.
    /// From the hello on, the gateway has closed the one before.
    private func adopt(_ ch: ControlChannel, label: String, host: String?, evenIfStopped: Bool = false) async throws {
        let before = stops
        do {
            if !retired { try await ch.send(hello) }
            if retired || (stops != before && !evenIfStopped) { throw TransportError.closed }
        } catch {
            ch.close()
            throw error
        }
        let old = channel
        channel = ch
        via = label
        directHost = host
        lastRx = Date()
        unanswered = 0
        calls.removeAll() // the gateway tells about one that is still on
        old?.close()
        continuation.yield(.connected(via: label))
        reader = Task { await self.readLoop(ch) }
    }

    /// After a network change: race the paths again and move to the winner. The
    /// winner was reached over the network as it is now, so it is at least as
    /// good as the current session, and the direct path wins whenever it works.
    /// If nothing answers, keep the current session only if it still does.
    private func moveIfBetter(from current: ControlChannel) async {
        races += 1
        let mine = races
        racing = mine
        defer { if racing == mine { racing = 0 } }
        async let alive = answers(current, within: 2)
        do {
            let (ch, label, host) = try await Self.race(pairing: pairing, timeout: 6, avoiding: watcher?.toAvoid)
            guard !Task.isCancelled, channel === current else {
                ch.close()
                return
            }
            // The same path as before and still answering: nothing to gain.
            if label == via, await alive {
                ch.close()
                return
            }
            HedyLog.log("control: moving from \(via ?? "?") to \(label)")
            try await adopt(ch, label: label, host: host)
        } catch {
            guard !Task.isCancelled, channel === current else { return }
            if !(await answers(current, within: 3)) {
                HedyLog.log("control: \(via ?? "?") stopped answering after the network change")
                current.close()
            }
        }
    }

    /// Pings `ch` and waits for anything to come back.
    private func answers(_ ch: ControlChannel, within seconds: Double) async -> Bool {
        let sent = Date()
        try? await ch.send(["t": "ping", "n": 0])
        while Date().timeIntervalSince(sent) < seconds {
            if channel !== ch || Task.isCancelled { return false }
            if lastRx > sent { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return lastRx > sent
    }

    private func loop() async {
        var delay = 1.0
        while !Task.isCancelled {
            let k = kicks // one during the attempt counts as well: it was made on the old network
            if channel == nil {
                do {
                    let (ch, label, host) = try await Self.race(pairing: pairing, timeout: 8, avoiding: watcher?.toAvoid)
                    // Stopped meanwhile, or connected by someone else.
                    if Task.isCancelled || channel != nil {
                        ch.close()
                    } else {
                        try await adopt(ch, label: label, host: host)
                    }
                    delay = 1
                    continue
                } catch {
                    if channel == nil, !Task.isCancelled { continuation.yield(.disconnected("\(error)")) }
                }
                await wait(delay, since: k)
                delay = min(delay * 2, 10) // only runs while the app is in use or in a call
            } else {
                delay = 1
                await wait(1, since: k)
                await retryDirectIfDue()
            }
        }
    }

    private var lastDirectTry = Date()

    /// On the relay with direct addresses to try: every `retryDirectEvery`
    /// seconds, see whether the direct path works again (the home network
    /// came back without the phone's own network changing) and move to it.
    private func retryDirectIfDue() async {
        guard via == "relay", let current = channel, !pairing.direct.isEmpty,
              Date().timeIntervalSince(lastDirectTry) >= Self.retryDirectEvery else { return }
        lastDirectTry = Date()
        guard let (ch, label, host) = try? await Self.race(pairing: pairing, timeout: 4, directOnly: true) else { return }
        guard channel === current else {
            ch.close()
            return
        }
        HedyLog.log("control: direct path is back, moving from the relay")
        try? await adopt(ch, label: label, host: host)
    }

    /// Sleeps up to `seconds`, waking early on a network change.
    private func wait(_ seconds: Double, since k: Int) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, kicks == k, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    private func readLoop(_ ch: ControlChannel) async {
        // Pings keep NAT bindings and the relay open, and prove the path works:
        // the gateway answers each one, so silence means the path is gone.
        let pinger = Task { [weak self] in
            var n = 0
            while !Task.isCancelled {
                let every = await self?.busy == true ? GatewayClient.pingBusy : GatewayClient.pingEvery
                try? await Task.sleep(for: .seconds(every))
                guard let self, !Task.isCancelled else { return }
                if await self.unanswered >= GatewayClient.maxUnanswered {
                    HedyLog.log("control: no answer to \(GatewayClient.maxUnanswered) pings, reconnecting")
                    ch.close()
                    return
                }
                n += 1
                await self.pinged()
                try? await ch.send(["t": "ping", "n": .number(Double(n))])
            }
        }
        defer { pinger.cancel() }
        var parts = AssistantParts()
        do {
            while true {
                var m = try await ch.receive()
                if channel === ch {
                    lastRx = Date()
                    unanswered = 0
                }
                if m["t"]?.string == "ai.part" {
                    guard let whole = parts.add(m) else { continue }
                    m = whole
                }
                if let e = Self.event(m) {
                    note(e)
                    continuation.yield(e)
                }
            }
        } catch {
            ch.close()
            // A channel that was replaced closes quietly.
            guard channel === ch else { return }
            channel = nil
            via = nil
            directHost = nil
            kicks += 1
            continuation.yield(.disconnected("\(error)"))
        }
    }

    private func note(_ e: GatewayEvent) {
        switch e {
        case .incomingCall(let c): calls.insert(c.id)
        case .callMedia(let id, _), .callConnected(let id), .relayCandidate(let id, _): calls.insert(id)
        case .callEnded(let id, _, _): calls.remove(id)
        case .assistant: lastNews = Date()
        default: break
        }
    }

    static func event(_ m: JSON) -> GatewayEvent? {
        let id = m["id"]?.string.flatMap(UUID.init(uuidString:))
        switch m["t"]?.string {
        case "state":
            var s = LineState()
            s.gatewayName = m["gateway"]?.string ?? ""
            s.registered = m["line"]?["registered"]?.bool ?? false
            s.number = m["line"]?["number"]?.string
            s.access = m["line"]?["access"]?.string
            s.version = m["version"]?.string
            s.agent = m["agent"]?.bool
            return .state(s)
        case "call.incoming":
            guard let id else { return nil }
            return .incomingCall(IncomingCall(id: id, from: m["from"]?.string ?? "", name: m["name"]?.string, media: MediaParams(m["media"])))
        case "call.progress":
            guard let id else { return nil }
            return .callProgress(id: id, state: m["state"]?.string ?? "")
        case "call.media":
            guard let id, let media = MediaParams(m["media"]) else { return nil }
            return .callMedia(id: id, media: media)
        case "relay.candidate":
            guard let id, let addr = m["addr"]?.string else { return nil }
            return .relayCandidate(id: id, addr: addr)
        case "relay.standby":
            guard let id, let addr = m["addr"]?.string else { return nil }
            return .relayStandby(id: id, addr: addr)
        case "call.connected":
            return id.map { .callConnected(id: $0) }
        case "call.ended":
            guard let id else { return nil }
            return .callEnded(id: id, reason: m["reason"]?.string ?? "failed", code: m["code"]?.int)
        case "msg.incoming":
            return TextMessage(m).map { .message($0) }
        case "msg.batch":
            let items = (m["items"]?.array ?? []).compactMap(TextMessage.init)
            return .messageBatch(items, last: m["last"]?.int64 ?? items.last?.seq ?? 0)
        case "msg.status":
            guard let id else { return nil }
            return .messageStatus(id: id, status: m["status"]?.string ?? "failed", error: m["error"]?.string)
        default:
            return AssistantMessage(m).map { .assistant($0) }
        }
    }

    /// Happy-eyeballs over the direct addresses (and the relay, 300 ms later). Returns
    /// as soon as one handshake completes; later winners are closed.
    static func race(pairing: Pairing, timeout: Double, directOnly: Bool = false, avoiding: NWInterface.InterfaceType? = nil) async throws -> (ControlChannel, String, String?) {
        var attempts: [Attempt] = []
        for (i, target) in pairing.direct.enumerated() {
            attempts.append {
                if i > 0 { try await Task.sleep(for: .milliseconds(150 * i)) }
                let t = try await TCPFrameTransport.connect(target, timeout: timeout)
                let ch = try await ControlChannel.open(over: t, pairing: pairing)
                return (ch, "\(t.interfaceDescription) \(target)", target.host)
            }
        }
        if let relay = pairing.relay, !directOnly {
            attempts.append {
                try await Task.sleep(for: .milliseconds(pairing.direct.isEmpty ? 0 : 300))
                let t = try await WebSocketFrameTransport.connect(relay: relay, gatewayID: pairing.gatewayID)
                let ch = try await ControlChannel.open(over: t, pairing: pairing)
                return (ch, "relay", nil)
            }
            // The network in use may lead nowhere: also over the device's other
            // one, a little later, so that it is not taken without need.
            if let avoiding {
                attempts.append {
                    try await Task.sleep(for: .milliseconds(1500))
                    let t = try await OtherLineTransport.connect(relay: relay, gatewayID: pairing.gatewayID, avoiding: avoiding, timeout: timeout)
                    let ch = try await ControlChannel.open(over: t, pairing: pairing)
                    return (ch, "relay", nil)
                }
            }
        }
        return try await first(of: attempts, within: timeout + 6)
    }

    typealias Way = (ControlChannel, String, String?)
    typealias Attempt = @Sendable () async throws -> Way

    /// The attempts have their own time limits; `limit` is for one that does not keep to them.
    static func first(of attempts: [Attempt], within limit: Double) async throws -> Way {
        guard !attempts.isEmpty else { throw TransportError.connectFailed("no address") }
        return try await withCheckedThrowingContinuation { cont in
            let race = Race(count: attempts.count, cont)
            Task {
                try? await Task.sleep(for: .seconds(limit))
                race.end(TransportError.timeout)
            }
            for a in attempts {
                Task {
                    do {
                        let v = try await a()
                        if !race.win(v) { v.0.close() }
                    } catch {
                        race.fail(error)
                    }
                }
            }
        }
    }
}

private final class Race: @unchecked Sendable {
    typealias Value = (ControlChannel, String, String?)
    private let lock = NSLock()
    private var remaining: Int
    private var done = false
    private var cont: CheckedContinuation<Value, Error>?

    init(count: Int, _ cont: CheckedContinuation<Value, Error>) {
        remaining = count
        self.cont = cont
    }

    func win(_ v: Value) -> Bool {
        let c: CheckedContinuation<Value, Error>? = lock.withLock {
            remaining -= 1
            guard !done else { return nil }
            done = true
            defer { cont = nil }
            return cont
        }
        c?.resume(returning: v)
        return c != nil
    }

    /// Whatever is still on is too late.
    func end(_ e: Error) {
        let c: CheckedContinuation<Value, Error>? = lock.withLock {
            guard !done else { return nil }
            done = true
            defer { cont = nil }
            return cont
        }
        c?.resume(throwing: e)
    }

    func fail(_ e: Error) {
        let c: CheckedContinuation<Value, Error>? = lock.withLock {
            remaining -= 1
            guard !done, remaining == 0 else { return nil }
            done = true
            defer { cont = nil }
            return cont
        }
        c?.resume(throwing: e)
    }
}
