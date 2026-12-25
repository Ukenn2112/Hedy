import CryptoKit
import Foundation
import Network

/// TURN server and credentials handed out by the gateway in a call's `media`
/// (protocol §5).
public struct TurnServer: Sendable, Equatable, CustomStringConvertible {
    public var description: String { "TurnServer(\(host):\(port))" }

    public var host: String
    public var port: UInt16
    public var username: String
    public var credential: String

    public init?(_ j: JSON?) {
        guard let j, let h = j["host"]?.string, let u = j["username"]?.string, let c = j["credential"]?.string else { return nil }
        let p = j["port"]?.int ?? 3478
        guard p > 0, p < 65536 else { return nil }
        host = h
        port = UInt16(p)
        username = u
        credential = c
    }
}

/// A UDP TURN allocation (RFC 8656 subset) carrying one call's media to the
/// gateway's relayed addresses through bound channels. A gateway with two lines
/// has an address on each: every packet goes to both, and whichever copy comes
/// first counts, so a line that fails is not heard. All methods run on the
/// owning media queue.
final class TurnClient: @unchecked Sendable {
    private static let magic: UInt32 = 0x2112_A442
    private enum Method: UInt16 { case allocate = 0x0003, refresh = 0x0004, channelBind = 0x0009 }

    let connection: NWConnection
    private let server: TurnServer
    private var realm: String?
    private var nonce: String?
    private var key = Data()
    private var pending: (method: Method, tid: Data, tries: Int, next: Date, channel: UInt16)?
    private var authRetries = 0
    private var nextRefresh = Date.distantFuture
    private var refreshWanted = false
    private(set) var relayed: String?
    var bound: Bool { peers.contains { $0.bound } }

    /// An address of the gateway. The server ties a channel to its peer for as
    /// long as the allocation lives, so a new address gets a new channel.
    private struct Peer {
        let address: String
        let ip: [UInt8]
        let port: UInt16
        let channel: UInt16
        var bound = false
        var bindWanted = true
        /// The server refused it: not asked for again.
        var refused = false
    }
    private var peers: [Peer] = []
    /// Of all addresses so far: one that is named again must get its own back.
    private var channels: [String: UInt16] = [:]
    private var releasing = false

    var onRelayed: ((String) -> Void)?
    var onBound: (() -> Void)?
    var onData: ((Data) -> Void)?
    var onFailure: ((String) -> Void)?

    /// `avoiding` keeps it off that kind of interface.
    init(server: TurnServer, avoiding: NWInterface.InterfaceType? = nil) {
        self.server = server
        let params = NWParameters.udp
        params.serviceClass = .interactiveVoice
        if let avoiding { params.prohibitedInterfaceTypes = [avoiding] }
        connection = NWConnection(host: NWEndpoint.Host(server.host), port: NWEndpoint.Port(rawValue: server.port)!, using: params)
    }

