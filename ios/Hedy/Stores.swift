import Foundation
import HedyKit

/// Pairing storage (shared with the notification extension).
enum PairingStore {
    static func load() -> Pairing? {
        // Keychain items outlive the app; UserDefaults do not. A fresh install
        // starts unpaired, so deleting Hedy really unpairs it.
        if !UserDefaults.standard.bool(forKey: "installed") {
            SharedPairing.delete()
            UserDefaults.standard.set(true, forKey: "installed")
            return nil
        }
        return SharedPairing.load()
    }

    static func save(_ p: Pairing) { SharedPairing.save(p) }
    static func delete() { SharedPairing.delete() }
}

/// A message in a conversation, incoming (from the gateway store) or sent from this phone.
struct StoredMessage: Codable, Identifiable, Hashable {
    enum Status: String, Codable { case received, sending, sent, failed }
    var id: String
    var peer: String
    var body: String
    var date: Date
    var outgoing: Bool
    var status: Status
    var error: String?
    var read: Bool
}

struct RecentCall: Codable, Identifiable, Hashable {
    enum Outcome: String, Codable { case answered, missed, declined, failed, cancelled }
    var id: UUID
    var peer: String
    var outgoing: Bool
    var date: Date
    var duration: TimeInterval
    var outcome: Outcome
    /// SIP status the network failed an outgoing call with (486, 480, …), as
    /// it reached the app through the gateway; nil when it connected or never
    /// reached the network.
    var code: Int? = nil
}

/// Small JSON files in Application Support.
struct FileStore<Value: Codable> {
    let url: URL
    init(_ name: String) {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent(name)
    }

    func load() -> Value? { (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Value.self, from: $0) } }

    func save(_ v: Value) {
        guard let d = try? JSONEncoder().encode(v) else { return }
        try? d.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

extension String {
    /// Digits and a leading +, for comparing numbers.
    var phoneKey: String {
        var out = ""
        for (i, c) in enumerated() where c.isNumber || (c == "+" && i == 0) { out.append(c) }
        return out
    }

    /// Identity of a number for grouping: the last nine digits, so the national
    /// (`090…`) and international (`+8190…`) forms of one number agree, as in
    /// `ContactNames`. Short codes compare whole.
    var peerKey: String {
        let digits = filter(\.isNumber)
        return digits.count > 9 ? String(digits.suffix(9)) : String(digits)
    }
}
