import AVFoundation
import Foundation
import HedyKit
import LiveCommunicationKit
import Observation
import PushKit

/// Bridges gateway calls to the system call UI (LiveCommunicationKit) and wakes the
/// app for incoming calls with PushKit.
@MainActor
@Observable
final class CallManager: NSObject {
    final class Call {
        let id: UUID
        let peer: String
        let name: String?
        let outgoing: Bool
        let created = Date()
        var media: MediaParams?
        var session: CallSession?
        var connectedAt: Date?
        var answered = false
        var declined = false
        var ended = false
        var startedConnecting = false
        var audioActive = false
        var relayPeer: String?
        var relayStandby: String?
        /// Recording was asked for before the call's media was up.
        var recordWhenMediaStarts = false
        /// The assistant's call that the owner hears on this one.
        var listensTo: String?
        /// Ended by the app for a while, not by the owner.
        var paused = false
        /// The assistant's call that this one puts the owner on.
        var handsOver: String?

        init(id: UUID, peer: String, name: String?, outgoing: Bool) {
            self.id = id
            self.peer = peer
            self.name = name
            self.outgoing = outgoing
        }
    }

    struct Summary: Equatable {
        var id: UUID
        var peer: String
        var outgoing: Bool
        var connectedAt: Date?
        var path: String?
        /// The assistant's call that the owner hears on this one: that call's screen has its controls.
        var listensTo: String?
        /// The assistant's call that this one puts the owner on.
        var handsOver: String?
    }

    private(set) var active: Summary?
    /// A call was asked for that would have hung up on the assistant's callee, with whom the owner talks.
    var refusesCall = false
    private(set) var muted = false
    private(set) var speakerOn = false
    /// When the active call started recording; nil while it is not recording.
    private(set) var recordingStartedAt: Date?
    /// The active call is connected, so it can be recorded.
    var canRecord: Bool { active?.connectedAt != nil }
    @ObservationIgnored private var recording: ActiveRecording?
    /// Development: skip direct paths so a call exercises the TURN relay.
    @ObservationIgnored var relayOnly = false
    @ObservationIgnored private(set) var voipToken: Data?
    @ObservationIgnored private unowned let model: AppModel
    @ObservationIgnored private var calls: [UUID: Call] = [:]
    #if DEBUG
    @ObservationIgnored private var previewID: UUID?
    #endif
    @ObservationIgnored private let manager: ConversationManager
    @ObservationIgnored private var registry: PKPushRegistry?

