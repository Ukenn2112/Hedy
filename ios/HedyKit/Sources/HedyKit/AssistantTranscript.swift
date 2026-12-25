import Foundation

/// What has been said in one call, and what is being said right now.
public struct AssistantTranscript: Sendable, Equatable {
    /// `owner`: said in person, after taking the call over.
    public enum Side: String, Sendable { case callee, assistant, owner }

    public struct Line: Sendable, Equatable, Identifiable {
        public var id: Int
        public var side: Side
        public var text: String
        /// Empty until it is ready.
        public var translation: String
        /// Seconds since the callee answered.
        public var at: TimeInterval

        init?(_ j: JSON) {
            guard let id = j.whole("id"), let side = Side(rawValue: j.text("side")) else { return nil }
            self.id = id
            self.side = side
            text = j.text("text")
            translation = j.text("translation")
            at = j["at"]?.double ?? 0
        }
    }

    /// A line of the call, or something done during it.
    public enum Entry: Sendable, Equatable, Identifiable {
        case line(Line)
        case note(Int, AssistantJob.Note)

        public var id: String {
            switch self {
            case .line(let l): "line-\(l.id)"
            case .note(let n, _): "note-\(n)"
            }
        }
    }

    /// In the order they were spoken.
    public private(set) var lines: [Line] = []
    private var partials: [Side: String] = [:]

    public init() {}

    /// What this side is saying right now, or nil.
    public func partial(_ side: Side) -> String? { partials[side] }

    /// Adds new lines and replaces known ones (their translation was added).
    mutating func merge(_ items: [Line]) {
        for line in items {
            if let i = lines.lastIndex(where: { $0.id == line.id }) {
                lines[i] = line
            } else {
                let i = lines.lastIndex { $0.id < line.id }.map { $0 + 1 } ?? 0
                lines.insert(line, at: i)
                // Only a new line ends what its side was saying: a translation
                // arrives while the same side already says the next thing.
                partials[line.side] = nil
            }
        }
    }

    mutating func say(_ side: Side, _ text: String) {
        partials[side] = text.isEmpty ? nil : text
    }

    mutating func endPartials() { partials = [:] }

    /// The lines with the notes where they were made.
    public func entries(notes: [AssistantJob.Note], since: Date?) -> [Entry] {
        let sent = notes.enumerated().map { (offset: $0.offset, note: $0.element, at: since.map($0.element.at.timeIntervalSince) ?? -1) }
        var out: [Entry] = [], next = sent.startIndex
        for line in lines {
            while next < sent.endIndex, sent[next].at < line.at {
                out.append(.note(sent[next].offset, sent[next].note))
                next += 1
            }
            out.append(.line(line))
        }
        return out + sent[next...].map { .note($0.offset, $0.note) }
    }
}

/// The transcripts of all calls the app has seen. Apart from `AssistantState`
/// because it changes several times a second while somebody speaks.
public struct AssistantTranscripts: Sendable, Equatable {
    private var byJob: [String: AssistantTranscript] = [:]
    private var phases: [String: AssistantJob.Phase] = [:]
    /// When the call that the lines are from was answered.
    private var answered: [String: Date] = [:]

    public init() {}

    public subscript(job: String) -> AssistantTranscript { byJob[job] ?? AssistantTranscript() }

    public mutating func apply(_ m: AssistantMessage) {
        switch m {
        case .lines(let job, let items):
            byJob[job, default: .init()].merge(items)
        case .partial(let job, let side, let text):
            byJob[job, default: .init()].say(side, text)
        case .job(let job):
            let since = answered[job.id]
            if let now = job.since { answered[job.id] = now }
            if phases[job.id] == .done && job.phase != .done || since != nil && job.since != nil && since != job.since {
                byJob[job.id] = nil // used again: its lines count from the start
            } else if job.phase != .calling {
                byJob[job.id]?.endPartials()
            }
            phases[job.id] = job.phase
        default:
            break
        }
    }
}
