import Foundation

// What the assistant tells the app (protocol §9.3). Members it leaves out are
// empty or nil, members this version does not know are ignored.

/// What the assistant knows about its owner (`ai.me`).
public struct AssistantProfile: Sendable, Equatable {
    public struct Item: Sendable, Hashable, Identifiable {
        public var label: String
        public var value: String
        /// The owner is asked each time before a callee is told.
        public var askFirst: Bool
        public var id: String { label }

        public init(label: String, value: String, askFirst: Bool) {
            self.label = label
            self.value = value
            self.askFirst = askFirst
        }

        init?(_ j: JSON) {
            guard let label = j["label"]?.string else { return nil }
            self.init(label: label, value: j.text("value"), askFirst: j["ask_first"]?.bool ?? false)
        }
    }

    public struct Voice: Sendable, Hashable, Identifiable {
        public enum Gender: String, Sendable { case female = "f", male = "m" }
        public var key: String
        public var about: String
        public var gender: Gender?
        public var id: String { key }

        init?(_ j: JSON) {
            guard let key = j["key"]?.string else { return nil }
            self.key = key
            about = j.text("about")
            gender = Gender(rawValue: j.text("gender"))
        }
    }

    /// Something the assistant has learned from its calls about how to speak.
    public struct Lesson: Sendable, Hashable, Identifiable {
        public var id: String
        public var text: String
        /// It keeps to it. Not yet if it has seen it in one call only.
        public var isUsed: Bool
        /// The owner told it; otherwise it found out by itself.
        public var fromOwner: Bool
        /// Whom it is about; nil if it holds for every call.
        public var callee: String?

        init?(_ j: JSON) {
            guard let id = j["id"]?.string, let text = j["text"]?.string else { return nil }
            self.id = id
            self.text = text
            isUsed = j["used"]?.bool ?? false
            fromOwner = j.text("by") == "owner"
            callee = j.text("callee").isEmpty ? nil : j.text("callee")
        }
    }

    public var name: String
    public var callback: String
    /// The owner's language, by its English name ("Simplified Chinese").
    public var language: String
    /// Key of the chosen voice.
    public var voice: String
    public var items: [Item]
    public var voices: [Voice]
    /// The assistant can place calls: its phone line works.
    public var phoneWorks: Bool
    /// nil if this assistant does not learn from its calls.
    public var lessons: [Lesson]?

    init(_ j: JSON) {
        name = j.text("name")
        callback = j.text("callback")
        language = j.text("language")
        voice = j.text("voice")
        items = j.list("items").compactMap(Item.init)
        voices = j.list("voices").compactMap(Voice.init)
        phoneWorks = j["phone"]?.bool ?? true
        lessons = j["lessons"]?.array?.compactMap(Lesson.init)
    }
}

/// Proposed changes to the profile (`ai.changes`); the owner keeps or discards them.
public struct AssistantChanges: Sendable, Equatable, Identifiable {
    public struct Item: Sendable, Hashable {
        public var label: String
        public var old: String
        public var new: String
        public var askFirst: Bool
    }

    public var id: String
    public var items: [Item]
    /// Labels of items to forget.
    public var forget: [String]
    /// Kinds of things that are never stored.
    public var refused: [String]

    /// There is something to keep. Without it the assistant holds nothing
    /// under this id, so there is nothing to confirm either.
    public var proposesAnything: Bool { !items.isEmpty || !forget.isEmpty }

    init?(_ j: JSON) {
        guard let id = j["id"]?.string else { return nil }
        self.id = id
        items = j.list("items").compactMap { i in
            i["label"]?.string.map { Item(label: $0, old: i.text("old"), new: i.text("new"), askFirst: i["ask_first"]?.bool ?? false) }
        }
        forget = j.texts("forget")
        refused = j.texts("refused")
    }
}

/// One call, from the request to the summary (`ai.job`).
public struct AssistantJob: Sendable, Equatable, Identifiable {
    public enum Phase: String, Sendable { case planning, ready, calling, summing, done, failed }
    public enum Line: String, Sendable { case starting, dialing, ringing, connected, reconnecting, ended, waiting }
    public enum Who: String, Sendable { case person, menu, voicemail, hold, announcement }
    public enum Status: String, Sendable { case done, partly, callback, voicemail, failed }