    init(model: AppModel) {
        self.model = model
        let config = ConversationManager.Configuration(
            ringtoneName: nil, iconTemplateImageData: nil,
            maximumConversationGroups: 1, maximumConversationsPerConversationGroup: 1,
            includesConversationInRecents: true, supportsVideo: false,
            supportedHandleTypes: [.phoneNumber, .generic])
        manager = ConversationManager(configuration: config)
        super.init()
        manager.delegate = self
        NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AppModel.shared.calls.updateRoute() }
        }
    }

    // MARK: In-call controls

    func setMuted(_ on: Bool) {
        guard let id = active?.id else { return }
        Task { try? await manager.perform([MuteConversationAction(conversationUUID: id, isMuted: on)]) }
    }

    func sendDigit(_ digit: String) {
        guard let id = active?.id else { return }
        Task { try? await manager.perform([PlayToneAction(conversationUUID: id, digits: digit, tone: .single)]) }
    }

    func setSpeaker(_ on: Bool) {
        try? AVAudioSession.sharedInstance().overrideOutputAudioPort(on ? .speaker : .none)
        updateRoute()
    }

    // MARK: Recording

    /// A recording in progress. The file is written by HedyKit's `CallRecorder`
    /// off the main thread; it is only ever stored in `RecordingLibrary.directory`.
    private struct ActiveRecording: Sendable {
        let id: UUID
        let callID: UUID
        let recorder: CallRecorder
        let peer: String
        let outgoing: Bool
        let date: Date
    }

    func startRecording() {
        #if DEBUG
        if previewID != nil { recordingStartedAt = .now; return }
        #endif
        guard canRecord, recording == nil, let id = active?.id, let call = calls[id] else { return }
        beginRecording(call)
    }

    func stopRecording() {
        #if DEBUG
        if previewID != nil { recordingStartedAt = nil; return }
        #endif
        for call in calls.values { call.recordWhenMediaStarts = false }
        guard let rec = recording else { return }
        recording = nil
        recordingStartedAt = nil
        rec.recorder.stop { [self] result in
            Task { @MainActor in self.recordingFinished(rec, result) }
        }
    }

    /// Starts recording a connected call, or as soon as its media is up.
    private func beginRecording(_ call: Call) {
        guard recording == nil, !call.ended, call.connectedAt != nil else { return }
        guard let session = call.session else {
            call.recordWhenMediaStarts = true
            return
        }
        call.recordWhenMediaStarts = false
        let id = UUID()
        let url = RecordingLibrary.directory.appendingPathComponent("\(id.uuidString).m4a")
        let recorder: CallRecorder
        do {
            recorder = try CallRecorder(url: url, tap: session.tap)
        } catch {
            HedyLog.log("recording: could not start for call \(call.id): \(error)")
            return
        }
        recorder.start(tone: model.recordings.playsTone) { [self] error in
            Task { @MainActor in self.recordingFailed(id, error) }
        }
        recording = ActiveRecording(id: id, callID: call.id, recorder: recorder, peer: call.peer, outgoing: call.outgoing, date: .now)
        recordingStartedAt = .now
        HedyLog.log("recording: started for call \(call.id) at \(Int(session.tap.sampleRate)) Hz")
    }

    /// Writing failed (e.g. the disk filled up): stop and keep what was written.
    private func recordingFailed(_ id: UUID, _ error: Error) {
        guard recording?.id == id else { return }
        HedyLog.log("recording: stopped after a write error: \(error)")
        stopRecording()
    }

    private func recordingFinished(_ rec: ActiveRecording, _ result: Result<RecordingResult, Error>) {
        switch result {
        case .success(let r):
            model.recordings.add(CallRecording(id: rec.id, recentID: rec.callID, peer: rec.peer, outgoing: rec.outgoing, date: rec.date,
                                               duration: r.duration, fileName: r.url.lastPathComponent, bytes: r.bytes))
            HedyLog.log("recording: saved \(Int(r.duration)) s, \(r.bytes) bytes\(r.interruption.map { " (cut short: \($0))" } ?? "")")
        case .failure(let error):
            HedyLog.log("recording: nothing saved: \(error)")
        }
    }

    fileprivate func updateRoute() {
        speakerOn = AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
    }

    func registerForPushes() {
        guard registry == nil else { return }
        let r = PKPushRegistry(queue: .main)
        r.delegate = self
        r.desiredPushTypes = [.voIP]
        registry = r
    }

    private func refreshSummary() {
        let c = calls.values.filter { !$0.ended }.sorted { $0.created < $1.created }.last
        active = c.map { Summary(id: $0.id, peer: $0.peer, outgoing: $0.outgoing, connectedAt: $0.connectedAt, path: $0.session?.media.pathInfo.first(where: \.active)?.name, listensTo: $0.listensTo, handsOver: $0.handsOver) }
    }

    private func conversation(_ id: UUID) -> Conversation? { manager.conversations.first { $0.uuid == id } }

    private func configureAudioSession() {
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP])
        try? s.setPreferredIOBufferDuration(0.01)
        try? s.setAllowHapticsAndSystemSoundsDuringRecording(true) // off by default: nothing would be felt during a call
    }

    // MARK: Outgoing

    /// The owner talks on the assistant's call, or is about to: ending that would hang up on the callee.
    var speaksForAssistant: Bool {
        guard let job = active?.listensTo else { return false }
        let live = model.assistant.state.live
        return model.assistant.stepsIn == job || live?.id == job && (live?.handover?.state == .talking || live?.handover?.state == .returning)
    }

    func startOutgoing(to number: String) {
        guard !speaksForAssistant else { refusesCall = true; return }
        let shown = PhoneFormat.systemHandle(number)
        start(Call(id: UUID(), peer: number, name: nil, outgoing: true),
              handle: Handle(type: .phoneNumber, value: shown, displayName: ContactNames.shared.name(for: number) ?? shown))
    }

    /// Calls the assistant, to hear the call it is on. It answers at once; the
    /// callee does not hear the owner before they take over.
    func listen(to job: AssistantJob) {
        guard active == nil, !job.listen.isEmpty else { return }
        UserDefaults.standard.set(job.listen, forKey: Self.assistantLineKey)
        let call = Call(id: UUID(), peer: job.listen, name: job.brief?.callee, outgoing: true)
        call.listensTo = job.id
        start(call, handle: Handle(type: .generic, value: job.listen, displayName: job.brief?.callee ?? job.listen))
    }

    /// What the app last called to hear the assistant. The system keeps such calls in its Recents too.
    private static let assistantLineKey = "assistantLine"

    /// Makes way for another call: the gateway has one at a time.
    func pauseListening() {
        for call in calls.values where call.listensTo != nil && !call.ended {
            call.paused = true
            end(call.id)
        }
    }

    private func start(_ call: Call, handle: Handle) {
        let id = call.id
        let before = calls.values.filter { $0.listensTo != nil && !$0.ended }
        calls[id] = call
        refreshSummary()
        let action = StartConversationAction(conversationUUID: id, handles: [handle], isVideo: false)
        Task {
            for old in before {
                old.paused = true
                try? await manager.perform([EndConversationAction(conversationUUID: old.id)])
                for _ in 0..<20 where !old.ended { try? await Task.sleep(for: .milliseconds(50)) }
            }
            do { try await manager.perform([action]) } catch {
                finish(id, outcome: .failed)
            }
        }
    }

    func endAll() {
        for id in calls.keys { end(id) }
    }

    func end(_ id: UUID) {
        #if DEBUG
        if id == previewID { return preview("off") }
        #endif
        Task { try? await manager.perform([EndConversationAction(conversationUUID: id)]) }
    }

    /// Takes a call that rings, as with the system's button.
    func answer(_ id: UUID) {
        Task {
            do { try await manager.perform([JoinConversationAction(conversationUUID: id)]) } catch { HedyLog.log("could not join call \(id): \(error)") }
        }
    }

    // MARK: Incoming

    /// Reports an incoming call to the system; `completion` runs once it is reported.
    private func reportIncoming(id: UUID, from: String, name: String?, completion: (() -> Void)? = nil) {
        if calls[id] != nil { completion?(); return }
        // The assistant putting the owner through: show whom it has on the line.
        let job = model.assistant.handover(from: from), number = job?.rehearsal == false ? job?.brief?.number ?? "" : ""
        let from = number.isEmpty ? from : number, name = job?.brief?.callee ?? name
        calls[id] = Call(id: id, peer: from, name: name, outgoing: false)
        calls[id]?.handsOver = job?.id
        refreshSummary()
        // The system lists the call too: without a number under the same words as here.
        let shown = from.isPhoneNumber ? PhoneFormat.systemHandle(from) : PhoneFormat.formatted(from)
        // A PBX may write "Anonymous" for the name as well.
        let called = name.flatMap { PeerID($0) == .withheld ? nil : $0 }
        let display = ContactNames.shared.name(for: from) ?? called ?? shown
        let handle = Handle(type: from.isPhoneNumber ? .phoneNumber : .generic, value: shown, displayName: display)
        let joins = job.map(model.assistant.takesOver) ?? false
        Task {
            do {
                try await manager.reportNewIncomingConversation(uuid: id, update: Conversation.Update(members: [handle]))
                model.send(["t": "call.ack", "id": .string(id.uuidString)])
                if joins { // asked for with a tap in the app; if this fails, it just rings
                    do { try await manager.perform([JoinConversationAction(conversationUUID: id)]) } catch { HedyLog.log("could not join the hand-over by itself: \(error)") }
                }
            } catch {
                // Blocked caller or Do Not Disturb: let the gateway reject it.
                model.send(["t": "call.end", "id": .string(id.uuidString), "reason": "declined"])
                finish(id, outcome: .declined, report: false)
            }
            completion?()
        }
    }

    // MARK: Gateway events

    /// The control session is back in the middle of a call.
    func reconnected() {
        for call in calls.values where !call.ended { call.session?.media.repeatRelayCandidate() }
    }

    func handle(_ e: GatewayEvent) {
        switch e {
        case .incomingCall(let c):
            if let call = calls[c.id] {
                if call.media == nil, let m = c.media { call.media = m }
                if call.answered { startMedia(call) }
            } else {
                reportIncoming(id: c.id, from: c.from, name: c.name)
                calls[c.id]?.media = c.media
            }
        case .callMedia(let id, let m):
            guard let call = calls[id] else {
                // A call this app started before it was killed: nothing can play it now.
                HedyLog.log("orphan call \(id): hanging up")
                model.send(["t": "call.end", "id": .string(id.uuidString), "reason": "local"])
                return
            }
            call.media = m
            startMedia(call)
        case .relayCandidate(let id, let addr):
            guard let call = calls[id] else { return }
            call.relayPeer = addr
            call.session?.media.setRelayPeer(addr)
        case .relayStandby(let id, let addr):
            guard let call = calls[id] else { return }
            call.relayStandby = addr
            call.session?.media.setRelayStandby(addr)
        case .callProgress(let id, let state):
            guard let call = calls[id], !call.startedConnecting, state == "ringing" || state == "early", let conv = conversation(id) else { return }
            call.startedConnecting = true
            manager.reportConversationEvent(.conversationStartedConnecting(.now), for: conv)
        case .callConnected(let id):
            guard let call = calls[id], call.connectedAt == nil else { return }
            call.connectedAt = .now
            if let conv = conversation(id) { manager.reportConversationEvent(.conversationConnected(.now), for: conv) }
            refreshSummary()
            if let job = call.listensTo {
                model.assistant.hears(job)
            } else if model.recordings.mode == .automatic {
                beginRecording(call)
            }
        case .callEnded(let id, let reason, let code):
            guard let call = calls[id], !call.ended else { return }
            let r: Conversation.EndedReason
            switch reason {
            case "remote": r = .remoteEnded
            case "answered-elsewhere": r = .joinedElsewhere
            case "cancelled": r = .unanswered
            // Reached the callee, who did not take it (busy, no answer, rejected).
            case "busy", "rejected": r = .unanswered
            default:
                r = call.connectedAt == nil && (!call.outgoing || code == 480 || code == 408) ? .unanswered : .failed
            }
            if let conv = conversation(id) { manager.reportConversationEvent(.conversationEnded(.now, r), for: conv) }
            let outcome: RecentCall.Outcome = call.connectedAt != nil ? .answered
                : call.outgoing ? (reason == "cancelled" ? .cancelled : .failed)
                : (reason == "answered-elsewhere" ? .answered : .missed)
            finish(id, outcome: outcome, code: call.connectedAt == nil && call.outgoing ? code : nil, report: false, refused: true)
        default:
            break
        }
    }

    private func startMedia(_ call: Call) {
        guard call.session == nil, let media = call.media else { return }
        Task {
            let host = await model.client?.directHost
            guard let session = try? CallSession(id: call.id, params: media) else { return }
            // Strong captures: the manager lives as long as the app (AppModel.shared).
            session.media.onPathChange = { [self] _ in Task { @MainActor in self.refreshSummary() } }
            session.media.onSilence = { [weak client = model.client] in Task { await client?.mediaIsSilent() } }
            call.session = session
            let id = call.id
            let hosts = relayOnly ? [] : host.map { [$0] } ?? model.pairing?.direct.map(\.host) ?? []
            session.startMedia(hosts: hosts) { [self] addr in
                Task { @MainActor in self.model.send(["t": "relay.candidate", "id": .string(id.uuidString), "addr": .string(addr)]) }
            }
            if let peer = call.relayPeer { session.media.setRelayPeer(peer) }
            if let peer = call.relayStandby { session.media.setRelayStandby(peer) }
            session.sparesSilence = call.listensTo != nil
            HedyLog.log("call \(call.id): media started, hosts \(hosts), relay \(media.turn != nil), audioActive \(call.audioActive)")
            if call.audioActive { try? session.startAudio() }
            refreshSummary()
            if call.recordWhenMediaStarts { beginRecording(call) }
            Task {
                while !call.ended, call.session === session {
                    try? await Task.sleep(for: .seconds(2))
                    let path = session.media.pathInfo.map { "\($0.name)\($0.active ? "*" : "")" }.joined(separator: ",")
                    HedyLog.log("call stats: sent \(session.framesSent) recv \(session.framesReceivedCount) \(session.audioDiagnostics) paths [\(path)] relay lines \(session.media.relayLines)")
                }
            }
        }
    }

    private func finish(_ id: UUID, outcome: RecentCall.Outcome, code: Int? = nil, report: Bool = true, refused: Bool = false) {
        guard let call = calls[id], !call.ended else { return }
        call.ended = true
        if recording?.callID == id || call.recordWhenMediaStarts { stopRecording() }
        if let session = call.session {
            // How the call sounded on this side, for the gateway's log.
            let j = session.jitter
            model.send(["t": "call.stats", "id": .string(id.uuidString),
                        "rx": .number(Double(session.framesReceivedCount)), "lost": .number(Double(j.lost)),
                        "late": .number(Double(j.late)), "stretched": .number(Double(j.stretched)),
                        "shrunk": .number(Double(j.shrunk)), "peak": .number(Double(j.peakFrames)),
                        "insound": .number(Double(j.lostInSound)), "gap": .number(Double(j.longestGap)),
                        "skipped": .number(Double(j.skipped))])
        }
        call.session?.stop()
        call.session = nil
        let duration = call.connectedAt.map { Date().timeIntervalSince($0) } ?? 0
        if call.listensTo == nil {
            model.addRecent(RecentCall(id: id, peer: call.peer, outgoing: call.outgoing, date: call.created, duration: duration, outcome: outcome, code: code))
        }
        calls.removeValue(forKey: id)
        if calls.isEmpty { muted = false }
        refreshSummary()
        if calls.isEmpty { model.callsEnded() }
        if let job = call.listensTo { model.assistant.hearsNoMore(job, refused: refused && call.connectedAt == nil) }
    }
}

