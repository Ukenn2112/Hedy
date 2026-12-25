import HedyKit
import SwiftUI

/// Laid out like the Settings app: an account-style card for the gateway, then
/// grouped rows with coloured icons.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    @ScaledMetric(relativeTo: .title3) private var gatewayIcon: CGFloat = 56

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink {
                        GatewayDetailView()
                    } label: {
                        gatewayCard
                            .entrance(0)
                    }
                }

                Section {
                    SettingsRow(icon: "antenna.radiowaves.left.and.right", color: .green, title: "Connection",
                                active: connecting) { ConnectionValue() }
                    SettingsRow(icon: "simcard.fill", color: .green, title: "Line") { LineValue() }
                    if let access = model.line.access, !access.isEmpty {
                        SettingsRow(icon: "cellularbars", color: .green, title: "Network") {
                            Text(networkName(access)).foregroundStyle(.secondary)
                                .contentTransition(.opacity)
                        }
                    }
                }

                Section {
                    NavigationLink {
                        RecordingSettingsView()
                    } label: {
                        SettingsRow(icon: "waveform", color: .red, title: "Call Recording") {
                            Text(model.recordings.mode == .automatic ? "Automatic" : "Manual").foregroundStyle(.secondary)
                                .contentTransition(.opacity)
                        }
                    }
                }

                if model.assistant.isShown {
                    Section {
                        NavigationLink {
                            AssistantProfileView()
                        } label: {
                            SettingsRow(icon: "person.wave.2.fill", color: .indigo, title: "Assistant") {
                                Text(verbatim: model.assistant.state.profile?.name ?? "").foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                }

                Section {
                    Button {
                        open(UIApplication.openDefaultApplicationsSettingsURLString)
                    } label: {
                        SettingsRow(icon: "phone.fill", color: .green, title: "Default Calling App") { OpensSettings() }
                    }
                    Button {
                        open(UIApplication.openNotificationSettingsURLString)
                    } label: {
                        SettingsRow(icon: "bell.fill", color: .red, title: "Notifications") { OpensSettings() }
                    }
                    Button {
                        open(UIApplication.openSettingsURLString)
                    } label: {
                        SettingsRow(icon: "hand.raised.fill", color: .gray, title: "Permissions") { OpensSettings() }
                    }
                } footer: {
                    Text("Version \(version)")
                        .frame(maxWidth: .infinity)
                        .multilineTextAlignment(.center)
                        .padding(.top, 8)
                }
                .tint(.primary)
            }
            .listStyle(.insetGrouped)
            .animation(Motion.settle, value: model.line.access)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var connecting: Bool { model.connection == .connecting }

    /// Black circle with the gateway's antenna, its name and the line's number.
    /// The antenna's waves run while the app is connecting.
    private var gatewayCard: some View {
        HStack(spacing: 12) {
            Image(systemName: "antenna.radiowaves.left.and.right")
                .font(.system(size: gatewayIcon * 0.46, weight: .medium))
                .foregroundStyle(Color(.systemBackground))
                .symbolEffect(.variableColor.iterative, isActive: connecting)
                .frame(width: gatewayIcon, height: gatewayIcon)
                .background(Color.primary, in: .circle)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.gatewayName.isEmpty ? String(localized: "Gateway") : model.gatewayName)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .contentTransition(.numericText())
            }
        }
        .animation(Motion.settle, value: subtitle)
        .padding(.vertical, 3)
        .padding(.leading, -4)
    }

    private var subtitle: String {
        if let n = model.line.number, !n.isEmpty { return PhoneFormat.formatted(n) }
        return String(localized: "Gateway")
    }

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    private func open(_ s: String) {
        if let url = URL(string: s) { openURL(url) }
    }
}

/// "Registered" in green or "Not registered" in red.
struct LineValue: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let registered = model.line.registered
        Text(registered ? "Registered" : "Not registered")
            .foregroundStyle(registered ? .green : .red)
            .lineLimit(1)
            .contentTransition(.opacity)
            .animation(Motion.settle, value: registered)
    }
}

/// The trailing chevron of a row that opens the Settings app.
private struct OpensSettings: View {
    var body: some View {
        Image(systemName: "chevron.forward")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
    }
}

/// "3GPP-NR-FDD" → "5G", as the status bar says it.
func networkName(_ access: String) -> String {
    if access.contains("NR") { return "5G" }
    if access.contains("E-UTRAN") { return "LTE" }
    if access.contains("UTRAN") { return "3G" }
    return access
}