    /// The plan of the call.
    public struct Brief: Sendable, Equatable {
        public struct OwnerQuestion: Sendable, Hashable {
            public var question: String
            public var why: String
            public var suggestions: [String]
            /// The call would probably fail without an answer.
            public var required: Bool
            /// The answer will be offered for the profile.
            public var lasting: Bool
        }

        public struct LikelyQuestion: Sendable, Hashable {
            public var question: String
            public var answer: String
        }

        public var callee: String
        public var number: String
        /// "owner", "earlier call" or a URL.
        public var numberSource: String
        public var language: String
        public var objective: String
        public var ask: [String]
        public var facts: [String]
        public var limits: [String]
        public var background: [String]
        public var opening: String
        public var ownerQuestions: [OwnerQuestion]
        public var likelyQuestions: [LikelyQuestion]

        init(_ j: JSON) {
            callee = j.text("callee")
            number = j.text("number")
            numberSource = j.text("number_source")
            language = j.text("language")
            objective = j.text("objective")
            ask = j.texts("ask")
            facts = j.texts("facts")
            limits = j.texts("limits")
            background = j.texts("background")
            opening = j.text("opening")
            ownerQuestions = j.list("owner_questions").compactMap { q in
                q["question"]?.string.map {
                    OwnerQuestion(question: $0, why: q.text("why"), suggestions: q.texts("suggestions"),
                                  required: q["required"]?.bool ?? false, lasting: q["lasting"]?.bool ?? false)
                }
            }
            likelyQuestions = j.list("likely_questions").compactMap { q in
                q["question"]?.string.map { LikelyQuestion(question: $0, answer: q.text("answer")) }
            }
        }
    }

    /// An item kept back that this call will probably need.
    public struct Consent: Sendable, Hashable, Identifiable {
        public var label: String
        public var value: String
        public var id: String { label }
    }

    /// A question the callee asked and the assistant cannot answer.
    public struct Question: Sendable, Equatable, Identifiable {
        public var id: Int
        public var question: String
        public var suggestions: [String]
        /// Label of the kept-back item it is about, or empty.
        public var locked: String
        public var until: Date?

        init?(_ j: JSON) {
            guard let id = j.whole("id"), let question = j["question"]?.string else { return nil }
            self.id = id
            self.question = question
            suggestions = j.texts("suggestions")
            locked = j.text("locked")
            until = j.date("until")
        }
    }

    /// The owner is being put through to the callee, or talks with them in
    /// place of the assistant. For that the assistant calls the owner's phone.
    public struct Handover: Sendable, Equatable {
        /// `returning`: the owner is not heard any more, and the assistant is on its way.
        public enum State: String, Sendable { case ringing, talking, returning }
        public var state: State
        /// The caller of that call, as in `call.incoming`.
        public var from: String
        /// The callee asked for it, not the owner.
        public var byCallee: Bool
        /// What the owner could say next, to be read out in this order.
        public var cue: [Cue]

        public struct Cue: Sendable, Hashable {
            /// In the language of the call.
            public var say: String
            /// How it is pronounced. May be empty, like `means`.
            public var read: String
            /// In the owner's language.
            public var means: String
        }

        init?(_ j: JSON) {
            guard let state = State(rawValue: j.text("state")) else { return nil }
            self.state = state
            from = j.text("from")
            byCallee = j.text("by") == "callee"
            cue = j.list("cue").compactMap { c in
                c.text("say").isEmpty ? nil : Cue(say: c.text("say"), read: c.text("read"), means: c.text("means"))
            }
        }
    }

    /// Something done during the call: what the owner sent, or keys pressed.
    public struct Note: Sendable, Hashable {
        public enum Kind: String, Sendable { case answer, steer, say, keys, bye }
        public var kind: Kind
        public var text: String
        public var at: Date
        /// The assistant did it by itself, not the owner.
        public var byAssistant: Bool

        init?(_ j: JSON) {
            guard let kind = Kind(rawValue: j.text("kind")) else { return nil }
            self.kind = kind
            text = j.text("text")
            at = j.date("at") ?? .distantPast
            byAssistant = j.text("by") == "assistant"
        }
    }

