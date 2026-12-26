import HedyKit
import SwiftUI

/// One conversation (D09): bubbles bottom-anchored under a centred avatar,
/// a call button, and the composer floating above the keyboard.
struct ConversationView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let peer: String
    @State private var draft = ""
    @State private var position = ScrollPosition(edge: .bottom)

    private var items: [StoredMessage] { model.messages.filter { $0.peer.peerKey == peer.peerKey } }

    var body: some View {
        let items = self.items
        let lastOutgoing = items.lastIndex(where: \.outgoing)
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { i, m in
                    let prev = i > 0 ? items[i - 1] : nil
                    let next = i + 1 < items.count ? items[i + 1] : nil
                    let newSection = prev.map { m.date.timeIntervalSince($0.date) > 3600 } ?? true
                    if newSection {
                        TimeHeader(date: m.date)
                            .padding(.top, i == 0 ? 0 : 18)
                            .padding(.bottom, 8)
                    }
                    // Consecutive messages in one direction within a minute form a
                    // group: 2 pt apart, the corners between them on the sender's
                    // side drawn small.
                    let joinedAbove = !newSection && prev.map { Self.joined($0, m) } ?? false
                    let joinedBelow = next.map { Self.joined(m, $0) } ?? false
                    // The last outgoing message reports a failure in the status line.
                    // Nothing can be sent to a sender's name.
                    let again: (() -> Void)? = peer.isPhoneNumber ? { retry(m) } : nil
                    Bubble(message: m, joinedAbove: joinedAbove, joinedBelow: joinedBelow,
                           marksFailure: i != lastOutgoing, retry: again)
                    .padding(.top, i == 0 || newSection ? 0 : (joinedAbove ? 2 : 10))
                    .transition(bubbleTransition(outgoing: m.outgoing))
                    if i == lastOutgoing {
                        DeliveryStatus(message: m, retry: again)
                            .transition(.opacity)
                    }
                }
            }
            // New bubbles rise in from the composer (or the leading edge).
            .animation(Motion.settle, value: items.count)
            .padding(.horizontal, Theme.margin)
            .padding(.top, 34) // clears the name capsule under the bar
            .padding(.bottom, 14)
        }
        .scrollPosition($position)
        .defaultScrollAnchor(.bottom)
        .scrollDismissesKeyboard(.interactively)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                ConversationHeader(peer: peer)
            }
            .sharedBackgroundVisibility(.hidden)
            if peer.isPhoneNumber {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Call", systemImage: "phone.fill") { model.dial(peer) }
                }
            }
        }
        .toolbar(.hidden, for: .tabBar)
        .safeAreaBar(edge: .bottom) {
            if peer.isPhoneNumber {
                Composer(draft: $draft) { send($0) }
            } else {
                Text("You can't reply to this sender.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, minHeight: Theme.navRow)
                    .padding(.horizontal, Theme.margin)
                    .padding(.vertical, 8)
            }
        }
        .onAppear { model.markRead(peer: peer) }
        .onChange(of: items.count) { model.markRead(peer: peer) }
    }

    /// A new bubble grows from its tail as it rises; removal only fades.
    private func bubbleTransition(outgoing: Bool) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .scale(scale: 0.6, anchor: outgoing ? .bottomTrailing : .bottomLeading)
                .combined(with: .offset(y: 20))
                .combined(with: .opacity),
            removal: .opacity
        )
    }

    private static func joined(_ a: StoredMessage, _ b: StoredMessage) -> Bool {
        a.outgoing == b.outgoing && b.date.timeIntervalSince(a.date) < 60
    }

    private func send(_ body: String) {
        withAnimation(Motion.settle) {
            model.sendMessage(to: peer, body: body)
            position.scrollTo(edge: .bottom)
        }
    }

    /// Sends the body again as a new message. AppModel has no API to remove or
    /// resend a stored message, so the failed one stays in the conversation.
    private func retry(_ m: StoredMessage) {
        send(m.body)
    }
}

