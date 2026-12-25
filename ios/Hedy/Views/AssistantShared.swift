import HedyKit
import SwiftUI

// Pieces shared by the assistant's screens.

// MARK: - Words for what the assistant reports

extension AssistantJob.Row {
    /// Where the call stands, or what came of it.
    var label: (title: LocalizedStringKey, symbol: String, color: Color) {
        switch phase {
        case .planning: ("Preparing…", "magnifyingglass", .secondary)
        case .ready: ("Ready to Call", "checklist", .primary)
        case .calling: ("On the Phone", "phone.fill", .green)
        case .summing: ("Summing Up…", "text.append", .secondary)
        case .failed: ("Not Prepared", "exclamationmark.triangle.fill", .orange)
        case .done: status?.label ?? (reason.isEmpty ? "No Result" : LocalizedStringKey(AssistantEnding(reason: reason).text), "phone.down.fill", .secondary)
        }
    }

    /// Who is called, or before that is known, what for.
    var title: String { callee.isEmpty ? request : callee }
}

extension AssistantJob.Status {
    var label: (title: LocalizedStringKey, symbol: String, color: Color) {
        switch self {
        case .done: ("Settled", "checkmark.circle.fill", .green)
        case .partly: ("Partly Settled", "circle.lefthalf.filled", .orange)
        case .callback: ("Another Call Needed", "phone.arrow.right.fill", .orange)
        case .voicemail: ("Reached Voicemail", "recordingtape", .orange)
        case .failed: ("Not Achieved", "xmark.circle.fill", .red)
        }
    }
}

extension AssistantJob.Line {
    var title: LocalizedStringKey {
        switch self {
        case .starting: "Getting Ready…"
        case .dialing: "Calling…"
        case .ringing: "Ringing…"
        case .connected: "Connected"
        case .reconnecting: "Reconnecting…"
        case .ended: "Call Ended"
        case .waiting: "Calling Again Soon…"
        }
    }
}

extension AssistantJob.Who {
    var title: LocalizedStringKey {
        switch self {
        case .person: "Person"
        case .menu: "Phone Menu"
        case .voicemail: "Voicemail"
        case .hold: "On Hold"
        case .announcement: "Announcement"
        }
    }
}

/// "03:12 · On Hold", or what the call is waiting for.
struct AssistantLineStatus: View {
    let job: AssistantJob

    var body: some View {
        HStack(spacing: 4) {
            if job.line == .connected, let since = job.since {
                CallClock(since: since)
                if let who = job.who {
                    Text(verbatim: "·").accessibilityHidden(true)
                    Text(who.title)
                }
            } else if job.line == .waiting, let next = job.next {
                RedialCountdown(next: next)
            } else if job.line == .waiting, job.question != nil {
                Text("Needs Your Answer") // whether to call again
            } else {
                Text((job.line ?? .starting).title)
            }
            if job.tries > 1 {
                Text(verbatim: "·").accessibilityHidden(true)
                Text("Call \(job.tries)", comment: "The number of this attempt to get through")
            }
        }
        .lineLimit(1)
        .contentTransition(.opacity)
        .animation(Motion.settle, value: job.line)
        .animation(Motion.settle, value: job.who)
    }
}

/// "Calls again in 0:45"
struct RedialCountdown: View {
    let next: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let left = max(0, next.timeIntervalSince(context.date))
            Text("Calls again in \(CallClock.format(left))")
                .monospacedDigit()
                .accessibilityLabel(Text("Calls again in \(CallClock.spoken(left))"))
        }
    }
}

extension String {
    /// The assistant writes some fixed phrases in English (warnings about a
    /// number, descriptions of the voices). Those in the catalog are shown in
    /// the app's language, others as they are.
    var inAppLanguage: String { Bundle.main.localizedString(forKey: self, value: self, table: nil) }
}

// MARK: - Notices

extension View {
    /// The assistant's lists: grouped, right under the bar, and under the
    /// notices when there are any.
    func assistantList() -> some View {
        listStyle(.insetGrouped)
            .contentMargins(.top, Theme.contentTop, for: .scrollContent)
            .scrollDismissesKeyboard(.interactively)
            // Also for the screens without a title, where the system would let
            // the text run bare under the clock and the buttons.
            .scrollEdgeEffectStyle(.hard, for: .top)
            .safeAreaBar(edge: .top) { AssistantNotice() }
    }
}

/// Above the assistant's screens: what went wrong, until it is dismissed, and
/// a quiet line while the assistant cannot be reached.
struct AssistantNotice: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let failure = model.assistant.failure
        VStack(spacing: 8) {
            if let failure {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    Text(verbatim: failure)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Dismiss", systemImage: "xmark") { model.assistant.dismissFailure() }
                        .labelStyle(.iconOnly)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 32, minHeight: 32)
                        .contentShape(.rect)
                }
                .font(.subheadline)
                .padding(.leading, 16)
                .padding(.trailing, 8)
                .padding(.vertical, 8)
                .glassEffect(.regular, in: .rect(cornerRadius: 20))
                .transition(.blurReplace)
            }
            if let offline {
                Label(offline, systemImage: "wifi.slash")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .transition(.blurReplace)
            }
        }
        .padding(.horizontal, Theme.margin)
        .padding(.bottom, failure == nil && offline == nil ? 0 : 8)
        .animation(Motion.settle, value: failure)
        .animation(Motion.settle, value: model.assistant.online)
        .animation(Motion.settle, value: model.connection)
    }

    private var offline: LocalizedStringKey? {
        switch model.connection {
        case .offline: "Not connected to your gateway"
        case .connecting: nil
        case .connected: model.assistant.online == false ? "The assistant is offline" : nil
        }
    }
}

