import HedyKit
import Intents
import UserNotifications

/// Decrypts SMS, missed-call and assistant pushes (protocol §7 and §9.1); Apple and the relay only see ciphertext.
final class NotificationService: UNNotificationServiceExtension {
    private var handler: ((UNNotificationContent) -> Void)?
    private var content: UNMutableNotificationContent?

    override func didReceive(_ request: UNNotificationRequest, withContentHandler handler: @escaping (UNNotificationContent) -> Void) {
        self.handler = handler
        let c = (request.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
        content = c
        var result: UNNotificationContent = c
        defer { handler(result) }
        guard let pairing = SharedPairing.load(), let h = request.content.userInfo["h"] as? String, let box = Data(base64URL: h),
              let plain = try? PushBox.open(box, psk: pairing.psk, deviceID: pairing.deviceID), let j = JSON.decode(plain) else { return }
        if let push = AssistantPush(j) { return Self.show(push, in: c) }
        let from = j["from"]?.string ?? ""
        // Shown as the Phone app writes it (`070 1234 5678` at home); kept as sent for matching.
        let home = PhoneNumber.home(line: nil)
        let shown = PhoneNumber(from, home: home).display(home: home)
        c.threadIdentifier = from.isEmpty ? "unknown" : from
        switch j["t"]?.string {
        case "msg":
            c.title = from.isEmpty ? String(localized: "Unknown") : ContactNames.shared.name(for: from) ?? shown
            c.body = j["body"]?.string ?? ""
            c.categoryIdentifier = "message"
            c.userInfo["peer"] = from
            if let styled = Self.communication(c, from: from, shown: shown) { result = styled }
        case "missed":
            c.title = String(localized: "Missed call")
            c.body = from.isEmpty ? String(localized: "Unknown") : ContactNames.shared.name(for: from) ?? shown
            c.categoryIdentifier = "missed-call"
            c.userInfo["peer"] = from
        default:
            break
        }
    }

    /// The assistant's question, or what came of a call: its summary, or in
    /// words why it ended without one.
    private static func show(_ push: AssistantPush, in c: UNMutableNotificationContent) {
        if !push.title.isEmpty { c.title = push.title }
        c.body = push.isQuestion || !AssistantEnding.isCode(push.body) ? push.body : AssistantEnding(reason: push.body).text
        c.categoryIdentifier = push.isQuestion ? "AI_QUESTION" : "AI_RESULT"
        c.threadIdentifier = push.job
    }

    /// Shows a message as a communication notification: the sender's name and
    /// photo, grouped as a conversation (needs the Communication Notifications
    /// entitlement on the app).
    private static func communication(_ c: UNNotificationContent, from: String, shown: String) -> UNNotificationContent? {
        guard !from.isEmpty else { return nil }
        let name = ContactNames.shared.name(for: from)
        let image = ContactNames.shared.thumbnail(for: from).map { INImage(imageData: $0) }
        let sender = INPerson(personHandle: INPersonHandle(value: from, type: .phoneNumber), nameComponents: nil,
                              displayName: name ?? shown, image: image,
                              contactIdentifier: ContactNames.shared.identifier(for: from), customIdentifier: from)
        let intent = INSendMessageIntent(recipients: nil, outgoingMessageType: .outgoingMessageText, content: c.body,
                                         speakableGroupName: nil, conversationIdentifier: from, serviceName: nil,
                                         sender: sender, attachments: nil)
        if let image { intent.setImage(image, forParameterNamed: \.sender) }
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .incoming
        interaction.donate(completion: nil)
        return try? c.updating(from: intent)
    }

    override func serviceExtensionTimeWillExpire() {
        if let handler, let content { handler(content) }
    }
}
