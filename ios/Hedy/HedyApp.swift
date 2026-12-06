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
        center.setNotificationCategories([
            UNNotificationCategory(identifier: "message", actions: [reply, callBack], intentIdentifiers: []),
            UNNotificationCategory(identifier: "missed-call", actions: [callBack], intentIdentifiers: []),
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
        [.banner, .sound, .list]
    }

    @MainActor
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let peer = response.notification.request.content.userInfo["peer"] as? String ?? ""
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
}
