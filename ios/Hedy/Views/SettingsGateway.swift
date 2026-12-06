import HedyKit
import SwiftUI

/// Name, number, network, how this iPhone reaches the gateway, and unpairing.
/// Pushed from Settings and from the Keypad's status capsule.
struct GatewayDetailView: View {
    @Environment(AppModel.self) private var model
    @State private var confirmUnpair = false

    var body: some View {
        List {
            Section {
                LabeledContent("Name", value: model.gatewayName)
                if let n = model.line.number, !n.isEmpty {
                    LabeledContent("Phone Number", value: PhoneFormat.formatted(n))
                }
                if let a = model.line.access, !a.isEmpty {
                    LabeledContent("Network", value: networkName(a))
                }
                LabeledContent("Line") { LineValue() }
            }

            Section {
                LabeledContent("Connection") { ConnectionValue() }
                if let local = localAddress {
                    LabeledContent("Local Address", value: local)
                }
                if let relay = model.pairing?.relay?.host() {
                    LabeledContent("Relay Server", value: relay)
                }
            } footer: {
                Text("Calls and messages are end-to-end encrypted. The relay server can't read their content.")
            }

            if let id = model.deviceID {
                Section {
                    Text(verbatim: id)
                        .font(.body.monospaced())
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .textSelection(.enabled)
                        .accessibilityLabel(Text("Device ID"))
                } header: {
                    Text("Device ID")
                } footer: {
                    Text("The same as the device ID shown for this iPhone on the router's Hedy page.")
                }
            }

            Section {
                Button(role: .destructive) {
                    confirmUnpair = true
                } label: {
                    Text("Unpair").frame(maxWidth: .infinity)
                }
                .confirmationDialog("Unpair this gateway?", isPresented: $confirmUnpair, titleVisibility: .visible) {
                    Button("Unpair", role: .destructive) { model.unpair() }
                } message: {
                    Text("This iPhone will stop receiving calls and messages.")
                }
            }
        }
        .listStyle(.insetGrouped)
        // Rows come and go as the gateway reports its line.
        .animation(Motion.settle, value: model.line)
        .navigationTitle("Gateway")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// The gateway's addresses on the home network, without ports.
    private var localAddress: String? {
        guard let direct = model.pairing?.direct, !direct.isEmpty else { return nil }
        var hosts: [String] = []
        for h in direct where !hosts.contains(h.host) { hosts.append(h.host) }
        return hosts.joined(separator: ", ")
    }
}
