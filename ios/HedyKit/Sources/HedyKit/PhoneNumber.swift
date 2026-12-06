import Foundation

/// A phone number as the line and the user write it: national (`070 1234 5678`),
/// international (`+81 70-1234-5678`, `010 81 …`) or a short code (`110`, `#31#`).
///
/// Like a phone, Hedy keeps one identity per number and writes it the way the
/// country of the line does (libphonenumber's rules): numbers of the home
/// country national, with the trunk prefix and grouped as the numbering plan
/// assigns them; other countries' numbers with their country code. Calls to
/// the home country are dialled nationally, abroad with `+`.
public struct PhoneNumber: Hashable, Sendable {
    /// `+` and digits for a full number, else the short code as given.
    public let canonical: String
    /// Country code of a full number ("81"), nil for short codes.
    public let countryCode: String?

    /// `home` is the country code of the line ("81").
    public init(_ raw: String, home: String) {
        let kept = raw.filter { $0.isNumber || $0 == "+" || $0 == "*" || $0 == "#" }
        let digits = kept.filter(\.isNumber)
        func full(_ international: Substring) -> (String, String)? {
            guard (4...15).contains(international.count) else { return nil }
            let cc = Self.countryCode(international)
            var n = international.dropFirst(cc.count)
            // "+81 0…": the trunk 0 written after the country code (Hedy used to
            // show numbers so) is not part of the number; Italy's 0 is.
            if n.hasPrefix("0") && cc != "39" { n = n.dropFirst() }
            return ("+" + cc + n, cc)
        }
        var result: (String, String)?
        if kept.contains("*") || kept.contains("#") {
            result = nil
        } else if kept.hasPrefix("+") {
            result = full(Substring(digits))
        } else if let prefix = Self.internationalPrefix(home), digits.hasPrefix(prefix), digits.count > prefix.count + 4 {
            result = full(digits.dropFirst(prefix.count))
        } else if home == "1", digits.count == 10, !digits.hasPrefix("0"), !digits.hasPrefix("1") {
            result = ("+1" + digits, "1")
        } else if home == "1", digits.count == 11, digits.hasPrefix("1") {
            result = ("+" + digits, "1")
        } else if home != "1", digits.hasPrefix("0"), !digits.hasPrefix("00"), digits.count >= 9 {
            result = ("+" + home + digits.dropFirst(), home)
        }
        canonical = result?.0 ?? kept
        countryCode = result?.1
    }

    /// National significant number (no country code, no trunk prefix).
    public var nationalNumber: Substring? {
        guard let cc = countryCode else { return nil }
        return canonical.dropFirst(1 + cc.count)
    }

    /// What to dial: home numbers nationally (`07012345678`), others with `+`.
    public func dialString(home: String) -> String {
        guard let cc = countryCode, let n = nationalNumber else { return canonical }
        if cc == home { return Self.trunkPrefix(cc) + n }
        return canonical
    }

    /// How to show it: `070 1234 5678` at home, `(+1) 212 555 0100` abroad.
    public func display(home: String) -> String {
        guard let cc = countryCode, let n = nationalNumber else { return canonical }
        if cc == home { return Self.national(cc, n) }
        return "(+\(cc)) " + Self.national(cc, n, trunk: false)
    }

    /// For the system's call history and the call screen: what `display` shows
    /// at home, E.164 abroad (the system writes that one itself).
    public func systemHandle(home: String) -> String {
        guard let cc = countryCode else { return canonical }
        return cc == home ? display(home: home) : canonical
    }

    /// Country code of the line: from its own number when known, else from the
    /// iPhone's region (Hedy's lines are Japanese, so 81 when neither says).
    public static func home(line: String?) -> String {
        if let l = line, l.hasPrefix("+"), l.count > 4 { return countryCode(Substring(l.filter(\.isNumber))) }
        let regions = ["JP": "81", "US": "1", "CA": "1", "CN": "86", "KR": "82", "TW": "886", "HK": "852",
                       "GB": "44", "DE": "49", "FR": "33", "SG": "65", "AU": "61"]
        return Locale.current.region.flatMap { regions[$0.identifier] } ?? "81"
    }

    // MARK: Numbering plans

    /// North America dials and writes national numbers without one; most others with 0.
    static func trunkPrefix(_ cc: String) -> String { cc == "1" ? "" : "0" }

    static func internationalPrefix(_ home: String) -> String? {
        switch home {
        case "81": "010"
        case "1": "011"
        default: "00"
        }
    }

    /// Groups the national number: Japan by libphonenumber's formats, North
    /// America 3-3-4, China mobile 3-4-4, else as one block.
    static func national(_ cc: String, _ n: Substring, trunk: Bool = true) -> String {
        let t = trunk ? trunkPrefix(cc) : ""
        switch cc {
        case "81": return japan(String(n), trunk: trunk)
        case "1" where n.count == 10: return group(n, [3, 3, 4])
        case "86" where n.count == 11: return group(n, [3, 4, 4]) // mobiles: no trunk prefix
        default: return t + n
        }
    }

