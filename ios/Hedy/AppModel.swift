import AVFoundation
import Contacts
import Foundation
import HedyKit
import Intents
import Observation
import SwiftUI
import UserNotifications

@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    enum Connection: Equatable {
        case offline(String?)
        case connecting
        case connected(String)
    }

    private(set) var pairing: Pairing?
    private(set) var line = LineState()
    private(set) var connection: Connection = .offline(nil)
    private(set) var messages: [StoredMessage] = []
    private(set) var recents: [RecentCall] = []
    var pairingError: String?
    /// Onboarding opens at the scan step rather than Welcome (after "Scan Again").
    private(set) var resumeAtScan = false
    /// The permissions step after pairing was finished (or skipped).
    private(set) var setupComplete = UserDefaults.standard.bool(forKey: "setupComplete")
    var dialRequest: String?
    var openThread: String?
    /// Call of the assistant to show.
    var openJob: String?
    /// Tab to switch to (`keypad`, `recents`, `messages`, `assistant`, `settings`).
    var openTab: String?
    /// Development: open the detail of the n-th row in Recents.
    var openRecent: Int?
    /// Development: show the onboarding or setup screen over the app.
    var preview: String?
    /// Bumped when contact names were (re)loaded.
    private(set) var contactsRevision = 0
    @ObservationIgnored private(set) var alertToken: Data?
    /// Recorded calls and the recording settings (observable itself).
    let recordings = RecordingLibrary()

    @ObservationIgnored private(set) var client: GatewayClient?
    @ObservationIgnored private var disconnecting: Task<Void, Never>?
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private let messageFile = FileStore<[StoredMessage]>("messages.json")
    @ObservationIgnored private let recentsFile = FileStore<[RecentCall]>("recents.json")
    @ObservationIgnored private var lastSeq: Int64 = UserDefaults.standard.object(forKey: "lastSeq") as? Int64 ?? 0
    @ObservationIgnored private(set) lazy var calls = CallManager(model: self)
    @ObservationIgnored private(set) lazy var assistant = AssistantModel(model: self)
    @ObservationIgnored private var launched = false

    private init() {
        #if DEBUG
        if AssistantDemo.stage != nil { return }
        #endif
        pairing = PairingStore.load()
        messages = messageFile.load() ?? []
        recents = recentsFile.load() ?? []
    }

    #if DEBUG
    /// Development: the app as if paired and connected, with the made-up
    /// assistant of `AssistantDemo` and nothing of what is stored.
    private func startDemo(_ stage: String) {
        pairing = AssistantDemo.pairing
        setupComplete = true
        connection = .connected("wifi")
        line.gatewayName = "Home"
        line.registered = true
        line.number = "+815000000000"
        line.agent = true
        assistant.demo = AssistantDemo(model: self, stage: stage)
    }
    #endif

    func launch() {
        guard !launched else { return }
        launched = true
        #if DEBUG
        if let stage = AssistantDemo.stage { return startDemo(stage) }
        #endif
        NotificationCenter.default.addObserver(forName: .CNContactStoreDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AppModel.shared.reloadContacts() }
        }
        reloadContacts()
        calls.registerForPushes()
        if pairing != nil && setupComplete { requestNotifications() }
        startClient()
    }

    func becameActive() {
        launch()
        guard let client else { return startClient() }
        if case .connected = connection {} else { connection = .connecting }
        Task { await client.start() }
    }

    /// iOS suspends the app soon; drop the session so the gateway does not mistake a
    /// frozen socket for a live phone. Pushes wake us for calls and messages.
    func enteredBackground() {
        guard calls.active == nil else { return }
        #if DEBUG
        if AssistantDemo.stage != nil { return }
        #endif
        // Stop the client there is now: the task runs later, when `client`
        // may already be the next one (or nil), and the old one would keep
        // reconnecting with a pairing the gateway no longer knows.
        let old = client
        Task { await old?.stop() }
        connection = .offline(nil)
    }

    // MARK: Pairing

    func open(_ url: URL) {
        switch url.scheme {
        #if DEBUG
        // Development hooks for `devicectl device process launch --payload-url`.
        case "hedy" where url.host == "hangup":
            calls.endAll()
        case "hedy" where url.host == "tab":
            openTab = url.lastPathComponent
        case "hedy" where url.host == "recent":
            openTab = "recents"
            openRecent = Int(url.lastPathComponent)
        case "hedy" where url.host == "preview" && url.lastPathComponent.hasPrefix("call"):
            calls.preview(url.lastPathComponent == "call-off" ? "off" : url.lastPathComponent)
        case "hedy" where url.host == "preview":
            preview = url.lastPathComponent == "off" ? nil : url.lastPathComponent
        case "hedy" where url.host == "finish-setup":
            finishSetup()
        case "hedy" where url.host == "notifications":
            Task {
                let center = UNUserNotificationCenter.current()
                let s = await center.notificationSettings()
                HedyLog.log("notifications: auth \(s.authorizationStatus.rawValue) alert \(s.alertSetting.rawValue) style \(s.alertStyle.rawValue) timeSensitive \(s.timeSensitiveSetting.rawValue) directMessages \(s.directMessagesSetting.rawValue)")
                for n in await center.deliveredNotifications() {
                    let c = n.request.content
                    HedyLog.log("delivered \(n.date): cat \(c.categoryIdentifier) thread \(c.threadIdentifier.count) title? \(!c.title.isEmpty) body \(c.body.count) chars, intent \(c.targetContentIdentifier ?? "-")")
                }
            }
        case "hedy" where url.host == "seed-recordings":
            recordings.seedPreviewRecordings(for: recents)
        case "hedy" where url.host == "thread":
            openThread = url.lastPathComponent
        case "hedy" where url.host == "dial":
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            calls.relayOnly = items.contains { $0.name == "relay" }
            if let n = items.first(where: { $0.name == "number" })?.value { dial(n) }
        #endif
        case "hedy": pair(url.absoluteString)
        case "tel", "telprompt":
            let number = url.absoluteString.dropFirst((url.scheme?.count ?? 0) + 1).removingPercentEncoding ?? ""
            dial(String(number))
        default: break
        }
    }

    func pair(_ uri: String) {
        do {
            let p = try Pairing(uri: uri)
            PairingStore.save(p)
            pairing = p
            pairingError = nil
            resumeAtScan = false
            setupComplete = false
            UserDefaults.standard.set(false, forKey: "setupComplete")
            messages = []
            // Recordings are the user's own files and are never deleted behind
            // their back: the calls they belong to stay in Recents, so they can
            // still be played, shared or deleted there.
            recents = recents.filter { recordings.recording(forRecent: $0.id) != nil }
            lastSeq = 0
            UserDefaults.standard.set(lastSeq, forKey: "lastSeq")
            saveMessages()
            recentsFile.save(recents)
            assistant.reset()
            startClient()
        } catch {
            pairingError = String(localized: "Invalid pairing link")
        }
    }

    func finishSetup() {
        setupComplete = true
        UserDefaults.standard.set(true, forKey: "setupComplete")
    }

    /// Drops a pairing that hasn't finished setup and goes back to the scan step.
    func scanAgain() {
        resumeAtScan = true
        unpair()
    }

    func unpair() {
        // Stop the client there is now: the task runs later, when `client`
        // may already be the next one (or nil), and the old one would keep
        // reconnecting with a pairing the gateway no longer knows.
        let old = client
        Task { await old?.retire() }
        client = nil
        eventsTask?.cancel()
        PairingStore.delete()
        pairing = nil
        line = LineState()
        connection = .offline(nil)
        assistant.reset()
    }

    // MARK: Gateway connection

    var helloMessage: JSON {
        var hello: [String: JSON] = ["t": "hello", "app": .string(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"),
                                     "os": .string("iOS \(ProcessInfo.processInfo.operatingSystemVersionString)"), "wants": ["calls", "messages", "ai"]]
        if let token = calls.voipToken {
            #if DEBUG
            let sandbox = true
            #else
            let sandbox = false
            #endif
            var push: [String: JSON] = ["voip": .string(token.hex), "topic": .string(Bundle.main.bundleIdentifier ?? ""), "sandbox": .bool(sandbox)]
            if let alertToken { push["alert"] = .string(alertToken.hex) }
            hello["push"] = .object(push)
        }
        return .object(hello)
    }

    func startClient() {
        guard let pairing else { return }
        #if DEBUG
        if AssistantDemo.stage != nil { return }
        #endif
        // Stop the client there is now: the task runs later, when `client`
        // may already be the next one (or nil), and the old one would keep
        // reconnecting with a pairing the gateway no longer knows.
        let old = client
        Task { await old?.retire() }
        eventsTask?.cancel()
        let c = GatewayClient(pairing: pairing, hello: helloMessage)
        client = c
        connection = .connecting
        eventsTask = Task { [weak self] in
            for await e in c.events {
                guard let self else { return }
                self.handle(e)
            }
        }
        Task { await c.start() }
    }

    func alertTokenChanged(_ token: Data) {
        alertToken = token
        pushTokenChanged()
    }

    func requestNotifications() {
        Task {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
            _ = await AVAudioApplication.requestRecordPermission()
            if CNContactStore.authorizationStatus(for: .contacts) == .notDetermined,
               (try? await CNContactStore().requestAccess(for: .contacts)) == true {
                reloadContacts()
            }
        }
    }

    func reloadContacts() {
        Task.detached(priority: .utility) {
            ContactNames.shared.reload()
            await MainActor.run { AppModel.shared.contactsRevision += 1 }
        }
    }

    func pushTokenChanged() {
        guard let client else { return }
        let h = helloMessage
        Task { await client.setHello(h) }
    }

    /// Makes sure a control session is up (used when a call is starting).
    func ensureConnected() async throws -> GatewayClient {
        if client == nil { startClient() }
        guard let client else { throw TransportError.closed }
        try await client.connectOnce()
        if UIApplication.shared.applicationState == .background { disconnectSoon() }
        return client
    }

    /// The app went to the background while it was connecting, or was woken up
    /// there: nothing else ends that session. Leaves time for what it is for.
    private func disconnectSoon() {
        if disconnecting == nil { disconnect(after: 20) }
    }

    /// The last call is over. In the background nothing else ends the session, and
    /// iOS suspends the app soon now; the end of the call still has to go out.
    func callsEnded() {
        guard UIApplication.shared.applicationState == .background else { return }
        disconnecting?.cancel()
        disconnect(after: 2)
    }

    private func disconnect(after seconds: Double) {
        disconnecting = Task {
            guard (try? await Task.sleep(for: .seconds(seconds))) != nil else { return }
            disconnecting = nil
            if UIApplication.shared.applicationState == .background { enteredBackground() }
        }
    }

    func send(_ m: JSON) {
        guard let client else { return }
        Task { try? await client.send(m) }
    }

    private func handle(_ e: GatewayEvent) {
        switch e {
        case .connected(let via):
            connection = .connected(via)
            calls.reconnected()
            send(["t": "msg.sync", "after": .number(Double(lastSeq))])
        case .disconnected(let why):
            connection = .offline(why)
        case .state(let s):
            line = s
            if let n = s.number, !n.isEmpty { UserDefaults.standard.set(n, forKey: "lineNumber") }
            assistant.gatewayReported(agent: s.agent)
        case .message(let m):
            store(m)
        case .messageBatch(let items, let last):
            items.forEach(store)
            if last > lastSeq { setLastSeq(last) }
        case .messageStatus(let id, let status, let error):
            if let i = messages.firstIndex(where: { $0.id == id.uuidString }) {
                messages[i].status = status == "sent" ? .sent : .failed
                messages[i].error = error
                saveMessages()
            }
        case .assistant(let m):
            assistant.handle(m)
        default:
            calls.handle(e)
        }
    }

    private func setLastSeq(_ s: Int64) {
        lastSeq = s
        UserDefaults.standard.set(s, forKey: "lastSeq")
        send(["t": "msg.ack", "seq": .number(Double(s))])
    }

    // MARK: Messages

    private func store(_ m: TextMessage) {
        let id = "in-\(m.seq)"
        if !messages.contains(where: { $0.id == id }) {
            messages.append(StoredMessage(id: id, peer: m.from, body: m.body, date: m.time, outgoing: false, status: .received, read: false))
            messages.sort { $0.date < $1.date }
            saveMessages()
        }
        if m.seq > lastSeq { setLastSeq(m.seq) }
    }

    func sendMessage(to peer: String, body: String) {
        guard peer.isPhoneNumber else { return }
        let id = UUID()
        messages.append(StoredMessage(id: id.uuidString, peer: peer, body: body, date: .now, outgoing: true, status: .sending, read: true))
        saveMessages()
        Task {
            do {
                let c = try await ensureConnected()
                try await c.send(["t": "msg.send", "id": .string(id.uuidString), "to": .string(PhoneFormat.dialString(peer)), "body": .string(body)])
            } catch {
                if let i = messages.firstIndex(where: { $0.id == id.uuidString }) {
                    messages[i].status = .failed
                    messages[i].error = String(localized: "Gateway not reachable")
                    saveMessages()
                }
            }
        }
    }

    func markRead(peer: String) {
        var changed = false
        for i in messages.indices where messages[i].peer.peerKey == peer.peerKey && !messages[i].read {
            messages[i].read = true
            changed = true
        }
        if changed { saveMessages() }
    }

    func deleteConversation(peer: String) {
        messages.removeAll { $0.peer.peerKey == peer.peerKey }
        saveMessages()
    }

    private func saveMessages() { messageFile.save(messages) }

    struct Thread: Identifiable, Hashable {
        var peer: String
        var last: StoredMessage
        var unread: Int
        var id: String { peer.peerKey }
    }

    var threads: [Thread] {
        Dictionary(grouping: messages, by: { $0.peer.peerKey }).compactMap { _, items in
            guard let last = items.max(by: { $0.date < $1.date }) else { return nil }
            return Thread(peer: last.peer, last: last, unread: items.filter { !$0.read }.count)
        }.sorted { $0.last.date > $1.last.date }
    }

    // MARK: Calls

    /// Places a call to a number written any way (national, international,
    /// with spaces or brackets): dialled as a phone of the line's country does.
    func dial(_ number: String) {
        let n = PhoneFormat.dialString(number.trimmingCharacters(in: .whitespaces))
        guard !n.isEmpty else { return }
        calls.startOutgoing(to: n)
    }

    /// A call started outside the app (Recents, a contact card, Siri). The
    /// intent is INStartCallIntent or one of the older INStartAudioCallIntent /
    /// INStartVideoCallIntent; all of them carry `contacts`.
    func handleStartCall(_ activity: NSUserActivity) {
        let intent = activity.interaction?.intent
        let contacts = intent?.value(forKey: "contacts") as? [INPerson]
        guard let handle = contacts?.first?.personHandle?.value, !handle.isEmpty else {
            HedyLog.log("start call (\(activity.activityType)): no number in the intent")
            return
        }
        HedyLog.log("start call (\(activity.activityType)) to \(handle)")
        dial(handle)
    }

    func addRecent(_ r: RecentCall) {
        recents.insert(r, at: 0)
        if recents.count > 500 { recents.removeLast(recents.count - 500) }
        recentsFile.save(recents)
    }

    func deleteRecents(_ ids: Set<UUID>) {
        recents.removeAll { ids.contains($0.id) }
        recentsFile.save(recents)
    }

    func clearRecents() {
        recents = []
        recentsFile.save(recents)
    }
}