// MARK: - Header

/// The avatar centred in the navigation bar with the name in a small glass
/// capsule under it, as Messages shows it. Tapping it switches between the
/// contact's name and the number.
private struct ConversationHeader: View {
    let peer: String
    @State private var showsNumber = false

    /// Something else to show than the name: the number of a contact.
    private var hasNumber: Bool { ContactNames.shared.name(for: peer) != nil }

    var body: some View {
        // A plain view with a tap gesture rather than a Button or Menu: those get
        // the bar's glass platter around the whole avatar.
        VStack(spacing: 4) {
            Avatar(peer: peer, size: 44)
            HStack(spacing: 3) {
                Text(showsNumber && hasNumber ? PhoneFormat.formatted(peer) : PhoneFormat.sender(peer))
                    .lineLimit(1)
                    .contentTransition(.opacity)
                if peer.isPhoneNumber {
                    Image(systemName: "chevron.forward")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                }
            }
            .font(.footnote.weight(.semibold))
            .padding(.horizontal, 10)
            .frame(minHeight: 22)
            .glassEffect(.regular.interactive(), in: .capsule)
        }
        .contentShape(.rect)
        .onTapGesture { withAnimation(Motion.respond) { showsNumber.toggle() } }
        // The avatar sits in the bar's 44 pt row; the capsule hangs below it.
        .offset(y: 13)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(PhoneFormat.sender(peer)))
        .accessibilityValue(hasNumber ? Text(PhoneFormat.formatted(peer)) : Text(verbatim: ""))
        .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - Bubbles

/// "Today 13:58" with the day in bold, as Messages separates conversations.
private struct TimeHeader: View {
    let date: Date

    var body: some View {
        Text(label)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
    }

    private var label: AttributedString {
        var s = AttributedString(day)
        s.font = .caption.weight(.semibold)
        s += AttributedString(" " + date.formatted(.dateTime.hour().minute()))
        return s
    }

    private var day: String {
        let cal = Calendar.current
        if cal.isDateInToday(date) || cal.isDateInYesterday(date) {
            let f = RelativeDateTimeFormatter()
            f.dateTimeStyle = .named
            return f.localizedString(from: DateComponents(day: cal.isDateInToday(date) ? 0 : -1)).localizedCapitalized
        }
        if let days = cal.dateComponents([.day], from: cal.startOfDay(for: date), to: cal.startOfDay(for: .now)).day, days < 7 {
            return date.formatted(.dateTime.weekday(.wide))
        }
        return date.formatted(.dateTime.month().day().weekday())
    }
}

private struct Bubble: View {
    let message: StoredMessage
    let joinedAbove: Bool
    let joinedBelow: Bool
    let marksFailure: Bool
    let retry: (() -> Void)?

    private var outgoing: Bool { message.outgoing }
    private var failed: Bool { message.status == .failed }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            if outgoing { Spacer(minLength: 0) }
            Text(message.body)
                .font(.body)
                .foregroundStyle(outgoing ? Color(.systemBackground) : Color(.label))
                .padding(.horizontal, 13)
                .padding(.vertical, 8)
                .background(outgoing ? Color(.label) : Color(.systemGray5), in: shape)
                .contentShape(.contextMenuPreview, shape)
                .contextMenu {
                    Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = message.body }
                    if failed, let retry {
                        Button("Try Again", systemImage: "arrow.clockwise", action: retry)
                    }
                }
                // Bubbles take at most 72 % of the column, as in the mockup.
                .containerRelativeFrame(.horizontal, alignment: outgoing ? .trailing : .leading) { w, _ in
                    (w - 2 * Theme.margin) * 0.72
                }
                .fixedSize(horizontal: false, vertical: true)
            if failed && marksFailure, let retry {
                RetryButton(retry: retry)
                    .accessibilityHint(Text(message.error ?? String(localized: "Not Delivered")))
                    .transition(.scale.combined(with: .opacity))
            }
            if !outgoing { Spacer(minLength: 0) }
        }
        .animation(Motion.respond, value: failed)
    }

    /// Full radius, except the sender-side corners shared with the bubble above
    /// or below in the same group.
    private var shape: UnevenRoundedRectangle {
        let big: CGFloat = 18, small: CGFloat = 4
        let top = joinedAbove ? small : big, bottom = joinedBelow ? small : big
        return UnevenRoundedRectangle(
            topLeadingRadius: outgoing ? big : top,
            bottomLeadingRadius: outgoing ? big : bottom,
            bottomTrailingRadius: outgoing ? bottom : big,
            topTrailingRadius: outgoing ? top : big,
            style: .continuous
        )
    }
}

