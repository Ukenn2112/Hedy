import Foundation
import Network

/// Parameters of one call's media (protocol §2.3 `media`).
public struct MediaParams: Sendable, Equatable, CustomStringConvertible {
    public var description: String { "MediaParams(session: \(session), port: \(port), rate: \(rate), ptime: \(ptime), turn: \(turn.map(String.init(describing:)) ?? "none"))" }

    public var session: UInt32
    public var key: Data
    public var port: UInt16
    public var rate: Int
    public var ptime: Int
    public var turn: TurnServer?

    public init?(_ j: JSON?) {
        guard let j, let s = j["session"]?.uint32, let k = j["key"]?.string.flatMap({ Data(base64URL: $0) }), k.count == 32,
              let p = j["port"]?.int, p > 0, p < 65536 else { return nil }
        session = s
        key = k
        port = UInt16(p)
        rate = j["rate"]?.int ?? 16000
        ptime = j["ptime"]?.int ?? 20
        turn = TurnServer(j["turn"])
    }
}

/// One candidate path to the gateway's media port.
final class MediaPath: @unchecked Sendable {
    let name: String
    let transmit: (Data) -> Void
    let close: () -> Void
    var srtt: Double?           // seconds
    var bestRtt: Double?
    var lastReply: Date?
    var lastHeard: Date?        // any authenticated packet, audio included
    var sentProbes = 0
    var replies = 0
    var nextProbe = Date.distantPast
    var probeSent: [UInt32: Date] = [:]
    var ready = false

    init(name: String, transmit: @escaping (Data) -> Void, close: @escaping () -> Void) {
        self.name = name
        self.transmit = transmit
        self.close = close
    }

    /// Heard from recently: probes answer every second, audio every 20 ms on the active path.
    var alive: Bool { lastHeard.map { Date().timeIntervalSince($0) < 2.5 } ?? false }
    /// The active path carries audio; silence for this long means it broke.
    var stalled: Bool { lastHeard.map { Date().timeIntervalSince($0) > 0.6 } ?? true }
    var loss: Double { sentProbes < 5 ? 0 : 1 - Double(replies) / Double(sentProbes) }
}

/// Encrypted UDP media with probing and path selection (protocol §3, §4).
public final class MediaSession: @unchecked Sendable {
    public struct PathInfo: Sendable, Equatable {
        public let name: String
        public let rttMilliseconds: Int?
        public let active: Bool
    }

    public let crypto: MediaCrypto
    let queue = DispatchQueue(label: "hedy.media", qos: .userInteractive)
    private var paths: [MediaPath] = []
    private var active: MediaPath?
    private var betterSince: (MediaPath, Date)?
    private var seq: UInt32 = 0
    private var replay = ReplayWindow()
    private var timer: DispatchSourceTimer?
    private var probeID: UInt32 = 0
    private let onAudio: @Sendable (_ timestamp: UInt32, _ seq: UInt32, _ opus: Data) -> Void
    public var onPathChange: (@Sendable ([PathInfo]) -> Void)?
    private var stopped = false
    /// The TURN allocation in use (the newest); older ones close with their paths.
    private var turn: TurnClient?
    private var turns: [TurnClient] = []
    /// What the paths were opened to, to open them again after a network change.
    private var directTargets: [(host: String, port: UInt16)] = []
    private var relayServer: TurnServer?
    private var onRelayCandidate: (@Sendable (String) -> Void)?
    /// The gateway's relayed addresses, for allocations opened later: the first,
    /// and the one over its second line if it has one.
    private var relayPeer: String?
    private var relayStandby: String?
    private var relayPeers: [String] { relayPeer == relayStandby ? [relayPeer].compactMap { $0 } : [relayPeer, relayStandby].compactMap { $0 } }
    private var started = Date()
    private var nextRevival = Date.distantPast
    private var round = 1, won = 0
    private var watcher: NetworkWatcher?