// MARK: - LiveCommunicationKit

extension CallManager: ConversationManagerDelegate {
    nonisolated func conversationManager(_ manager: ConversationManager, conversationChanged conversation: Conversation) {}
    nonisolated func conversationManagerDidBegin(_ manager: ConversationManager) {}

    nonisolated func conversationManagerDidReset(_ manager: ConversationManager) {
        Task { @MainActor in
            for id in Array(self.calls.keys) {
                self.model.send(["t": "call.end", "id": .string(id.uuidString)])
                self.finish(id, outcome: .failed)
            }
        }
    }

    nonisolated func conversationManager(_ manager: ConversationManager, perform action: ConversationAction) {
        Task { @MainActor in self.perform(action) }
    }

    nonisolated func conversationManager(_ manager: ConversationManager, timedOutPerforming action: ConversationAction) {
        Task { @MainActor in
            if let call = self.calls[action.conversationUUID], call.outgoing, call.connectedAt == nil {
                self.model.send(["t": "call.end", "id": .string(call.id.uuidString)])
                self.finish(call.id, outcome: .failed)
            }
        }
    }

    nonisolated func conversationManager(_ manager: ConversationManager, didActivate audioSession: AVAudioSession) {
        HedyLog.log("audio session activated: \(audioSession.category.rawValue) \(audioSession.mode.rawValue) \(audioSession.sampleRate) Hz")
        Task { @MainActor in
            for call in self.calls.values where !call.ended {
                call.audioActive = true
                try? call.session?.startAudio()
                // The owner reads along on the screen: not from the earpiece. Headphones stay in use.
                if call.listensTo != nil, audioSession.currentRoute.outputs.allSatisfy({ $0.portType == .builtInReceiver }) { self.setSpeaker(true) }
            }
        }
    }