    func start(queue: DispatchQueue) {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: if self.relayed == nil && self.pending == nil { self.request(.allocate) }
            case .failed(let e): self.onFailure?("\(e)")
            default: break
            }
        }
        connection.start(queue: queue)
        receive()
    }

    func cancel() {
        if relayed != nil {
            releasing = true
            request(.refresh) // lifetime 0 releases the allocation
        }
        connection.cancel()
    }

    /// The gateway's relayed addresses, `ip:port` (IPv4); ones not named any more are dropped.
    func setPeers(_ addresses: [String]) {
        peers.removeAll { !addresses.contains($0.address) }
        for a in addresses where !peers.contains(where: { $0.address == a }) {
            guard let colon = a.lastIndex(of: ":"), let port = UInt16(a[a.index(after: colon)...]) else { continue }
            let parts = a[..<colon].split(separator: ".").compactMap { UInt8($0) }
            guard parts.count == 4, channels.count < 0x1000 else { continue }
            let channel = channels[a] ?? 0x4000 + UInt16(channels.count)
            channels[a] = channel
            peers.append(Peer(address: a, ip: parts, port: port, channel: channel))
        }
        next()
    }

    /// The addresses that packets go to now.
    var boundPeers: [String] { peers.filter(\.bound).map(\.address) }

    func send(_ data: Data) {
        for p in peers where p.bound {
            var pkt = Data(capacity: data.count + 4)
            pkt.appendBE16(p.channel)
            pkt.appendBE16(UInt16(data.count))
            pkt.append(data)
            connection.send(content: pkt, completion: .idempotent)
        }
    }

    /// Retransmissions and refreshes; called from the media timer.
    func tick(_ now: Date) {
        if let p = pending, now >= p.next {
            if p.tries >= 6 {
                pending = nil
                if relayed == nil { onFailure?("no answer from the TURN server") }
            } else {
                transmit(p.method, tid: p.tid, tries: p.tries + 1, channel: p.channel)
            }
        }
        if relayed != nil, now >= nextRefresh {
            nextRefresh = now.addingTimeInterval(240)
            refreshWanted = true
            for i in peers.indices where peers[i].bound { peers[i].bindWanted = true }
            next()
        }
    }

    // MARK: Requests

    private func next() {
        guard pending == nil, relayed != nil else { return }
        if refreshWanted {
            refreshWanted = false
            request(.refresh)
        } else if let i = peers.firstIndex(where: { $0.bindWanted && !$0.refused }) {
            peers[i].bindWanted = false
            request(.channelBind, channel: peers[i].channel)
        }
    }

    private func request(_ m: Method, channel: UInt16 = 0) {
        var tid = Data(count: 12)
        _ = tid.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 12, $0.baseAddress!) }
        transmit(m, tid: tid, tries: 1, channel: channel)
    }

    private func transmit(_ m: Method, tid: Data, tries: Int, channel: UInt16) {
        var attrs = Data()
        switch m {
        case .allocate:
            attrs.stunAttr(0x0019, Data([17, 0, 0, 0]))
            attrs.stunAttr(0x000D, Data([0, 0, 0x02, 0x58])) // 600 s
        case .refresh:
            attrs.stunAttr(0x000D, releasing ? Data([0, 0, 0, 0]) : Data([0, 0, 0x02, 0x58]))
        case .channelBind:
            guard let peer = peers.first(where: { $0.channel == channel }) else { // dropped meanwhile
                pending = nil
                next()
                return
            }
            var ch = Data()
            ch.appendBE16(channel)
            ch.append(contentsOf: [0, 0])
            attrs.stunAttr(0x000C, ch)
            attrs.stunAttr(0x0012, Self.xorAddress(peer.ip, peer.port))
        }
        if let realm, let nonce {
            attrs.stunAttr(0x0006, Data(server.username.utf8))
            attrs.stunAttr(0x0014, Data(realm.utf8))
            attrs.stunAttr(0x0015, Data(nonce.utf8))
            var head = Self.header(m.rawValue, length: attrs.count + 24, tid: tid)
            head.append(attrs)
            let mac = HMAC<Insecure.SHA1>.authenticationCode(for: head, using: SymmetricKey(data: key))
            attrs.stunAttr(0x0008, Data(mac))
        }
        var pkt = Self.header(m.rawValue, length: attrs.count, tid: tid)
        pkt.append(attrs)
        connection.send(content: pkt, completion: .idempotent)
        let backoff = 0.5 * pow(2, Double(min(tries - 1, 4)))
        pending = (m, tid, tries, Date().addingTimeInterval(backoff), channel)
    }

    private static func header(_ type: UInt16, length: Int, tid: Data) -> Data {
        var d = Data(capacity: 20 + length)
        d.appendBE16(type)
        d.appendBE16(UInt16(length))
        d.appendBE32(magic)
        d.append(tid)
        return d
    }

    private static func xorAddress(_ ip: [UInt8], _ port: UInt16) -> Data {
        var d = Data([0, 1])
        d.appendBE16(port ^ UInt16(magic >> 16))
        let m = [UInt8(magic >> 24), UInt8((magic >> 16) & 0xff), UInt8((magic >> 8) & 0xff), UInt8(magic & 0xff)]
        for i in 0..<4 { d.append(ip[i] ^ m[i]) }
        return d
    }

    private static func parseXorAddress(_ v: Data) -> String? {
        guard v.count >= 8, v[v.startIndex + 1] == 1 else { return nil }
        let b = [UInt8](v)
        let port = (UInt16(b[2]) << 8 | UInt16(b[3])) ^ UInt16(magic >> 16)
        let m = [UInt8(magic >> 24), UInt8((magic >> 16) & 0xff), UInt8((magic >> 8) & 0xff), UInt8(magic & 0xff)]
        let ip = (0..<4).map { String(b[4 + $0] ^ m[$0]) }.joined(separator: ".")
        return "\(ip):\(port)"
    }

    // MARK: Receive

    private func receive() {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, data.count >= 4 { self.handle([UInt8](data)) }
            if error == nil { self.receive() }
        }
    }

    private func handle(_ b: [UInt8]) {
        if b[0] >= 0x40 && b[0] <= 0x7F {
            let len = Int(UInt16(b[2]) << 8 | UInt16(b[3]))
            if 4 + len <= b.count { onData?(Data(b[4..<(4 + len)])) }
            return
        }
        guard b[0] < 2, b.count >= 20, let p = pending, Data(b[8..<20]) == p.tid else { return }
        let type = UInt16(b[0]) << 8 | UInt16(b[1])
        let method = type & 0x3EEF, cls = type & 0x0110
        guard method == p.method.rawValue else { return }
        var attrs: [UInt16: Data] = [:]
        var i = 20
        while i + 4 <= b.count {
            let t = UInt16(b[i]) << 8 | UInt16(b[i + 1]), l = Int(UInt16(b[i + 2]) << 8 | UInt16(b[i + 3]))
            guard i + 4 + l <= b.count else { break }
            attrs[t] = Data(b[(i + 4)..<(i + 4 + l)])
            i += 4 + l + (4 - l % 4) % 4
        }
        pending = nil
        if cls == 0x0110 {
            let e = attrs[0x0009].map { [UInt8]($0) } ?? []
            let code = e.count >= 4 ? Int(e[2]) * 100 + Int(e[3]) : 0
            if code == 401 || code == 438, let n = attrs[0x0015], authRetries < 3 {
                authRetries += 1
                if let r = attrs[0x0014] { realm = String(decoding: r, as: UTF8.self) }
                nonce = String(decoding: n, as: UTF8.self)
                key = Data(Insecure.MD5.hash(data: Data("\(server.username):\(realm ?? ""):\(server.credential)".utf8)))
                request(p.method, channel: p.channel)
                return
            }
            authRetries = 0
            HedyLog.log("TURN request \(p.method) refused (\(code))")
            if p.method == .allocate { onFailure?("TURN allocation refused (\(code))") }
            if p.method == .channelBind, let i = peers.firstIndex(where: { $0.channel == p.channel }) {
                peers[i].refused = true
                peers[i].bound = false
            }
            next()
            return
        }
        guard cls == 0x0100 else { return }
        authRetries = 0
        switch p.method {
        case .allocate:
            guard let r = attrs[0x0016].flatMap(Self.parseXorAddress) else { return }
            relayed = r
            nextRefresh = Date().addingTimeInterval(240)
            onRelayed?(r)
        case .channelBind:
            guard let i = peers.firstIndex(where: { $0.channel == p.channel }) else { break }
            let first = !bound
            peers[i].bound = true
            if first { onBound?() }
        case .refresh:
            break
        }
        next()
    }
}

private extension Data {
    mutating func stunAttr(_ type: UInt16, _ value: Data) {
        appendBE16(type)
        appendBE16(UInt16(value.count))
        append(value)
        append(contentsOf: [UInt8](repeating: 0, count: (4 - value.count % 4) % 4))
    }
}
