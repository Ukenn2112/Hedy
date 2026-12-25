import HedyKit
import Intents
import SwiftUI
import UserNotifications

@main
struct HedyApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var scenePhase
    private let model = AppModel.shared

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .onOpenURL { model.open($0) }
                // Calling back from the Phone app's Recents or a contact card. Recents
                // can still deliver the older audio/video call intents instead of
                // INStartCallIntent, so all three start the call.
                .onContinueUserActivity("INStartCallIntent") { model.handleStartCall($0) }
                .onContinueUserActivity("INStartAudioCallIntent") { model.handleStartCall($0) }
                .onContinueUserActivity("INStartVideoCallIntent") { model.handleStartCall($0) }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { model.becameActive() }
            if phase == .background { model.enteredBackground() }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // PushKit must be registered at every launch, including background launches
        // for an incoming call.
        MainActor.assumeIsolated { AppModel.shared.launch() }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let reply = UNTextInputNotificationAction(identifier: "reply", title: String(localized: "Reply"), options: [],
                                                  textInputButtonTitle: String(localized: "Send"), textInputPlaceholder: String(localized: "Text Message"))
        let callBack = UNNotificationAction(identifier: "call", title: String(localized: "Call Back"), options: [.foreground])
        // Unlocked, as an answer can allow something personal to be told.
        let answer = UNTextInputNotificationAction(identifier: "ai-reply", title: String(localized: "Answer"), options: [.authenticationRequired],
                                                   textInputButtonTitle: String(localized: "Send"), textInputPlaceholder: String(localized: "Your answer"))
        center.setNotificationCategories([
            UNNotificationCategory(identifier: "message", actions: [reply, callBack], intentIdentifiers: []),
            UNNotificationCategory(identifier: "missed-call", actions: [callBack], intentIdentifiers: []),
            // Neither has an action that places a call: that takes the confirmation in the app.
            UNNotificationCategory(identifier: "AI_QUESTION", actions: [answer], intentIdentifiers: []),
            UNNotificationCategory(identifier: "AI_RESULT", actions: [], intentIdentifiers: []),
        ])
        application.registerForRemoteNotifications()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        MainActor.assumeIsolated { AppModel.shared.alertTokenChanged(deviceToken) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {}

    // Both run on the main actor: UIKit takes their completion (called when the
    // async method returns) on the main thread only, and aborted when a
    // nonisolated version returned on a background thread (tapping a
    // notification crashed the app at launch, build 5 on iOS 27.2).
    @MainActor
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let content = notification.request.content
        if let pairing = AppModel.shared.pairing, let push = AssistantPush(userInfo: content.userInfo, pairing: pairing) {
            return await AppModel.shared.assistant.presentation(of: push)
        }
        return [.banner, .sound, .list]
    }

    @MainActor
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let content = response.notification.request.content
        if content.categoryIdentifier.hasPrefix("AI_") { return await assistantNotification(response) }
        let peer = content.userInfo["peer"] as? String ?? ""
        let text = (response as? UNTextInputNotificationResponse)?.userText
        let action = response.actionIdentifier
        switch action {
        case "reply": if let text, !peer.isEmpty { AppModel.shared.sendMessage(to: peer, body: text) }
        case "call": if !peer.isEmpty { AppModel.shared.dial(peer) }
        default: AppModel.shared.openThread = peer.isEmpty ? nil : peer
        }
        // Give the reply a moment to leave while we are running in the background.
        if action == "reply" { try? await Task.sleep(for: .seconds(4)) }
    }

    /// Sends the answer, or opens the call.
    @MainActor
    private func assistantNotification(_ response: UNNotificationResponse) async {
        let model = AppModel.shared
        let info = response.notification.request.content.userInfo
        let push = model.pairing.flatMap { AssistantPush(userInfo: info, pairing: $0) }
        guard response.actionIdentifier == "ai-reply" else {
            if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
                model.openTab = "assistant"
                model.openJob = push?.job ?? info["job"] as? String
            }
            return
        }
        guard let text = (response as? UNTextInputNotificationResponse)?.userText.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return }
        // Without `push` it is from a gateway the app is no longer paired with.
        guard let push else { return await model.assistant.warnNotAnswered(info["job"] as? String) }
        await model.assistant.answer(push, text)
        // Ends the session that was opened for the answer.
        if UIApplication.shared.applicationState == .background { model.enteredBackground() }
    }
}
