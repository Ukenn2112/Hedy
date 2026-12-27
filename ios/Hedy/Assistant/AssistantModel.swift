import Foundation
import HedyKit
import Observation
import UIKit
import UserNotifications

/// The assistant that places calls for the owner (protocol §9): what it has
/// sent, and what the owner asks of it. It keeps all the state itself; the app
/// asks for it again after each connection and stores nothing.
@MainActor
@Observable
final class AssistantModel {
    /// Something asked for that the assistant has not reacted to yet.
    enum Request: Hashable {
        case prepare(String), answers(String), dial(String), reply(String, Int), hangUp(String), takeOver(String), giveBack(String), feedback(String), learn, sample(String)
        case other(UUID)

        /// How long it may take. Working out what to remember takes a model;
        /// to end a call the app also tries again after a reconnect.
        var patience: Duration {
            switch self {
            case .learn: .seconds(60)
            case .feedback: .seconds(90) // it may look at the whole call first
            case .hangUp: .seconds(40)
            default: .seconds(15)
            }
        }

        /// It takes longer than for the assistant to take the message up.
        var hasResult: Bool {
            switch self {
            case .learn, .sample: true
            default: false
            }
        }
    }

    private(set) var state = AssistantState()
    private(set) var transcripts = AssistantTranscripts()
    /// This gateway has an assistant, even if it is offline right now.
    private(set) var known = UserDefaults.standard.bool(forKey: knownKey)
    /// The assistant is connected to the gateway; nil until the gateway said so.
    private(set) var online: Bool?
    /// Counts the times the assistant was asked for its state: what a screen
    /// needs beyond that (`open`) it asks for again when this changes.
    private(set) var syncs = 0
    /// What went wrong, for the owner to read, until they dismiss it or try
    /// something else.
    private(set) var failure: String?
    /// What the assistant has not reacted to, with the `ref` of the message.
    private(set) var waiting: [Request: String] = [:]
    /// The calls about which the assistant has taken up what the owner thinks, with the `ref` of that.
    private(set) var judged: [String: String] = [:]
    /// Samples of the voices by key.
    private(set) var samples: [String: Data] = [:]
    /// The call whose screen is open.
    @ObservationIgnored var shownJob: String? { didSet { clearNotifications() } }

    @ObservationIgnored private unowned let model: AppModel
    /// The last message under way; the next one waits for it, so that they
    /// arrive in the order of the taps.
    @ObservationIgnored private var last: Task<Void, Never>?
    /// When the owner last asked on this device to take a call over.
    @ObservationIgnored private var tookOver: (job: String, at: ContinuousClock.Instant)?
    /// The owner wants to hear the assistant's calls: once asked for, also the next ones they place on this device.
    private(set) var listens = UserDefaults.standard.bool(forKey: listensKey) { didSet { UserDefaults.standard.set(listens, forKey: Self.listensKey) } }
    /// The call the owner has asked to hear, by that or by a tap. No other one makes this device speak up by itself.
    @ObservationIgnored private var wanted: String?
    /// The call this device does not listen to for a while, to be free for others.
    private(set) var paused: String?
    /// The call this device has just stopped listening to, until the assistant has noticed.
    private(set) var leaves: String?
    /// The call the owner takes over as soon as this device hears it.
    private(set) var stepsIn: String?
    /// The call for which the owner knows that they are wanted.
    @ObservationIgnored private var calledFor: String?
    /// The latest question of each call that has reached the app.
    @ObservationIgnored private var asked: [String: Int] = [:]
    /// The calls the assistant has sent, and whether it has sent the list,
    /// since the app connected: the rest of `state` may be out of date.
    @ObservationIgnored private var current: Set<String> = []
    @ObservationIgnored private var isListCurrent = false
    #if DEBUG
    @ObservationIgnored var demo: AssistantDemo?
    #endif

