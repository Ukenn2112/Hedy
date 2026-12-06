import AVFoundation
import Contacts
import HedyKit
import SwiftUI
import UserNotifications

/// Steps 4–8 after pairing: the paired gateway (Continue only once it
/// answers; back or "Scan Again" drop the pairing and return to the scan
/// step), then one permission per step (each "Continue" asks the system, then
/// moves on), then the default calling app.
struct SetupView: View {
    enum Step: Hashable { case notifications, microphone, contacts, defaultApp }
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var path: [Step] = []

    var body: some View {
        NavigationStack(path: $path) {
            PairedStep(scanAgain: scanAgain) { path.append(.notifications) }
                .navigationDestination(for: Step.self) { step in
                    switch step {
                    case .notifications:
                        PermissionStep(step: 4, glyph: "bell", accent: .wiggle, title: "Call and Message Notifications",
                                       message: "When Hedy isn't open, you can still answer calls and reply to messages from notifications.",
                                       ask: Self.askNotifications) { path.append(.microphone) }
                    case .microphone:
                        PermissionStep(step: 5, glyph: "mic", accent: .breathe, title: "Microphone",
                                       message: "Hedy uses the microphone during calls. Calls are recorded only after you tap Record.",
                                       ask: Self.askMicrophone) { path.append(.contacts) }
                    case .contacts:
                        PermissionStep(step: 6, glyph: "person.crop.circle", accent: .bounce, title: "Contacts",
                                       message: "Hedy uses your contacts to show names in Recents and Messages. Contact data is used only on this iPhone.",
                                       ask: askContacts) { path.append(.defaultApp) }
                    case .defaultApp:
                        DefaultAppStep(done: finish)
                    }
                }
        }
    }

    private func scanAgain() {
        model.scanAgain()
        dismiss() // closes the development preview; nothing to dismiss otherwise
    }

    private func finish() {
        model.finishSetup()
        dismiss() // closes the development preview; nothing to dismiss otherwise
    }

    // Each asks only while undecided, so "Continue" moves straight on otherwise.

    private static func askNotifications() async {
        let center = UNUserNotificationCenter.current()
        guard await center.notificationSettings().authorizationStatus == .notDetermined else { return }
        _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
    }

    private static func askMicrophone() async {
        guard AVAudioApplication.shared.recordPermission == .undetermined else { return }
        _ = await AVAudioApplication.requestRecordPermission()
    }

    private func askContacts() async {
        if CNContactStore.authorizationStatus(for: .contacts) == .notDetermined {
            _ = try? await CNContactStore().requestAccess(for: .contacts)
        }
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized, .limited: model.reloadContacts()
        default: break
        }
    }
}

// MARK: - 4 Paired

/// The gateway from the pairing link: connecting to it, connected, or not
/// reachable. Setup goes on only once it has answered.
private struct PairedStep: View {
    @Environment(AppModel.self) private var model
    let scanAgain: () -> Void
    let next: () -> Void

    private enum Phase { case connecting, connected, failed }

    private var phase: Phase {
        switch model.connection {
        case .connected: .connected
        case .connecting: .connecting
        case .offline: .failed
        }
    }

