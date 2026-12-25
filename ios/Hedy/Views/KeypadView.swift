import ContactsUI
import HedyKit
import SwiftUI

/// The Keypad tab: the gateway's status in the nav row, the number as typed,
/// the dial pad and the call button.
struct KeypadView: View {
    @Environment(AppModel.self) private var model
    @State private var number = ""
    @State private var addingContact = false
    @State private var showGateway = false
    /// Bumped on each tap of the call button, to bounce its glyph.
    @State private var callTaps = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                let s = scale(for: geo.size.height)
                VStack(spacing: 0) {
                    display
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .padding(.bottom, 30 * s)
                    DialPad(scale: s, press: append) { typePlus() }
                    callRow(scale: s)
                        .padding(.top, Theme.Keypad.rowGap * s)
                        .padding(.bottom, 24 * s)
                }
                .frame(maxWidth: .infinity)
            }
            .sensoryFeedback(.selection, trigger: number)
            // In the content, not a toolbar item: the bar sizes its items once,
            // so a longer status ("Home · Relay" after "Offline") overflowed the
            // capsule. Here the capsule follows its text, animated.
            .safeAreaInset(edge: .top, spacing: 0) {
                Button { showGateway = true } label: {
                    GatewayStatusLabel()
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .tint(.primary)
                .fixedSize()
                .frame(maxWidth: .infinity, minHeight: Theme.navRow)
                .padding(.horizontal, Theme.margin)
                .animation(Motion.settle, value: model.connection)
                .animation(Motion.settle, value: model.gatewayName)
            }
            .toolbarVisibility(.hidden, for: .navigationBar)
            .navigationDestination(isPresented: $showGateway) { GatewayDetailView() }
            .onChange(of: model.dialRequest, initial: true) { _, n in
                if let n { number = n; model.dialRequest = nil }
            }
            .sheet(isPresented: $addingContact) {
                NewContactView(number: number) { addingContact = false }
                    .ignoresSafeArea()
            }
        }
    }

    /// Shrinks the pad on short screens (and with the call bar showing) so the
    /// number keeps at least two lines of room above it.
    private func scale(for height: CGFloat) -> CGFloat {
        let pad = 4 * Theme.Keypad.key + 3 * Theme.Keypad.rowGap   // keys
            + Theme.Keypad.rowGap + Theme.Keypad.key + 24           // call row
        let display: CGFloat = 96
        return min(1, max(0.7, (height - display) / pad))
    }

    /// The number as typed, then the contact it belongs to or "Add Number".
    private var display: some View {
        VStack(spacing: 6) {
            Text(verbatim: number.isEmpty ? " " : number)
                .font(.system(size: 38))
                .tracking(0.4)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .truncationMode(.head)
                .contentTransition(.numericText())
                .padding(.horizontal, Theme.margin)
                .contextMenu {
                    Button("Paste", systemImage: "doc.on.clipboard") {
                        if let s = UIPasteboard.general.string { number = s.phoneKey }
                    }
                    if !number.isEmpty {
                        Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = number }
                    }
                }
            Group {
                if number.isEmpty {
                    Text(verbatim: " ").accessibilityHidden(true)
                } else if let name = contactName {
                    Text(verbatim: name).foregroundStyle(.secondary)
                } else {
                    Button("Add Number") { addingContact = true }
                }
            }
            .font(.body)
            .lineLimit(1)
            .padding(.horizontal, Theme.margin)
        }
    }

    /// "Name · mobile" for a number in the address book.
    private var contactName: String? {
        let _ = model.contactsRevision
        guard number.filter(\.isNumber).count >= 6, let name = ContactNames.shared.name(for: number) else { return nil }
        guard let label = ContactNames.shared.label(for: number), !label.isEmpty else { return name }
        return "\(name) · \(label)"
    }

    private func callRow(scale s: CGFloat) -> some View {
        let key = Theme.Keypad.key * s
        return HStack(spacing: Theme.Keypad.columnGap * s) {
            Color.clear.frame(width: key, height: key)

            Button {
                callTaps += 1
                if number.isEmpty {
                    // As in the Phone app: an empty keypad recalls the last number dialled.
                    if let last = model.recents.first(where: { $0.outgoing })?.peer {
                        withAnimation(Motion.respond) { number = last }
                    }
                } else {
                    model.dial(number)
                }
            } label: {
                Image(systemName: "phone.fill")
                    .font(.system(size: 34 * s))
                    .symbolEffect(.bounce, value: callTaps)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .callCircleStyle(.green, size: key)
            .disabled(model.calls.active.map { $0.listensTo == nil } ?? false)
            .sensoryFeedback(.impact(weight: .medium), trigger: callTaps)
            .accessibilityLabel("Call")

            // Delete scales and blurs in with the first digit, and out with the last.
            ZStack {
                if !number.isEmpty {
                    Button {
                        if !number.isEmpty { withAnimation(Motion.respond) { _ = number.removeLast() } }
                    } label: {
                        Image(systemName: "delete.backward.fill")
                            .font(.system(size: 26 * s))
                            .frame(width: key, height: key)
                            .contentShape(.circle)
                    }
                    .buttonStyle(.borderless)
                    .tint(Color(.systemGray))
                    .simultaneousGesture(LongPressGesture().onEnded { _ in withAnimation(Motion.respond) { number = "" } })
                    .accessibilityLabel("Delete")
                    .transition(reduceMotion ? AnyTransition.opacity
                                : AnyTransition(.blurReplace).combined(with: .scale(scale: 0.6)))
                }
            }
            .frame(width: key, height: key)
        }
    }

    private func append(_ s: String) {
        withAnimation(Motion.respond) { number += s }
    }

    /// Holding 0: the 0 it typed becomes +.
    private func typePlus() {
        withAnimation(Motion.respond) {
            if number.hasSuffix("0") { number.removeLast() }
            number += "+"
        }
    }
}