    private static let knownKey = "hasAssistant"
    private static let listensKey = "assistantListens"
    /// The longest text the assistant takes.
    static let longestText = 4000
    /// How long a call or a key may take to reach the assistant: asked for a
    /// while ago it may no longer be wanted. Shorter than `patience`, so that
    /// nothing is done after the owner was told that it was not.
    private static let tooLate: TimeInterval = 12

    init(model: AppModel) {
        self.model = model
    }

    /// The feature is shown: also while the assistant is offline for a moment.
    var isShown: Bool { known || state.live != nil }

    /// What the owner sends now can reach the assistant.
    var isReachable: Bool {
        if case .offline = model.connection { return false }
        return online == true
    }

    func isWaiting(_ r: Request) -> Bool { waiting[r] != nil }
    func dismissFailure() { failure = nil }

    // MARK: From the gateway

    func gatewayReported(agent: Bool?) {
        online = agent == true
        // Without the member it is a gateway that has no assistants at all.
        if agent != false { remember(agent == true) }
        guard agent == true else { return }
        syncs += 1
        current = []
        isListCurrent = false
        send(["t": "ai.sync"], quietly: true)
        // The first attempt may have been lost with the old connection.
        for case (.hangUp(let job), let ref) in waiting { send(Self.hangUp(job, ref), quietly: true) }
    }

    /// Another gateway, or none: nothing of this one's assistant stays.
    func reset() {
        remember(false)
        online = nil
        state = AssistantState()
        transcripts = AssistantTranscripts()
        failure = nil
        (wanted, paused, leaves, stepsIn) = (nil, nil, nil, nil)
        waiting = [:]
        judged = [:]
        samples = [:]
        asked = [:]
        current = []
        isListCurrent = false
    }

    private func remember(_ on: Bool) {
        guard on != known else { return }
        known = on
        UserDefaults.standard.set(on, forKey: Self.knownKey)
    }

    func handle(_ m: AssistantMessage) {
        switch m {
        case .lines, .partial:
            break // only for the transcripts
        case .sample(let voice, let audio, let error):
            samples[voice] = audio
            if audio == nil, !error.isEmpty { failure = error }
        case .offline:
            online = false
            if !waiting.isEmpty { failure = String(localized: "The assistant didn't get that. Try again when it's back online.") }
            waiting = [:]
        case .ok(let ref):
            for case (.feedback(let job), ref) in waiting { judged[job] = ref }
            waiting = waiting.filter { $0.value != ref || $0.key.hasResult }
        case .error(let job, let ref, let message):
            // It has looked at the call only after it had taken the opinion up, and learns nothing from it.
            let unlearned = judged.first { $0.value == ref }?.key
            if let unlearned { judged[unlearned] = nil }
            // About something that is settled, or that the owner was told has failed.
            if let ref, unlearned == nil, !waiting.values.contains(ref) { break }
            if !message.isEmpty { failure = message }
            waiting = waiting.filter { $0.value != ref }
            // It was deleted here, but not there.
            if let job, state.rows?.contains(where: { $0.id == job }) == false { send(["t": "ai.sync"], quietly: true) }
        default:
            state.apply(m)
        }
        transcripts.apply(m)
        settleRequests(m)
        switch m {
        case .job(let job):
            current.insert(job.id)
            // It has come to nothing. Before it begins, `takeOver` is still under way.
            if tookOver?.job == job.id, job.handover == nil, !isWaiting(.takeOver(job.id)) { tookOver = nil }
            if let q = job.question { asked[job.id] = max(q.id, asked[job.id] ?? 0) }
            if leaves == job.id, !job.listening || job.phase != .calling { leaves = nil }
            clearNotifications()
            followLine(job)
            alert(about: job)
        case .jobs:
            isListCurrent = true
            clearNotifications()
        default: break
        }
    }

