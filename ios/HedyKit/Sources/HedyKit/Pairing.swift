import Foundation

/// One paired gateway, as handed over by the `hedy://pair` URI (protocol §1).
public struct Pairing: Codable, Hashable, Sendable {
    public struct HostPort: Codable, Hashable, Sendable, CustomStringConvertible {
        public var host: String
        public var port: UInt16
        public init(host: String, port: UInt16) { self.host = host; self.port = port }

        /// Parses `host:port`, `[v6]:port`.
        public init?(_ string: String) {
            if string.hasPrefix("["), let close = string.firstIndex(of: "]") {
                host = String(string[string.index(after: string.startIndex)..<close])
                let rest = string[string.index(after: close)...]
                guard rest.hasPrefix(":"), let p = UInt16(rest.dropFirst()) else { return nil }
                port = p
            } else {
                guard let colon = string.lastIndex(of: ":"), let p = UInt16(string[string.index(after: colon)...]) else { return nil }
                host = String(string[..<colon])
                port = p
            }
            if host.isEmpty { return nil }
        }

        public var description: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }
    }

    public var gatewayID: Data
    public var gatewayName: String
    public var deviceID: Data
    public var psk: Data
    public var direct: [HostPort]
    public var relay: URL?

    public init(gatewayID: Data, gatewayName: String, deviceID: Data, psk: Data, direct: [HostPort], relay: URL?) {
        self.gatewayID = gatewayID
        self.gatewayName = gatewayName
        self.deviceID = deviceID
        self.psk = psk
        self.direct = direct
        self.relay = relay
    }

    public enum ParseError: Error, Equatable {
        case notAPairingLink, unsupportedVersion, missing(String), invalid(String)
    }

    public init(uri: String) throws {
        guard let c = URLComponents(string: uri.trimmingCharacters(in: .whitespacesAndNewlines)),
              c.scheme == "hedy", c.host == "pair" || c.path == "pair" || c.path == "//pair" else {
            throw ParseError.notAPairingLink
        }
        let items = c.queryItems ?? []
        func one(_ name: String) throws -> String {
            guard let v = items.first(where: { $0.name == name })?.value, !v.isEmpty else { throw ParseError.missing(name) }
            return v
        }
        guard try one("v") == "1" else { throw ParseError.unsupportedVersion }
        guard let gw = Data(base64URL: try one("gw")), gw.count == 16 else { throw ParseError.invalid("gw") }
        guard let dev = Data(base64URL: try one("device")), dev.count == 16 else { throw ParseError.invalid("device") }
        guard let psk = Data(base64URL: try one("psk")), psk.count == 32 else { throw ParseError.invalid("psk") }
        let direct = items.filter { $0.name == "direct" }.compactMap { $0.value.flatMap(HostPort.init) }
        var relay: URL?
        if let r = items.first(where: { $0.name == "relay" })?.value, !r.isEmpty {
            guard let u = URL(string: r), u.scheme == "https" else { throw ParseError.invalid("relay") }
            relay = u
        }
        if direct.isEmpty && relay == nil { throw ParseError.missing("direct") }
        let name = items.first(where: { $0.name == "name" })?.value ?? "Gateway"
        self.init(gatewayID: gw, gatewayName: name, deviceID: dev, psk: psk, direct: direct, relay: relay)
    }
}