    nonisolated func conversationManager(_ manager: ConversationManager, didDeactivate audioSession: AVAudioSession) {
        HedyLog.log("audio session deactivated")
        Task { @MainActor in
            for call in self.calls.values {
                call.audioActive = false
                call.session?.stopAudio()
            }
        }
    }

    private func perform(_ action: ConversationAction) {
        let id = action.conversationUUID
        HedyLog.log("action \(type(of: action)) for \(id)")
        switch action {
        case let a as StartConversationAction:
            // One the system started itself (not through startOutgoing): place it
            // to its handle rather than refusing it. A caller without a number is
            // in the system's list in words, with nothing to dial.
            if calls[id] == nil, let number = a.handles.first?.value, !PhoneFormat.dialString(number).isEmpty {
                // The handle as the system keeps it (`070 1234 5678`): dial it as a number.
                let call = Call(id: id, peer: PhoneFormat.dialString(number), name: nil, outgoing: true)
                if number == UserDefaults.standard.string(forKey: Self.assistantLineKey) {
                    // Not a number to talk with: only of use while the assistant is on a call.
                    guard let live = model.assistant.state.live, live.listen == number else { a.fail(); return }
                    call.listensTo = live.id
                }
                guard !speaksForAssistant else { refusesCall = true; a.fail(); return }
                for old in calls.values where old.listensTo != nil && !old.ended { // the gateway has one call at a time
                    old.paused = true
                    model.send(["t": "call.end", "id": .string(old.id.uuidString), "reason": "local"])
                    if let conv = conversation(old.id) { manager.reportConversationEvent(.conversationEnded(.now, .remoteEnded), for: conv) }
                    finish(old.id, outcome: .answered, report: false)
                }
                calls[id] = call
                refreshSummary()
            }
            guard let call = calls[id] else { a.fail(); return }
            configureAudioSession()
            Task {
                do {
                    let c = try await model.ensureConnected()
                    try await c.send(["t": "call.dial", "id": .string(id.uuidString), "to": .string(call.peer)])
                    a.fulfill(dateStarted: .now)
                } catch {
                    a.fail()
                    finish(id, outcome: .failed)
                }
            }
        case let a as JoinConversationAction:
            guard let call = calls[id] else { a.fail(); return }
            configureAudioSession()
            call.answered = true
            Task {
                do {
                    let c = try await model.ensureConnected()
                    try await c.send(["t": "call.answer", "id": .string(id.uuidString)])
                    startMedia(call)
                    a.fulfill(dateConnected: .now)
                } catch {
                    a.fail()
                    finish(id, outcome: .failed)
                }
            }
        case let a as EndConversationAction:
            if let call = calls[id] {
                if !call.outgoing && !call.answered { call.declined = true }
                if let job = call.listensTo, !call.paused { model.assistant.stopsHearing(job) }
                model.send(["t": "call.end", "id": .string(id.uuidString), "reason": call.declined ? "declined" : "local"])
                let outcome: RecentCall.Outcome = call.connectedAt != nil ? .answered : (call.outgoing ? .cancelled : .declined)
                finish(id, outcome: outcome)
            }
            a.fulfill(dateEnded: .now)
        case let a as MuteConversationAction:
            calls[id]?.session?.muted = a.isMuted
            muted = a.isMuted
            a.fulfill()
        case let a as PlayToneAction:
            model.send(["t": "call.dtmf", "id": .string(id.uuidString), "digits": .string(a.digits)])
            a.fulfill()
        default:
            action.fail()
        }
    }
}