    /// Drops the requests that `m` shows to have been taken up.
    private func settleRequests(_ m: AssistantMessage) {
        switch m {
        case .changes:
            waiting[.learn] = nil
        case .sample(let voice, _, _):
            waiting[.sample(voice)] = nil
        case .job(let job):
            waiting = waiting.filter { r, _ in
                switch r {
                case .prepare(job.id): false
                case .answers(job.id): job.phase != .planning
                case .dial(job.id): job.phase != .calling
                case .reply(job.id, let question): job.question?.id == question
                case .hangUp(job.id): job.phase == .calling
                case .takeOver(job.id): job.phase == .calling && job.handover == nil
                case .giveBack(job.id): job.phase == .calling && job.handover != nil
                default: true
                }
            }
        default:
            break
        }
    }

    // MARK: To the assistant

    /// What the owner thinks of how the assistant spoke in a finished call; it learns from it.
    func judge(_ job: String, _ text: String) {
        judged[job] = nil
        ask(.feedback(job), AssistantRequest.feedback(job: job, text))
    }

    /// Asks for a call; returns its id. The call appears in `state.jobs` once
    /// the assistant has taken it.
    func prepare(_ request: String) -> String {
        let job = AssistantJob.newID()
        ask(.prepare(job), ["t": "ai.new", "job": .string(job), "request": .string(request)])
        return job
    }

    /// Answers to the questions of the plan by question, and anything to change.
    func answer(_ job: String, _ answers: [(question: String, answer: String)], note: String) {
        var m: [String: JSON] = ["t": "ai.answer", "job": .string(job),
                                 "answers": .array(answers.map { ["q": .string($0.question), "a": .string($0.answer)] })]
        if !note.isEmpty { m["note"] = .string(note) }
        ask(.answers(job), .object(m))
    }

    func setNumber(_ job: String, _ number: String) {
        ask(["t": "ai.number", "job": .string(job), "number": .string(number)])
    }

    /// Places the call. Only ever called from the owner's confirmation on the
    /// call's screen, with the number they saw there.
    func dial(_ job: String, number: String, allow: [AssistantJob.Consent], rehearse: Bool = false) {
        if listens { wanted = job }
        ask(.dial(job), ["t": "ai.dial", "job": .string(job), "number": .string(number), "before": Self.deadline, "rehearse": .bool(rehearse),
                         "allow": .array(allow.map { ["label": .string($0.label), "value": .string($0.value)] })])
    }

    func open(_ job: String) { send(["t": "ai.open", "job": .string(job)], quietly: true) }

    func delete(_ job: String) {
        state.remove(job)
        clearNotifications(deleted: job)
        ask(["t": "ai.delete", "job": .string(job)])
    }

    @discardableResult
    func reply(_ job: String, question: Int, _ text: String) -> Request {
        ask(.reply(job, question), ["t": "ai.reply", "job": .string(job), "question": .number(Double(question)), "text": .string(text)])
    }

    func steer(_ job: String, _ text: String) -> Request { ask(["t": "ai.steer", "job": .string(job), "text": .string(text)]) }
    func say(_ job: String, _ text: String) -> Request { ask(["t": "ai.say", "job": .string(job), "text": .string(text), "before": Self.deadline]) }
    func press(_ job: String, _ digits: String) { ask(["t": "ai.keys", "job": .string(job), "digits": .string(digits), "before": Self.deadline]) }
    func sayGoodbye(_ job: String) { ask(["t": "ai.bye", "job": .string(job)]) }

    /// Puts the owner on the line in place of the assistant: at once if they
    /// hear the call on this device; otherwise it calls in first.
    func takeOver(_ job: String) {
        let calls = model.calls, live = state.live?.id == job ? state.live : nil
        if let call = calls.active, !call.outgoing, call.connectedAt == nil, call.handsOver == job {
            calls.answer(call.id) // it rings here already
        } else if isElsewhere(job) {
            // It would put that device's microphone on the line, not this one's.
            failure = String(localized: "Another device is listening. Speak from there.")
        } else if calls.active?.listensTo == job, calls.active?.connectedAt == nil {
            stepsIn = job
        } else if calls.active == nil, let live, !live.listen.isEmpty {
            stepsIn = job
            calls.listen(to: live)
        } else {
            askToTakeOver(job)
        }
    }