/// The red mark beside a failed bubble: sends it again. It bounces once as it
/// appears.
private struct RetryButton: View {
    let retry: () -> Void
    @State private var appeared = false

    var body: some View {
        Button(action: retry) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.title3)
                .symbolEffect(.bounce, value: appeared)
                .frame(width: 30, height: 44)
        }
        .buttonStyle(.borderless)
        .tint(.red)
        .onAppear { appeared = true }
        .accessibilityLabel("Try Again")
    }
}

/// Under the last outgoing message: "Delivered", "Sending…", or "Not Delivered"
/// in red with a way to send it again. A change of state cross-fades.
private struct DeliveryStatus: View {
    let message: StoredMessage
    let retry: (() -> Void)?
    @State private var failedOnce = false

    var body: some View {
        Group {
            switch message.status {
            case .sending:
                Text("Sending…").foregroundStyle(.secondary)
                    .transition(.blurReplace)
            case .failed:
                HStack(spacing: 6) {
                    Label("Not Delivered", systemImage: "exclamationmark.circle.fill")
                        .labelStyle(.titleAndIcon)
                        .foregroundStyle(.red)
                        .symbolEffect(.bounce, value: failedOnce)
                        .onAppear { failedOnce = true }
                    if let retry {
                        Text(verbatim: "·").foregroundStyle(.secondary).accessibilityHidden(true)
                        Button("Try Again", action: retry)
                            .buttonStyle(.borderless)
                            .tint(.primary)
                    }
                }
                .transition(.blurReplace)
            default:
                Text("Delivered").foregroundStyle(.secondary)
                    .transition(.blurReplace)
            }
        }
        .animation(Motion.respond, value: message.status)
        .font(.caption2.weight(.semibold))
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.top, 3)
    }
}

// MARK: - Composer

/// A glass text field, and beside it an ink glass send button once there is
/// something to send. The button grows out of the field's glass.
private struct Composer: View {
    @Binding var draft: String
    let send: (String) -> Void
    @State private var sent = 0

    var body: some View {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        GlassEffectContainer(spacing: 8) {
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Text Message", text: $draft, axis: .vertical)
                    .font(.body)
                    .lineLimit(1...6)
                    .padding(.vertical, 11)
                    .padding(.horizontal, 16)
                    .frame(minHeight: Theme.navRow)
                    .glassEffect(.regular.interactive(), in: .rect(cornerRadius: Theme.navRow / 2))
                if !text.isEmpty {
                    Button {
                        sent += 1
                        send(text)
                        draft = ""
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 17, weight: .bold))
                            .foregroundStyle(Color(.systemBackground))
                            .frame(width: 26, height: 26)
                    }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.circle)
                    .tint(Color(.label))
                    .frame(minHeight: Theme.navRow)
                    .transition(.blurReplace)
                    .accessibilityLabel("Send")
                }
            }
        }
        .animation(Motion.respond, value: text.isEmpty)
        .sensoryFeedback(.impact(weight: .light), trigger: sent)
        .padding(.horizontal, Theme.margin)
        .padding(.vertical, 8)
    }
}