    public init(params: MediaParams, onAudio: @escaping @Sendable (UInt32, UInt32, Data) -> Void) {
        crypto = MediaCrypto(key: params.key, session: params.session)
        self.onAudio = onAudio
    }

    /// Adds a direct UDP path to `host:port`.
    public func addDirect(host: String, port: UInt16) {
        queue.async {
            self.directTargets.append((host, port))
            self.openDirect(host: host, port: port)
        }
    }

    private func openDirect(host: String, port: UInt16) {
        guard !stopped else { return }
        let params = NWParameters.udp
        params.serviceClass = .interactiveVoice
        let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: params)
        let path = MediaPath(name: "direct \(host)", transmit: { conn.send(content: $0, completion: .idempotent) }, close: { conn.cancel() })
        conn.stateUpdateHandler = { [weak self, weak path] state in
            guard let self, let path else { return }
            if case .ready = state { path.ready = true; self.probe(path) }
        }
        paths.append(path)
        conn.start(queue: queue)
        receive(on: conn, path: path)
    }

    /// Adds the TURN path (protocol §5). `onCandidate` gets this side's relayed
    /// address, to be sent to the gateway as `relay.candidate`.
    public func addRelay(_ server: TurnServer, onCandidate: @escaping @Sendable (String) -> Void) {
        queue.async { [weak self] in
            guard let self, self.relayServer == nil else { return }
            self.relayServer = server
            self.onRelayCandidate = onCandidate
            self.openRelay(server, onCandidate: onCandidate)
        }
    }

    /// A new TURN allocation; its relayed address goes to the gateway, which
    /// then sends to it instead of the previous one.
    private func openRelay(_ server: TurnServer, avoiding: NWInterface.InterfaceType? = nil, onCandidate: @escaping @Sendable (String) -> Void) {
        guard !stopped else { return }
        let t = TurnClient(server: server, avoiding: avoiding), round = self.round
        let path = MediaPath(name: "relay", transmit: { [weak t] in t?.send($0) }, close: { [weak self, weak t] in
            t?.cancel()
            if let self, let t { self.turns.removeAll { $0 === t } }
        })
        // The gateway sends to one address: the first that is there wins its round,
        // so a network that leads nowhere does not count.
        t.onRelayed = { [weak self, weak t, weak path] address in
            guard let self, let t, let path else { return }
            guard round > self.won else {
                path.close()
                self.paths.removeAll { $0 === path }
                return
            }
            self.won = round
            self.turn = t
            onCandidate(address)
        }
        t.onBound = { [weak self, weak path] in
            guard let self, let path else { return }
            path.ready = true
            self.probe(path)
        }
        t.onData = { [weak self, weak path] data in
            guard let self, let path, !self.stopped else { return }
            self.handle(data, from: path)
        }
        t.onFailure = { HedyLog.log("relay path unavailable: \($0)") }
        t.setPeers(relayPeers)
        turns.append(t)
        paths.append(path)
        t.start(queue: queue)
    }

    /// The network changed: open every path again over the network as it is now
    /// (sockets stay on the interface they started on, and a TURN allocation is
    /// bound to the address it came from). The old paths keep carrying audio
    /// until a new one answers; the ones that went quiet are closed after a while.
    public func networkChanged() {
        queue.async { [weak self] in self?.reopen("network changed") }
    }

    private func reopen(_ why: String, everywhere: Bool = false) {
        guard !stopped else { return }
        let old = paths
        HedyLog.log("media: \(why), reopening \(old.count) path(s)")
        nextRevival = Date().addingTimeInterval(5)
        round += 1
        for d in directTargets { openDirect(host: d.host, port: d.port) }
        if let s = relayServer, let cb = onRelayCandidate {
            openRelay(s, onCandidate: cb)
            if everywhere, let used = watcher?.toAvoid { openRelay(s, avoiding: used, onCandidate: cb) }
        }
        queue.asyncAfter(deadline: .now() + 6) { [weak self] in self?.prune(old) }
    }

    /// Nothing comes over any path although the network is said to be there (a
    /// carrier dropped the mapping, the relay lost the allocation): start over.
    /// The gateway is heard at least every 200 ms, so this is not mere silence.
    private func reviveIfDead(_ now: Date) {
        guard now >= nextRevival, now.timeIntervalSince(paths.compactMap(\.lastHeard).max() ?? started) > Self.reviveAfter else { return }
        reopen("nothing is heard any more", everywhere: true)
        onSilence?()
    }
    private static let reviveAfter: Double = 1.5
    /// Nothing comes over any path: the control session may have to move as well.
    public var onSilence: (@Sendable () -> Void)?

    /// Closes paths from before a network change, except the active one.
    private func prune(_ old: [MediaPath]) {
        guard !stopped else { return }
        let gone = old.filter { p in p !== active && paths.contains { $0 === p } }
        for p in gone { p.close() }
        paths.removeAll { p in gone.contains { $0 === p } }
        if !gone.isEmpty { onPathChange?(snapshot()) }
    }

    /// The gateway's relayed address arrived (`relay.candidate`).
    public func setRelayPeer(_ addr: String) {
        queue.async {
            self.relayPeer = addr
            for t in self.turns { t.setPeers(self.relayPeers) }
        }
    }

    /// The gateway's address over its second line (`relay.standby`).
    public func setRelayStandby(_ addr: String) {
        queue.async {
            self.relayStandby = addr
            for t in self.turns { t.setPeers(self.relayPeers) }
        }
    }

    /// The gateway may have missed this side's address while the control session was down.
    public func repeatRelayCandidate() {
        queue.async { if let a = self.turn?.relayed { self.onRelayCandidate?(a) } }
    }

    /// How many of the gateway's lines the relay path uses now.
    public var relayLines: Int { queue.sync { turn?.boundPeers.count ?? 0 } }

    public func start() {
        queue.async { self.started = Date(); self.nextRevival = self.started.addingTimeInterval(5) }
        if watcher == nil {
            watcher = NetworkWatcher(queue: queue) { [weak self] satisfied, _ in
                if satisfied { self?.networkChanged() }
            }
        }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(100))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    public func stop() {
        queue.sync {
            stopped = true
            timer?.cancel()
            timer = nil
            watcher?.cancel()
            watcher = nil
            for p in paths { p.close() }
            paths.removeAll()
            turn = nil
            turns.removeAll()
            active = nil
        }
    }

    /// Sends one audio frame on the active path, or on every path while none has answered.
    public func sendAudio(timestamp: UInt32, opus: Data) {
        queue.async {
            guard !self.stopped else { return }
            var plain = Data()
            plain.appendBE32(timestamp)
            plain.append(0)
            plain.append(opus)
            let packet = self.seal(.audio, plain)
            if let a = self.active { self.send(packet, on: a) } else { for p in self.paths where p.ready { self.send(packet, on: p) } }
        }
    }

    public var pathInfo: [PathInfo] {
        queue.sync { snapshot() }
    }

    private func snapshot() -> [PathInfo] {
        paths.map { PathInfo(name: $0.name, rttMilliseconds: $0.srtt.map { Int($0 * 1000) }, active: $0 === active) }
    }

    private func seal(_ kind: MediaCrypto.Kind, _ plain: Data) -> Data {
        seq &+= 1
        return crypto.seal(kind, seq: seq, direction: .appToGateway, plaintext: plain)
    }

    private func send(_ packet: Data, on path: MediaPath) {
        path.transmit(packet)
    }

    private func probe(_ path: MediaPath) {
        probeID &+= 1
        var plain = Data()
        plain.appendBE32(probeID)
        plain.appendBE64(UInt64(Date().timeIntervalSince1970 * 1_000_000))
        path.probeSent[probeID] = Date()
        if path.probeSent.count > 32, let oldest = path.probeSent.min(by: { $0.value < $1.value })?.key { path.probeSent.removeValue(forKey: oldest) }
        path.sentProbes += 1
        // The active path is judged stalled after 600 ms without a packet, and
        // audio from the gateway stops whenever the far end is silent (a call
        // still ringing out): probe it often enough to stay heard.
        path.nextProbe = Date().addingTimeInterval(path.lastReply == nil || path === active ? 0.2 : 1.0)
        send(seal(.probe, plain), on: path)
    }

    private func receive(on conn: NWConnection, path: MediaPath) {
        conn.receiveMessage { [weak self, weak path] data, _, _, error in
            guard let self, let path, !self.stopped else { return }
            if let data { self.handle(data, from: path) }
            if error == nil || conn.state == .ready { self.receive(on: conn, path: path) }
        }
    }

    private func handle(_ data: Data, from path: MediaPath) {
        guard let p = crypto.open(data, direction: .gatewayToApp), replay.accept(p.seq) else { return }
        path.lastHeard = Date()
        switch p.kind {
        case .audio:
            guard p.plaintext.count > 5 else { return }
            let ts = p.plaintext.be32(at: 0)
            onAudio(ts, p.seq, Data(p.plaintext.dropFirst(5)))
        case .probeReply:
            guard p.plaintext.count >= 12, let sent = path.probeSent.removeValue(forKey: p.plaintext.be32(at: 0)) else { return }
            let rtt = Date().timeIntervalSince(sent)
            path.srtt = path.srtt.map { 0.8 * $0 + 0.2 * rtt } ?? rtt
            path.lastReply = Date()
            path.replies += 1
            if active == nil { select() }
        case .probe:
            send(crypto.seal(.probeReply, seq: { seq &+= 1; return seq }(), direction: .appToGateway, plaintext: p.plaintext), on: path)
        }
    }

    private func tick() {
        let now = Date()
        for t in turns { t.tick(now) }
        for p in paths where p.ready && now >= p.nextProbe { probe(p) }
        reviveIfDead(now)
        select()
        judgeCongestion(now)
    }

    /// Answers that take much longer than the quickest one mean that packets queue
    /// up on a slow line somewhere: `onCongestion(true)` asks for a lower bit rate.
    private func judgeCongestion(_ now: Date) {
        guard let a = active, let rtt = a.srtt else { return }
        a.bestRtt = min(a.bestRtt ?? rtt, rtt)
        if rtt > a.bestRtt! + 0.15 { slowUntil = now.addingTimeInterval(20) }
        let slow = now < slowUntil
        if slow != congested {
            congested = slow
            HedyLog.log("media: \(slow ? "the line is slow (\(Int(rtt * 1000)) ms), lowering" : "raising") the bit rate")
            onCongestion?(slow)
        }
    }
    private var slowUntil = Date.distantPast
    private var congested = false
    var onCongestion: ((Bool) -> Void)?

    /// Path selection rules of protocol §4.
    private func select() {
        let usable = paths.filter { $0.alive && $0.loss < 0.05 && $0.srtt != nil }
            .sorted { $0.srtt! < $1.srtt! }
        let previous = active
        if let a = active, a.stalled, let other = usable.first(where: { $0 !== a && !$0.stalled }) {
            // Fail over at once; stay put if no other path is any better off.
            active = other
            betterSince = nil
        } else if let a = active, !a.alive {
            active = usable.first
            betterSince = nil
        } else if active == nil {
            active = usable.first ?? paths.filter { $0.alive }.first
        } else if let a = active, let best = usable.first, best !== a, let ar = a.srtt, best.srtt! + 0.020 < ar {
            if let (cand, since) = betterSince, cand === best {
                if Date().timeIntervalSince(since) > 3 { active = best; betterSince = nil }
            } else {
                betterSince = (best, Date())
            }
        } else {
            betterSince = nil
        }
        if previous !== active { onPathChange?(snapshot()) }
    }
}
