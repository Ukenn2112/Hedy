import Foundation

/// A push from the assistant (protocol §7 and §9.1): a question during a call,
/// or a finished call.
public struct AssistantPush: Sendable, Equatable {
    public var job: String
    public var title: String
    /// The question, the summary, or for a call without one the reason it ended.
    public var body: String
    /// The question to answer with `ai.reply`; nil for a finished call.
    public var question: Int?
    public var isQuestion: Bool

    public init?(_ j: JSON) {
        guard j["t"]?.string == "ai", let id = j["id"]?.string else { return nil }
        job = id.lowercased()
        title = j.text("title")
        body = j.text("body")
        isQuestion = j.text("kind") == "question"
        question = isQuestion ? j.whole("question") : nil
    }

    /// Opens the `h` box of a notification.
    public init?(userInfo: [AnyHashable: Any], pairing: Pairing) {
        guard let h = userInfo["h"] as? String, let box = Data(base64URL: h),
              let plain = try? PushBox.open(box, psk: pairing.psk, deviceID: pairing.deviceID),
              let j = JSON.decode(plain) else { return nil }
        self.init(j)
    }
}

/// Why a call of the assistant ended: the code in `result.reason`, which a
/// push also carries as its body when the call has no summary.
public enum AssistantEnding: String, Sendable, CaseIterable {
    case remote, finished, owner, busy, closed, rejected, unreachable, cancelled, voicemail, silence, interrupted, failed
    case noAnswer = "no-answer"
    case timeLimit = "time-limit"
    case modelLost = "model-lost"
    case modelUnavailable = "model unavailable"
    /// Only in a push, whatever the reason was: the line may still be open.
    case unconfirmed
    /// A code this version does not know.
    case other = ""

    /// Some codes carry details: "failed: …", "failed (…)".
    private static let code = #/(model unavailable|[a-z][a-z-]*)(?:: *(.*)| *\((.*)\))?/#.dotMatchesNewlines()

    public init(reason: String) {
        let code = reason.wholeMatch(of: Self.code)?.output.1
        self = code.flatMap { Self(rawValue: String($0)) } ?? .other
    }

    /// The details after the code, in English, or nil.
    public static func details(_ reason: String) -> String? {
        guard let m = reason.wholeMatch(of: code)?.output, let d = m.2 ?? m.3, !d.isEmpty else { return nil }
        return String(d)
    }

    /// Whether the body of a push is a code rather than a summary, which is a
    /// sentence or more in the owner's language.
    public static func isCode(_ body: String) -> Bool { body.isEmpty || body.wholeMatch(of: code) != nil }
}