    public struct Result: Sendable, Equatable {
        /// Why the call ended: "remote", "no-answer", … (`AssistantEnding`).
        public var reason: String
        public var seconds: TimeInterval
        /// The hang-up was not confirmed: the line may still be open.
        public var unconfirmed: Bool
    }

    public struct Outcome: Sendable, Equatable {
        public var status: Status?
        public var summary: String
        public var answers: [String]
        public var agreed: [String]
        public var followUps: [String]
    }

    /// How the assistant did in the call, for the owner to read.
    public struct Review: Sendable, Equatable {
        public var good: [String]
        public var bad: [String]
        /// Length of the talk.
        public var seconds: TimeInterval
        /// How much of the talking was the assistant's, in percent.
        public var share: Int?
        /// How long it went on after everything was agreed.
        public var after: TimeInterval?

        init?(_ j: JSON) {
            guard j.object != nil else { return nil }
            good = j.texts("good")
            bad = j.texts("bad")
            seconds = j["seconds"]?.double ?? 0
            share = j["share"]?.double.flatMap { (0...100).contains($0) ? Int($0.rounded()) : nil }
            after = j["after"]?.double
        }
    }

    /// The call in the list of all calls (`ai.jobs`).
    public struct Row: Sendable, Equatable, Identifiable {
        public var id: String
        public var at: Date
        public var phase: Phase
        public var callee: String
        public var number: String
        public var request: String
        public var status: Status?
        public var summary: String
        public var rehearsal: Bool
        /// Why the call ended (`AssistantEnding`), or empty.
        public var reason: String

        init?(_ j: JSON) {
            guard let id = j.job, let phase = Phase(rawValue: j.text("phase")) else { return nil }
            self.id = id
            self.phase = phase
            at = j.date("at") ?? .distantPast
            callee = j.text("callee")
            number = j.text("number")
            request = j.text("request")
            status = Status(rawValue: j.text("status"))
            summary = j.text("summary")
            rehearsal = j["rehearsal"]?.bool ?? false
            reason = j.text("reason")
        }

        public init(_ job: AssistantJob) {
            id = job.id
            at = job.at
            phase = job.phase
            callee = job.brief?.callee ?? ""
            number = job.brief?.number ?? ""
            request = job.request
            status = job.outcome?.status
            summary = job.outcome?.summary ?? ""
            rehearsal = job.rehearsal
            reason = job.result?.reason ?? ""
        }
    }

    public var id: String
    public var at: Date
    public var request: String
    public var rehearsal: Bool
    public var phase: Phase
    public var error: String
    public var brief: Brief?
    public var consent: [Consent]
    public var warning: String
    public var line: Line?
    public var who: Who?
    /// When somebody, or a recording, could first be heard.
    public var since: Date?
    /// The number of this call: the assistant calls again until it gets through.
    public var tries: Int
    /// While `line` is waiting: when it calls again, once that is decided, and what stood in the way.
    public var next: Date?
    public var why: String
    /// Nobody was reached: the same call can be placed again.
    public var again: Bool
    public var question: Question?
    public var handover: Handover?
    /// What to call to hear the call; empty while that is not possible.
    public var listen: String
    /// The owner hears both sides, on some device.
    public var listening: Bool
    public var notes: [Note]
    public var result: Result?
    public var outcome: Outcome?
    /// Comes some time after the outcome, if at all.
    public var review: Review?

    init?(_ j: JSON) {
        guard let id = j.job, let phase = Phase(rawValue: j.text("phase")) else { return nil }
        self.id = id
        self.phase = phase
        at = j.date("at") ?? .distantPast
        request = j.text("request")
        rehearsal = j["rehearsal"]?.bool ?? false
        error = j.text("error")
        brief = j["brief"].flatMap { $0.object == nil ? nil : Brief($0) }
        consent = j.list("consent").compactMap { c in c["label"]?.string.map { Consent(label: $0, value: c.text("value")) } }
        warning = j.text("warning")
        line = Line(rawValue: j.text("line"))
        who = Who(rawValue: j.text("who"))
        since = j.date("since")
        tries = j.whole("tries") ?? 1
        next = j.date("next")
        why = j.text("why")
        again = j["again"]?.bool ?? false
        question = j["question"].flatMap(Question.init)
        handover = j["handover"].flatMap(Handover.init)
        listen = j.text("listen")
        listening = j["listening"]?.bool ?? false
        notes = j.list("notes").compactMap(Note.init)
        result = j["result"].flatMap { r in
            r["reason"]?.string.map { Result(reason: $0, seconds: r["seconds"]?.double ?? 0, unconfirmed: r["unconfirmed"]?.bool ?? false) }
        }
        outcome = j["outcome"].flatMap { o in
            guard o.object != nil else { return nil }
            return Outcome(status: Status(rawValue: o.text("status")), summary: o.text("summary"), answers: o.texts("answers"),
                           agreed: o.texts("agreed"), followUps: o.texts("follow_ups"))
        }
        review = j["review"].flatMap(Review.init)
    }
}