    var body: some View {
        let phase = phase
        OnboardingPage(step: 3, glyph: glyph(phase), accent: accent(phase), title: title(phase), message: message(phase)) {
            HairlineList {
                ValueRow(title: "Gateway") { Text(verbatim: model.gatewayName) }
                if phase == .connected {
                    if let id = model.deviceID {
                        ValueRow(title: "Device ID") {
                            Text(verbatim: id)
                                .font(.callout.monospaced())
                                .lineLimit(1)
                                .minimumScaleFactor(0.5)
                                .textSelection(.enabled)
                        }
                    }
                    if let number = model.line.number, !number.isEmpty {
                        ValueRow(title: "Phone Number") { Text(verbatim: PhoneFormat.formatted(number)) }
                    }
                    ValueRow(title: "Line") {
                        if model.line.registered {
                            Text("Registered").foregroundStyle(.green)
                        } else {
                            Text("Not registered")
                        }
                    }
                }
                ValueRow(title: "Connection") {
                    switch model.connection {
                    case .connected(let via): Text(PhoneFormat.pathName(via))
                    case .connecting: Text("Connecting…")
                    case .offline: Text("Not connected")
                    }
                }
            }
        } actions: {
            switch phase {
            case .connecting:
                // Continue, waiting: a spinner in its place until the gateway answers.
                Button {} label: {
                    ProgressView()
                        .tint(Color(.systemBackground))
                        .primaryActionLabel()
                }
                .primaryActionStyle()
                .disabled(true)
                .accessibilityLabel(Text("Connecting…"))
                .transition(.blurReplace)
                scanAgainButton
            case .connected:
                Button(action: next) {
                    Text("Continue").primaryActionLabel()
                }
                .primaryActionStyle()
                .transition(.blurReplace)
                EmptySecondarySlot()
            case .failed:
                Button(action: model.startClient) {
                    Text("Try Again").primaryActionLabel()
                }
                .primaryActionStyle()
                .transition(.blurReplace)
                scanAgainButton
            }
        }
        .animation(Motion.settle, value: phase)
        .sensoryFeedback(.error, trigger: phase) { _, new in new == .failed }
        .toolbar {
            // The step is the root of SetupView's stack, so there is no system
            // back button: this one leads back to the scan step.
            ToolbarItem(placement: .topBarLeading) {
                Button("Back", systemImage: "chevron.backward", action: scanAgain)
            }
        }
    }

    private func glyph(_ phase: Phase) -> String {
        switch phase {
        case .connecting: "antenna.radiowaves.left.and.right"
        case .connected: "checkmark.circle"
        case .failed: "exclamationmark.circle"
        }
    }

    private func accent(_ phase: Phase) -> GlyphAccent {
        switch phase {
        case .connecting: .working
        case .connected: .success
        case .failed: .none
        }
    }

    private func title(_ phase: Phase) -> LocalizedStringResource {
        let name = model.gatewayName
        return switch phase {
        case .connecting: "Connecting to “\(name)”…"
        case .connected: "Paired with “\(name)”"
        case .failed: "Can't Connect to “\(name)”"
        }
    }

    private func message(_ phase: Phase) -> LocalizedStringResource {
        switch phase {
        case .connecting: "This can take a few seconds."
        case .connected: "You can now make calls and send messages with this number."
        case .failed: "Make sure Hedy is turned on on your router and this iPhone is connected to the internet. If the QR code on the router page has changed, scan it again."
        }
    }

    private var scanAgainButton: some View {
        Button("Scan Again", action: scanAgain)
            .secondaryActionStyle()
    }
}

// MARK: - 5–7 Permissions

private struct PermissionStep: View {
    let step: Int
    let glyph: String
    let accent: GlyphAccent
    let title: LocalizedStringResource
    let message: LocalizedStringResource
    /// Shows the system alert if the permission is undecided.
    let ask: () async -> Void
    let next: () -> Void
    @State private var asking = false

    var body: some View {
        OnboardingPage(step: step, glyph: glyph, accent: accent, title: title, message: message) {
            EmptyView()
        } actions: {
            Button(action: askThenContinue) {
                // The title keeps the label's size while the spinner shows.
                ZStack {
                    Text("Continue")
                        .opacity(asking ? 0 : 1)
                        .blur(radius: asking ? 4 : 0)
                    if asking {
                        ProgressView()
                            .tint(Color(.systemBackground))
                            .transition(.blurReplace)
                    }
                }
                .primaryActionLabel()
                .animation(Motion.respond, value: asking)
            }
            .primaryActionStyle()
            .disabled(asking)
            EmptySecondarySlot()
        }
    }

    private func askThenContinue() {
        asking = true
        Task {
            await ask()
            asking = false
            next()
        }
    }
}

// MARK: - 8 Default calling app

private struct DefaultAppStep: View {
    @Environment(\.openURL) private var openURL
    let done: () -> Void

    var body: some View {
        OnboardingPage(step: 7, glyph: "phone", accent: .wiggle, title: "Default Calling App",
                       message: "After you set Hedy as your default calling app, tapping a phone number in other apps uses Hedy.") {
            HairlineList {
                Text("Settings > Apps > Default Apps > Calling")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        } actions: {
            Button {
                if let url = URL(string: UIApplication.openDefaultApplicationsSettingsURLString) { openURL(url) }
            } label: {
                Text("Open Settings").primaryActionLabel()
            }
            .primaryActionStyle()
            Button("Done", action: done)
                .secondaryActionStyle()
        }
    }
}
