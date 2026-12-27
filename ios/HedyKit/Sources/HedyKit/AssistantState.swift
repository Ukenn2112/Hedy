import Foundation

/// Everything the app shows of the assistant except the transcripts, built up
/// from its messages.
public struct AssistantState: Sendable, Equatable {
    public private(set) var profile: AssistantProfile?
    /// All calls, newest first; nil until the assistant has sent them.
    public private(set) var rows: [AssistantJob.Row]?
    /// The calls the assistant has sent whole.
    public private(set) var jobs: [String: AssistantJob] = [:]
    /// Proposed changes to the profile that wait for the owner, oldest first.
    public private(set) var changes: [AssistantChanges] = []

    public init() {}

    public mutating func apply(_ m: AssistantMessage) {
        switch m {
        case .profile(let p):
            profile = p
        case .jobs(let items):
            rows = items
            // A call that went on while the app was away: what the app has of
            // it is out of date, and only `ai.open` brings the rest.
            for row in items where jobs[row.id].map({ $0.phase != row.phase }) ?? false { jobs[row.id] = nil }
            // The list has every call that is being worked on, so one that is
            // missing was deleted meanwhile.
            let listed = Set(items.map(\.id))
            jobs = jobs.filter { id, job in listed.contains(id) || [.ready, .done, .failed].contains(job.phase) }
        case .job(let job):
            jobs[job.id] = job
            refreshRow(job)
        case .changes(let c):
            if let i = changes.firstIndex(where: { $0.id == c.id }) {
                changes[i] = c
            } else {
                changes.append(c)
            }
        default:
            break
        }
    }

    /// `ai.jobs` may come later than the job itself, or not at all.
    private mutating func refreshRow(_ job: AssistantJob) {
        guard var rows else { return }
        let row = AssistantJob.Row(job)
        if let i = rows.firstIndex(where: { $0.id == job.id }) {
            rows[i] = row
        } else {
            rows.insert(row, at: rows.firstIndex { $0.at <= row.at } ?? rows.endIndex)
        }
        self.rows = rows
    }

    /// The call in progress.
    public var live: AssistantJob? { jobs.values.first { $0.phase == .calling } }

    /// The owner decided about the changes.
    public mutating func settle(_ changes: AssistantChanges.ID) {
        self.changes.removeAll { $0.id == changes }
    }

    /// The owner deleted the call.
    public mutating func remove(_ job: AssistantJob.ID) {
        jobs[job] = nil
        rows?.removeAll { $0.id == job }
    }
}

extension AssistantJob {
    /// The call can be placed, and its plan changed: it is prepared, or it is
    /// over without anybody having been talked to, i.e. it was a rehearsal or
    /// nobody was reached.
    public func canBePlaced(after transcript: AssistantTranscript) -> Bool {
        guard brief != nil else { return false }
        return phase == .ready || (phase == .done && (rehearsal || again || (outcome == nil && transcript.lines.isEmpty)))
    }

    /// The owner can say how the assistant did: it has talked with somebody, and not in a rehearsal.
    public func canBeJudged(after transcript: AssistantTranscript) -> Bool {
        guard phase == .done, !rehearsal else { return false }
        return review != nil || Set(transcript.lines.map(\.side)).isSuperset(of: [.callee, .assistant])
    }
}