    /// If they do not hear the call, the assistant makes their phone ring. The
    /// call that this brings is taken without another tap.
    private func askToTakeOver(_ job: String) {
        tookOver = model.calls.active?.listensTo == job ? nil : (job, .now)
        ask(.takeOver(job), ["t": "ai.takeover", "job": .string(job), "before": Self.deadline])
    }

    /// Another device of the owner's hears the call.
    func isElsewhere(_ job: String) -> Bool {
        state.live?.id == job && state.live?.listening == true && model.calls.active?.listensTo != job && leaves != job
    }

    func listen(_ job: AssistantJob) {
        listens = true
        wanted = job.id
        if isFarOff(job) {
            paused = job.id // it begins with the next call
        } else {
            model.calls.listen(to: job)
        }
    }

    /// The next call of a series is not due for a while: this device stays free for others until then.
    private func isFarOff(_ job: AssistantJob) -> Bool {
        job.phase == .calling && job.line == .waiting && (job.next?.timeIntervalSinceNow ?? 0) > 60
    }

    /// The call can be heard now: so it is, if the owner has asked for it.
    func canHear(_ job: AssistantJob) {
        if wanted == job.id, !job.listen.isEmpty, !job.listening { model.calls.listen(to: job) }
    }

    func stopListening() {
        guard let call = model.calls.active, let job = call.listensTo else {
            if let paused { stopsHearing(paused) }
            return
        }
        stopsHearing(job)
        model.calls.end(call.id)
    }

    /// The owner has ended it, here or with the system's button: whatever they had in mind with it is off.
    func stopsHearing(_ job: String) {
        listens = false
        (wanted, paused, stepsIn) = (nil, nil, nil)
        leaves = state.live?.id == job && state.live?.listening == true ? job : nil
    }

    /// Between two calls that are far apart this device stops listening, as nobody could call it meanwhile.
    private func followLine(_ job: AssistantJob) {
        if job.phase == .calling, job.line == .waiting {
            guard isFarOff(job), model.calls.active?.listensTo == job.id else { return }
            paused = job.id
            leaves = job.id
            model.calls.pauseListening()
        } else if paused == job.id, job.phase != .calling || !job.listen.isEmpty && !job.listening {
            paused = nil
            if job.phase == .calling, shownJob == job.id || UIApplication.shared.applicationState == .active { canHear(job) }
        }
    }