// MARK: - Input

/// A few lines in the owner's own words, with a send button in the corner.
struct OwnWordsField: View {
    @Environment(AppModel.self) private var model
    let prompt: LocalizedStringKey
    @Binding var text: String
    let isSending: Bool
    /// Scrolls the whole field into view. SwiftUI by itself keeps only the
    /// cursor above the keyboard, not the send button.
    var reveal: (() -> Void)?
    let send: (String) -> Void
    @State private var sent = 0
    @FocusState private var isFocused: Bool

    var body: some View {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(alignment: .trailing, spacing: 6) {
            TextField(prompt, text: $text, axis: .vertical)
                .lineLimit(2...10)
                .assistantTextLimit($text)
                .focused($isFocused)
                .disabled(isSending)
                .onChange(of: text) { if isFocused { reveal?() } }
                .task(id: isFocused) {
                    guard isFocused else { return }
                    try? await Task.sleep(for: .milliseconds(450)) // the keyboard comes up first
                    if !Task.isCancelled { withAnimation(Motion.settle) { reveal?() } }
                }
            Button {
                sent += 1
                isFocused = false
                send(words)
            } label: {
                ZStack {
                    if isSending {
                        ProgressView()
                    } else {
                        Image(systemName: "arrow.up")
                            .font(.body.weight(.bold))
                            .foregroundStyle(Color(.systemBackground))
                    }
                }
                .frame(width: 24, height: 24)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.circle)
            .tint(Color(.label))
            .disabled(words.isEmpty || isSending || !model.assistant.isReachable)
            .sensoryFeedback(.impact(weight: .light), trigger: sent)
            .accessibilityLabel("Send")
        }
        .padding(.vertical, 4)
    }
}

extension View {
    /// Keeps a text within what the assistant takes.
    func assistantTextLimit(_ text: Binding<String>) -> some View {
        onChange(of: text.wrappedValue) { _, new in
            guard new.unicodeScalars.count > AssistantModel.longestText else { return }
            text.wrappedValue = String(String.UnicodeScalarView(new.unicodeScalars.prefix(AssistantModel.longestText)))
        }
    }
}

// MARK: - Lists of text

/// A symbol right before its text. Inside a list `Label` sets the symbol in a
/// wide column of its own.
struct TightLabel<Title: View>: View {
    let systemImage: String
    @ViewBuilder let title: Title

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: systemImage).accessibilityHidden(true)
            title
        }
    }
}

/// Short points, each with a bullet.
struct BulletList: View {
    let items: [String]
    var symbol = "circle.fill"

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(items.enumerated(), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: symbol)
                        .font(symbol == "circle.fill" ? .system(size: 5) : .footnote)
                        .foregroundStyle(.secondary)
                        .alignmentGuide(.firstTextBaseline) { d in symbol == "circle.fill" ? d[.bottom] + 4 : d[.firstTextBaseline] }
                        .accessibilityHidden(true)
                    Text(verbatim: item)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .textSelection(.enabled)
    }
}

// MARK: - Changes to the profile

/// What the assistant proposes to remember; nothing is kept without a yes.
struct AssistantChangesSection: View {
    @Environment(AppModel.self) private var model
    let changes: AssistantChanges

    var body: some View {
        Section {
            ForEach(changes.items, id: \.self) { item in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(AssistantProfile.Item.title(item.label))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        if item.askFirst { AsksFirstTag() }
                    }
                    if !item.old.isEmpty {
                        Text(verbatim: item.old)
                            .strikethrough()
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(Text("Before: \(item.old)"))
                    }
                    Text(verbatim: item.new)
                }
                .accessibilityElement(children: .combine)
            }
            ForEach(changes.forget, id: \.self) { label in
                Label {
                    Text("Forget “\(label)”")
                } icon: {
                    Image(systemName: "minus.circle.fill").foregroundStyle(.red)
                }
            }
            if !changes.refused.isEmpty {
                Label {
                    Text("Never stored: \(changes.refused.formatted(.list(type: .and)))")
                } icon: {
                    Image(systemName: "nosign").foregroundStyle(.secondary)
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            } else if !changes.proposesAnything {
                Text("There was nothing to remember.")
                    .foregroundStyle(.secondary)
            }
            buttons
        } header: {
            if changes.proposesAnything { Text("Remember This?") }
        }
    }

    @ViewBuilder private var buttons: some View {
        Group {
            if changes.proposesAnything {
                HStack(spacing: 12) {
                    Button("Don't Keep") { settle(false) }
                        .buttonStyle(.bordered)
                    Button { settle(true) } label: {
                        Text("Keep").foregroundStyle(Color(.systemBackground))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(.label))
                }
                .disabled(!model.assistant.isReachable)
            } else {
                Button("OK") { settle(false) }
                    .buttonStyle(.bordered)
            }
        }
        .buttonSizing(.flexible)
        .controlSize(.large)
        .padding(.vertical, 4)
    }

    private func settle(_ yes: Bool) {
        withAnimation(Motion.settle) { model.assistant.keep(changes, yes) }
    }
}

extension AssistantProfile.Item {
    /// The two fixed items come under their English names.
    static func title(_ label: String) -> String {
        switch label {
        case "Name": String(localized: "Name for Callees")
        case "Callback number": String(localized: "Callback Number")
        default: label
        }
    }
}

/// Marks an item that the owner is asked about each time.
struct AsksFirstTag: View {
    var body: some View {
        TightLabel(systemImage: "lock.fill") { Text("Asks You Each Time") }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }
}
