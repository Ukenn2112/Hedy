import Foundation

/// Who is at the other end, as the line names them. Mostly a number, but a
/// company's SMS may come from a name (`LINE`), and a caller who hides their
/// number, or calls from a public telephone, comes as `unknown` or `anonymous`.
public enum PeerID: Hashable, Sendable {
    /// Can be called and written to.
    case number(String)
    /// A sender's name; there is no way to answer it.
    case name(String)
    /// Not told. Two of these need not be the same person.
    case withheld

    public init(_ raw: String) {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty || Self.withheldWords.contains(s.lowercased()) {
            self = .withheld
        } else if !s.contains(where: \.isLetter), s.contains(where: { $0.isNumber || $0 == "*" || $0 == "#" }) {
            self = .number(s)
        } else {
            self = .name(s)
        }
    }

    /// What the gateway, the PBX and the line write in place of a number.
    private static let withheldWords: Set<String> = ["unknown", "anonymous", "unavailable", "restricted", "private"]

    public var isNumber: Bool { if case .number = self { true } else { false } }

    /// Identity for grouping: of a number the last nine digits, so the national
    /// (`090…`) and international (`+8190…`) forms agree, as in `ContactNames`
    /// (short codes compare whole); of a name the name.
    public var key: String {
        switch self {
        case .number(let n):
            let digits = n.filter(\.isNumber)
            return digits.isEmpty ? n : digits.count > 9 ? String(digits.suffix(9)) : digits
        case .name(let n): return n.lowercased()
        case .withheld: return "withheld"
        }
    }
}