/// A message from the assistant, or from the gateway about it.
public enum AssistantMessage: Sendable, Equatable {
    case profile(AssistantProfile)
    case jobs([AssistantJob.Row])
    case job(AssistantJob)
    case lines(job: String, [AssistantTranscript.Line])
    case partial(job: String, side: AssistantTranscript.Side, text: String)
    case changes(AssistantChanges)
    case sample(voice: String, audio: Data?, error: String)
    case offline
    /// The message sent with this `ref` has been taken up.
    case ok(ref: String)
    /// `ref`: of the message that it answers, if it answers one.
    case error(job: String?, ref: String?, message: String)

    /// nil for a message this version does not know or cannot use.
    public init?(_ j: JSON) {
        switch j["t"]?.string {
        case "ai.me":
            self = .profile(AssistantProfile(j))
        case "ai.jobs":
            self = .jobs(j.list("items").compactMap(AssistantJob.Row.init))
        case "ai.job":
            guard let job = AssistantJob(j) else { return nil }
            self = .job(job)
        case "ai.lines":
            guard let job = j.job else { return nil }
            self = .lines(job: job, j.list("items").compactMap(AssistantTranscript.Line.init))
        case "ai.partial":
            guard let job = j.job, let side = AssistantTranscript.Side(rawValue: j.text("side")) else { return nil }
            self = .partial(job: job, side: side, text: j.text("text"))
        case "ai.changes":
            guard let changes = AssistantChanges(j) else { return nil }
            self = .changes(changes)
        case "ai.sample":
            guard let voice = j["voice"]?.string else { return nil }
            self = .sample(voice: voice, audio: j["data"]?.string.flatMap(Data.init(base64URL:)), error: j.text("error"))
        case "ai.offline":
            self = .offline
        case "ai.ok":
            self = .ok(ref: j.text("ref"))
        case "ai.error":
            self = .error(job: j.job, ref: j["ref"]?.string, message: j.text("message"))
        default:
            return nil
        }
    }
}

extension AssistantJob {
    /// An id for a new call. Lower case: ids are compared as strings, and the
    /// assistant writes UUIDs that way.
    public static func newID() -> String { UUID().uuidString.lowercased() }
}

/// What the owner tells the assistant about how it speaks (protocol §9.2).
public enum AssistantRequest {
    /// What they think of how it spoke in this finished call.
    public static func feedback(job: String, _ text: String) -> JSON { ["t": "ai.feedback", "job": .string(job), "text": .string(text)] }
    /// It is to forget this lesson for good.
    public static func unlearn(_ id: String) -> JSON { ["t": "ai.unlearn", "id": .string(id)] }
}

// MARK: - Reading members

extension JSON {
    /// The `job` member as the app keeps it (see `AssistantJob.newID`).
    var job: String? { self["job"]?.string?.lowercased() }

    func text(_ key: String) -> String { self[key]?.string ?? "" }
    func list(_ key: String) -> [JSON] { self[key]?.array ?? [] }
    /// Without repetitions: the texts are also what tells the rows of a list apart.
    func texts(_ key: String) -> [String] {
        var seen: Set<String> = []
        return list(key).compactMap(\.string).filter { seen.insert($0).inserted }
    }
    func whole(_ key: String) -> Int? { self[key]?.double.flatMap { Int(exactly: $0) } }
    func date(_ key: String) -> Date? { self[key]?.double.map { Date(timeIntervalSince1970: $0) } }
}
