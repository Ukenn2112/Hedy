import Foundation

/// Long messages of the assistant travel in parts (`ai.part`, protocol §9.1).
/// Collects the parts of the messages under way, which may arrive interleaved,
/// and cuts up what the app sends.
public struct AssistantParts: Sendable {
    /// A message longer than this goes in parts.
    static let longest = 12_000
    /// Bytes of the message in one part: with base64 and the rest of the frame
    /// it stays below `longest`.
    static let piece = 8_000
    /// Messages under way at once, and parts of one, beyond which something is
    /// wrong at the other end; the oldest message is given up.
    static let mostMessages = 8
    static let mostParts = 4_000

    private struct Pile {
        var of: Int
        var parts: [Int: Data] = [:]
    }

    private var piles: [String: Pile] = [:]
    /// Ids in the order their first part came.
    private var order: [String] = []

    public init() {}

    /// Takes a part; returns the message once all its parts are there.
    public mutating func add(_ part: JSON) -> JSON? {
        guard let id = part["id"]?.string, let n = part.whole("n"), let of = part.whole("of"),
              (1...Self.mostParts).contains(of), (0..<of).contains(n),
              let data = part["data"]?.string.flatMap(Data.init(base64URL:)) else { return nil }
        if piles[id]?.of != of { // a new message, or one that starts over
            drop(id)
            piles[id] = Pile(of: of)
            order.append(id)
            if order.count > Self.mostMessages { drop(order[0]) }
        }
        piles[id]?.parts[n] = data
        guard let pile = piles[id], pile.parts.count == of else { return nil }
        drop(id)
        return JSON.decode((0..<of).reduce(into: Data()) { $0.append(pile.parts[$1] ?? Data()) })
    }

    private mutating func drop(_ id: String) {
        piles[id] = nil
        order.removeAll { $0 == id }
    }

    /// The message as it is sent: itself, or its parts in order.
    public static func split(_ message: JSON) -> [JSON] {
        let whole = message.encoded()
        guard whole.count > longest else { return [message] }
        let id = UUID().uuidString
        let of = (whole.count + piece - 1) / piece
        return (0..<of).map { n in
            let part = whole[(n * piece)..<min((n + 1) * piece, whole.count)]
            return ["t": "ai.part", "id": .string(id), "n": .number(Double(n)), "of": .number(Double(of)), "data": .string(part.base64URL)]
        }
    }
}