    static func group(_ s: Substring, _ sizes: [Int]) -> String {
        var out: [Substring] = [], rest = s
        for n in sizes where !rest.isEmpty {
            out.append(rest.prefix(n))
            rest = rest.dropFirst(n)
        }
        if !rest.isEmpty { out.append(rest) }
        return out.joined(separator: " ")
    }

    /// `n` is the national significant number (no trunk 0). The first format
    /// whose leading digits and whole pattern match wins, as in libphonenumber:
    /// mobile and IP phones 3-4-4 (`070 1234 5678`), Tokyo and Osaka 2-4-4
    /// (`03 1234 5678`), other areas by the length of their area code
    /// (`045 123 4567`, `0466 12 3456`, `01267 1 2345`), `0120 123 456`.
    static func japan(_ n: String, trunk: Bool = true) -> String {
        let range = NSRange(n.startIndex..., in: n)
        let t = trunk ? "0" : ""
        for format in japanRegexes where format.leading.firstMatch(in: n, options: .anchored, range: range) != nil {
            guard let m = format.pattern.firstMatch(in: n, range: range) else { continue }
            let parts = (1..<m.numberOfRanges).compactMap { Range(m.range(at: $0), in: n).map { String(n[$0]) } }
            return t + parts.joined(separator: " ")
        }
        return t + n
    }

    /// Japanese national formats, generated from libphonenumber's metadata
    /// (`PhoneNumberMetadata.xml`, territory JP).
    static let japanFormats: [(leading: String, pattern: String)] = [
        (#"^(?:(?:12|57|99)0)"#, #"^(\d{3})(\d{3})(\d{3})$"#),
        (#"^(?:1(?:267|3(?:7[247]|9[278])|466|5(?:47|58|64)|6(?:3[245]|48|5[4-68]))|499[2468]|5(?:769|979[2-69])|7468|8(?:3(?:8[7-9]|96[2457-9])|477|51[2-9])|9(?:802|9(?:1[23]|69))|1(?:45|58)[67])"#, #"^(\d{4})(\d)(\d{4})$"#),
        (#"^(?:60)"#, #"^(\d{2})(\d{3})(\d{4})$"#),
        (#"^(?:3|4(?:2(?:0|9[02-69])|7(?:0[019]|1))|6[1-9])"#, #"^(\d)(\d{4})(\d{4})$"#),
        (#"^(?:1(?:1|5(?:4[018]|5[017])|77|88|9[69])|2(?:2[127]|3[0-269]|4[59]|5(?:[1-3]|5[0-69]|9(?:17|99))|6(?:2|4[016-9])|7(?:[1-35]|8[0189])|8(?:[16]|3[0134]|9[0-5])|9(?:[028]|17))|4(?:2(?:[13-79]|8[014-6])|3[0-57]|[45]|6[248]|7[2-47]|9[29])|5(?:2|3(?:[045]|9(?:[0-58]|6[4-9]|7[0-35689]))|4[0-369]|5[29]|8[02389]|9[0-3])|7(?:2[02-46-9]|34|[58]|6[0249]|7[57]|9(?:[23]|4[0-59]|5[01569]|6[0167]))|8(?:2(?:[1258]|4[0-39]|9[0169])|3(?:[29]|60|7(?:[017-9]|6[6-8]))|49|51|6(?:[0-24]|36[2-57-9]|5(?:[0-389]|5[23])|6(?:[01]|9[178])|7(?:2[2-468]|3[78])|9[0145])|7[0-468]|8[68])|9(?:4[15]|5[138]|7[156]|8[189]|9(?:[1289]|3(?:31|4[357])|4[0178]))|(?:8294|96)[1-3]|2(?:57|93)[015-9]|(?:223|8699)[014-9]|(?:25[0468]|422|838)[01]|(?:48|8292|9[23])[1-9]|(?:47[59]|59[89]|8(?:68|9))[019])"#, #"^(\d{2})(\d{3})(\d{4})$"#),
        (#"^(?:[14]|[289][2-9]|5[3-9]|7[2-4679])"#, #"^(\d{3})(\d{2})(\d{4})$"#),
        (#"^(?:800)"#, #"^(\d{3})(\d{3})(\d{4})$"#),
        (#"^(?:[25-9])"#, #"^(\d{2})(\d{4})(\d{4})$"#),
    ]
    nonisolated(unsafe) private static let japanRegexes = japanFormats.map {
        (leading: try! NSRegularExpression(pattern: $0.leading), pattern: try! NSRegularExpression(pattern: $0.pattern))
    }

    /// E.164 country codes are prefix-free: 1 and 7, the two-digit codes below,
    /// otherwise three digits.
    private static let twoDigitCodes: Set<String> = [
        "20", "27", "30", "31", "32", "33", "34", "36", "39", "40", "41", "43", "44", "45", "46", "47", "48", "49",
        "51", "52", "53", "54", "55", "56", "57", "58", "60", "61", "62", "63", "64", "65", "66",
        "81", "82", "84", "86", "90", "91", "92", "93", "94", "95", "98",
    ]
    public static func countryCode(_ digits: Substring) -> String {
        if digits.hasPrefix("1") || digits.hasPrefix("7") { return String(digits.prefix(1)) }
        if twoDigitCodes.contains(String(digits.prefix(2))) { return String(digits.prefix(2)) }
        return String(digits.prefix(3))
    }
}