// MARK: - PushKit

extension CallManager: PKPushRegistryDelegate {
    nonisolated func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {
        MainActor.assumeIsolated {
            voipToken = pushCredentials.token
            model.pushTokenChanged()
        }
    }

    nonisolated func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
        MainActor.assumeIsolated {
            voipToken = nil
            model.pushTokenChanged()
        }
    }

    nonisolated func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingVoIPPushWith payload: PKPushPayload, metadata: PKVoIPPushMetadata, withCompletionHandler completion: @escaping () -> Void) {
        MainActor.assumeIsolated {
            let info = decodeCallPush(payload.dictionaryPayload)
            if !metadata.mustReport, info == nil || calls[info!.id] != nil {
                completion()
                return
            }
            // A push we cannot read must still be reported; show it, then end it.
            let id = info?.id ?? UUID()
            reportIncoming(id: id, from: info?.from ?? "", name: info?.name) {
                completion()
                if info == nil, let conv = self.conversation(id) {
                    self.manager.reportConversationEvent(.conversationEnded(.now, .failed), for: conv)
                    self.finish(id, outcome: .failed, report: false)
                }
            }
            // Connect now so the gateway re-sends the call with its media.
            Task { _ = try? await model.ensureConnected() }
        }
    }

    private func decodeCallPush(_ payload: [AnyHashable: Any]) -> (id: UUID, from: String, name: String?)? {
        guard let pairing = model.pairing, let h = payload["h"] as? String, let box = Data(base64URL: h),
              let plain = try? PushBox.open(box, psk: pairing.psk, deviceID: pairing.deviceID),
              let j = JSON.decode(plain), j["t"]?.string == "call",
              let id = j["id"]?.string.flatMap(UUID.init(uuidString:)) else { return nil }
        return (id, j["from"]?.string ?? "", j["name"]?.string)
    }
}

#if DEBUG
extension CallManager {
    /// Development (`hedy://preview/call`, `call-connected`, `call-recording`,
    /// `call-off`): shows the call screens with a stand-in call, without
    /// LiveCommunicationKit or media, which the simulator cannot run.
    func preview(_ stage: String) {
        guard stage != "off" else {
            previewID = nil
            recordingStartedAt = nil
            active = nil
            return
        }
        let id = previewID ?? UUID()
        previewID = id
        let connected = stage != "call"
        active = Summary(id: id, peer: "(555) 564-8583", outgoing: true,
                         connectedAt: connected ? (active?.connectedAt ?? .now.addingTimeInterval(-220)) : nil,
                         path: connected ? "direct" : nil)
        recordingStartedAt = stage == "call-recording" ? .now.addingTimeInterval(-107) : nil
    }
}
#endif