    /// The callee asks for the owner, who listens: no phone rings for that.
    private func alert(about job: AssistantJob) {
        let wants = job.handover?.state == .ringing && job.handover?.byCallee == true && model.calls.active?.listensTo == job.id
        if !wants, calledFor != nil { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["wanted"]) }
        defer { calledFor = wants ? job.id : nil }
        guard wants, calledFor != job.id, UIApplication.shared.applicationState != .active else { return }
        let content = UNMutableNotificationContent()
        content.title = job.brief?.callee ?? String(localized: "Assistant")
        content.body = String(localized: "They want to talk with you. Tap Speak Now.")
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        content.categoryIdentifier = "AI_RESULT"
        content.userInfo = ["job": job.id]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "wanted", content: content, trigger: nil))
    }

    /// This device is connected with the assistant's call.
    func hears(_ job: String) {
        guard stepsIn == job else { return }
        stepsIn = nil
        askToTakeOver(job)
    }

    /// `refused`: by the gateway or the assistant, not by the owner or this device.
    func hearsNoMore(_ job: String, refused: Bool) {
        guard stepsIn == job else { return }
        stepsIn = nil
        guard state.live?.id == job else { return }
        if refused, !isElsewhere(job) {
            askToTakeOver(job) // the other way round, then: the phone rings
        } else {
            failure = String(localized: "You couldn't be connected. Try again.")
        }
    }

    /// The assistant goes on with the call.
    func giveBack(_ job: String) {
        tookOver = nil
        ask(.giveBack(job), ["t": "ai.back", "job": .string(job)])
    }

    /// The call in progress that an incoming call from this caller puts the owner through to.
    func handover(from caller: String) -> AssistantJob? {
        guard let job = state.live, let handover = job.handover, !caller.isEmpty, handover.from == caller else { return nil }
        return job
    }

    /// Whether the owner has just asked for this on this device. Holds for one
    /// call only: any other one rings, so that nobody is put on the line unawares.
    func takesOver(_ job: AssistantJob) -> Bool {
        defer { tookOver = nil }
        guard let tookOver, tookOver.job == job.id, job.handover?.state == .ringing, job.handover?.byCallee == false else { return false }
        return tookOver.at.duration(to: .now) < .seconds(45)
    }

    func hangUp(_ job: String) {
        (stepsIn, paused, tookOver) = (nil, nil, nil)
        ask(.hangUp(job), Self.hangUp(job))
    }

    private static func hangUp(_ job: String, _ ref: String? = nil) -> JSON {
        .object(["t": "ai.hangup", "job": .string(job)].merging(ref.map { ["ref": .string($0)] } ?? [:]) { $1 })
    }

    private static var deadline: JSON { .number(Date.now.timeIntervalSince1970 + tooLate) }

    // MARK: The profile

    func learn(_ text: String) { ask(.learn, ["t": "ai.learn", "text": .string(text)]) }

    func keep(_ changes: AssistantChanges, _ yes: Bool) {
        state.settle(changes.id)
        guard changes.proposesAnything else { return }
        ask(["t": "ai.keep", "id": .string(changes.id), "yes": .bool(yes)])
    }

    func setName(_ name: String) { ask(["t": "ai.set", "name": .string(name)]) }
    func setCallback(_ number: String) { ask(["t": "ai.set", "callback": .string(number)]) }
    func setLanguage(_ language: String) { ask(["t": "ai.set", "language": .string(language)]) }
    func setVoice(_ key: String) { ask(["t": "ai.set", "voice": .string(key)]) }
    func forget(_ label: String) { ask(["t": "ai.set", "forget": .string(label)]) }

    func unlearn(_ lesson: AssistantProfile.Lesson) { ask(AssistantRequest.unlearn(lesson.id)) }

    func set(_ item: AssistantProfile.Item) {
        ask(["t": "ai.set", "item": ["label": .string(item.label), "value": .string(item.value), "ask_first": .bool(item.askFirst)]])
    }

    func requestSample(_ voice: String) { ask(.sample(voice), ["t": "ai.sample", "voice": .string(voice)]) }

    // MARK: Sending

    @discardableResult
    private func ask(_ m: JSON) -> Request { ask(.other(UUID()), m) }

    /// Sends something and waits for the assistant to take it up: that it
    /// could be sent proves nothing, as it may wait in a dead connection.
    @discardableResult
    private func ask(_ request: Request, _ m: JSON) -> Request {
        let ref = UUID().uuidString
        waiting[request] = ref
        Task {
            try? await Task.sleep(for: request.patience)
            guard waiting[request] == ref else { return }
            waiting[request] = nil
            failure = if case .hangUp = request {
                String(localized: "The assistant didn't respond. The call may still be going on.")
            } else {
                String(localized: "The assistant didn't respond. Try again.")
            }
        }
        send(.object((m.object ?? [:]).merging(["ref": .string(ref)]) { $1 }), for: request)
        return request
    }

    private func send(_ m: JSON, for request: Request? = nil, quietly: Bool = false) {
        if !quietly { failure = nil }
        let before = last, asked = ContinuousClock.now
        last = Task {
            await before?.value
            do {
                #if DEBUG
                if let demo { return demo.receive(m) }
                #endif
                let client = try await model.ensureConnected()
                guard asked.duration(to: .now) < .seconds(Self.tooLate) else { throw TransportError.timeout }
                for part in AssistantParts.split(m) { try await client.send(part) }
            } catch {
                // Ending a call is tried again as soon as there is a connection.
                if case .hangUp = request { return }
                if let request { waiting[request] = nil }
                if !quietly { failure = String(localized: "Gateway not reachable") }
            }
        }
    }

    // MARK: Notifications

    /// How to show a push that arrives while the app is open. The gateway sends
    /// them to connected phones too, as it cannot tell a sleeping app from a
    /// running one.
    func presentation(of push: AssistantPush) async -> UNNotificationPresentationOptions {
        let shown: UNNotificationPresentationOptions = [.banner, .sound, .list]
        guard case .connected = model.connection else { return shown }
        // The push may overtake the message about the same thing. If that does
        // not come at all, the connection is dead and only the push tells.
        for _ in 0..<10 where !hasReached(push) { try? await Task.sleep(for: .milliseconds(100)) }
        guard hasReached(push) else { return shown }
        if isOver(push) { return [] }
        // A call of the owner's own covers the screen.
        return shownJob == push.job && (model.calls.active == nil || model.calls.active?.listensTo == push.job) ? [] : shown
    }

    private func hasReached(_ push: AssistantPush) -> Bool {
        if push.isQuestion { return (asked[push.job] ?? 0) >= push.question ?? 0 }
        return state.jobs[push.job]?.phase == .done || state.rows?.contains { $0.id == push.job && $0.phase == .done } == true
    }

    /// The question has been answered, has timed out, or its call has ended.
    /// Only if that is certain: what the app knew before it connected is not.
    private func isOver(_ push: AssistantPush) -> Bool {
        guard push.isQuestion, isListCurrent, let rows = state.rows else { return false }
        guard rows.contains(where: { $0.id == push.job && $0.phase == .calling }) else { return true }
        return current.contains(push.job) && state.jobs[push.job]?.question?.id != push.question
    }

    /// Removes the notifications that have nothing more to say: questions that
    /// are over, and whatever is about a call the owner is looking at or has deleted.
    private func clearNotifications(deleted: String? = nil) {
        // Without a connection the app knows less than the notification.
        guard let pairing = model.pairing, case .connected = model.connection else { return }
        Task {
            let center = UNUserNotificationCenter.current()
            var old: [String] = []
            for n in await center.deliveredNotifications() where n.request.content.categoryIdentifier.hasPrefix("AI_") {
                let info = n.request.content.userInfo
                let push = AssistantPush(userInfo: info, pairing: pairing)
                let job = push?.job ?? info["job"] as? String
                if let deleted, job == deleted { old.append(n.request.identifier) }
                let looking = shownJob != nil && shownJob == job && UIApplication.shared.applicationState == .active
                // A question on the screen is cleared by its answer, like anywhere else.
                if let push, push.isQuestion ? isOver(push) : looking { old.append(n.request.identifier) }
                if push == nil, looking { old.append(n.request.identifier) }
            }
            if !old.isEmpty { center.removeDeliveredNotifications(withIdentifiers: old) }
        }
    }

    /// An answer typed into a notification. Waits until the assistant has it;
    /// if it cannot be told that it has, the owner is.
    func answer(_ push: AssistantPush, _ text: String) async {
        guard let question = push.question else { return }
        let request = reply(push.job, question: question, text)
        for _ in 0..<65 where isWaiting(request) { try? await Task.sleep(for: .milliseconds(200)) }
        if isWaiting(request) || failure != nil { await warnNotAnswered(push.job) }
    }

    func warnNotAnswered(_ job: String?) async {
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Your answer may not have arrived")
        content.body = failure ?? String(localized: "Open Hedy to check.")
        content.sound = .default
        content.categoryIdentifier = "AI_RESULT"
        if let job { content.userInfo = ["job": job] }
        try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}