/// "● Home · Direct": the gateway and how Hedy reaches it.
private struct GatewayStatusLabel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let (path, color) = status
        let name = model.gatewayName
        let connecting = if case .connecting = model.connection { true } else { false }
        HStack(spacing: 8) {
            Image(systemName: "circle.fill")
                .font(.system(size: 8))
                .foregroundStyle(color)
                .symbolEffect(.pulse, options: .repeat(.continuous), isActive: connecting)
            Text(verbatim: name.isEmpty ? path : "\(name) · \(path)")
                .lineLimit(1)
                .contentTransition(.interpolate)
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(.primary)
        .animation(Motion.settle, value: path)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: name.isEmpty ? path : "\(name), \(path)"))
    }

    private var status: (String, Color) {
        switch model.connection {
        case .connected(let via):
            (String(localized: via.hasPrefix("relay") ? "Relay" : "Direct"), .green)
        case .connecting:
            (String(localized: "Connecting…"), .orange)
        case .offline:
            (String(localized: "Offline"), Color(.systemGray))
        }
    }
}

/// The system's new-contact form with the typed number filled in.
private struct NewContactView: UIViewControllerRepresentable {
    let number: String
    let done: () -> Void

    func makeUIViewController(context: Context) -> UINavigationController {
        let contact = CNMutableContact()
        contact.phoneNumbers = [CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: number))]
        let vc = CNContactViewController(forNewContact: contact)
        vc.delegate = context.coordinator
        return UINavigationController(rootViewController: vc)
    }

    func updateUIViewController(_ vc: UINavigationController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(done: done) }

    final class Coordinator: NSObject, CNContactViewControllerDelegate {
        let done: () -> Void
        init(done: @escaping () -> Void) { self.done = done }
        func contactViewController(_ vc: CNContactViewController, didCompleteWith contact: CNContact?) {
            MainActor.assumeIsolated {
                AppModel.shared.reloadContacts()
                done()
            }
        }
    }
}
