import HedyKit
import SwiftUI

// Helpers shared by more than one screen. Screen files depend on this file,
// Design/*, Recording/* and the models, never on each other.

// MARK: - Text

extension String {
    /// CJK phrase wrapping: the translations mark phrase boundaries with U+200B;
    /// word joiners (U+2060) between the characters of each phrase keep it on
    /// one line, so lines break after particles rather than inside words.
    var phraseWrapped: String {
        guard contains("\u{200B}") else { return self }
        return split(separator: "\u{200B}", omittingEmptySubsequences: false)
            .map { $0.map(String.init).joined(separator: "\u{2060}") }
            .joined(separator: "\u{200B}")
    }
}

extension Text {
    /// Localized text that wraps between phrases (see `String.phraseWrapped`).
    init(phrased key: LocalizedStringResource) {
        self.init(verbatim: String(localized: key).phraseWrapped)
    }
}

// MARK: - Phone numbers and dates

enum PhoneFormat {
    /// The contact's name when known, else the number as the line reports it;
    /// "No Caller ID" for a caller without one.
    @MainActor
    static func display(_ peer: String) -> String {
        _ = AppModel.shared.contactsRevision // re-render when the address book changes
        return ContactNames.shared.name(for: peer) ?? formatted(peer)
    }

    /// As `display`, for who sent a message.
    @MainActor
    static func sender(_ peer: String) -> String {
        PeerID(peer) == .withheld ? String(localized: "Unknown") : display(peer)
    }

    /// Country code of the line ("81"): from its number, remembered for when
    /// the gateway is not connected.
    @MainActor
    static var home: String {
        if let n = AppModel.shared.line.number, !n.isEmpty { return PhoneNumber.home(line: n) }
        return PhoneNumber.home(line: UserDefaults.standard.string(forKey: "lineNumber"))
    }

    /// The number as the country of the line writes it: national and grouped
    /// by the numbering plan at home (`070 1234 5678`, `03 1234 5678`), with
    /// the country code abroad (`(+1) 212 555 0100`), short codes as they are.
    /// A sender's name is shown as it is; there is always something to show.
    @MainActor
    static func formatted(_ raw: String) -> String {
        switch PeerID(raw) {
        case .number: PhoneNumber(raw, home: home).display(home: home)
        case .name(let name): name
        case .withheld: String(localized: "No Caller ID")
        }
    }

    /// What to dial: national at home, `+` and the country code abroad.
    @MainActor
    static func dialString(_ raw: String) -> String {
        PhoneNumber(raw, home: home).dialString(home: home)
    }

    /// The handle the system's call history keeps: written like the Phone app's
    /// own entries for numbers at home, E.164 abroad.
    @MainActor
    static func systemHandle(_ raw: String) -> String {
        PhoneNumber(raw, home: home).systemHandle(home: home)
    }

    /// `via` is "relay" or "<interface> <host:port>" (GatewayClient.race).
    static func pathName(_ via: String) -> LocalizedStringKey {
        switch via.split(separator: " ").first {
        case "relay": "Relay"
        case "wifi": "Direct · Wi-Fi"
        case "ethernet": "Direct · Ethernet"
        case "vpn": "Direct · VPN"
        case "cellular": "Direct · Cellular"
        default: "Direct"
        }
    }

    /// Time today, "Yesterday", the weekday within a week, else the date — as
    /// the Phone and Messages lists show it.
    static func date(_ d: Date, now: Date = .now) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return d.formatted(.dateTime.hour().minute()) }
        if cal.isDateInYesterday(d) {
            let f = RelativeDateTimeFormatter()
            f.dateTimeStyle = .named
            return f.localizedString(from: DateComponents(day: -1)).localizedCapitalized
        }
        if let days = cal.dateComponents([.day], from: cal.startOfDay(for: d), to: cal.startOfDay(for: now)).day, days < 7 {
            return d.formatted(.dateTime.weekday(.wide))
        }
        return d.formatted(date: .numeric, time: .omitted)
    }
}

// MARK: - Avatar

/// Contact photo, else initials on the system's gray gradient, else a silhouette.
struct Avatar: View {
    @Environment(AppModel.self) private var model
    let peer: String
    var size: CGFloat = 40

    var body: some View {
        let _ = model.contactsRevision
        Group {
            if let data = ContactNames.shared.thumbnail(for: peer), let image = UIImage(data: data) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                if let initials {
                    ZStack {
                        LinearGradient(colors: [Color(white: 0.66), Color(white: 0.53)], startPoint: .top, endPoint: .bottom)
                        Text(initials).font(.system(size: size * 0.42, weight: .medium, design: .rounded)).foregroundStyle(.white)
                    }
                } else {
                    // An unknown number: the system's silhouette, measured from the
                    // Phone app (gradient, head and shoulder proportions).
                    ZStack {
                        LinearGradient(colors: [Color(red: 172 / 255, green: 192 / 255, blue: 222 / 255),
                                                Color(red: 120 / 255, green: 129 / 255, blue: 182 / 255)],
                                       startPoint: .top, endPoint: .bottom)
                        Circle()
                            .frame(width: size * 0.36, height: size * 0.36)
                            .position(x: size / 2, y: size * 0.38)
                        Ellipse()
                            .frame(width: size * 0.74, height: size * 0.62)
                            .position(x: size / 2, y: size * 0.68 + size * 0.31)
                    }
                    .foregroundStyle(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(.circle)
        // A photo or name arriving from Contacts cross-fades in.
        .animation(Motion.settle, value: model.contactsRevision)
        .accessibilityHidden(true)
    }

    private var initials: String? {
        if case .name(let sender) = PeerID(peer) { return sender.first.map { String($0).uppercased() } }
        guard let name = ContactNames.shared.name(for: peer) else { return nil }
        let parts = name.split(separator: " ")
        if parts.count >= 2, let a = parts.first?.first, let b = parts.last?.first, a.isLetter, b.isLetter, a.isASCII {
            return String([a, b]).uppercased()
        }
        return name.first.map { String($0) }
    }
}

// MARK: - Settings-style rows

/// The connection state as one short value (Settings and setup). The dot
/// pulses while connecting; a change of state cross-fades.
struct ConnectionValue: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        // One view whose text and colour change, so the change cross-fades.
        let (text, color): (LocalizedStringKey, Color) = switch model.connection {
        case .connected(let via): (PhoneFormat.pathName(via), .green)
        case .connecting: ("Connecting…", .orange)
        case .offline: ("Offline", .secondary)
        }
        StatusText(text, color: color, pulsing: model.connection == .connecting)
            .animation(Motion.settle, value: model.connection)
    }
}

struct StatusText: View {
    let text: LocalizedStringKey
    let color: Color
    let pulsing: Bool
    init(_ text: LocalizedStringKey, color: Color, pulsing: Bool = false) {
        self.text = text
        self.color = color
        self.pulsing = pulsing
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "circle.fill")
                .font(.system(size: 8))
                .frame(width: 8, height: 8)
                .foregroundStyle(color)
                .symbolEffect(.pulse, isActive: pulsing)
                .accessibilityHidden(true)
            Text(text).foregroundStyle(.secondary).lineLimit(1)
                .contentTransition(.opacity)
        }
    }
}

/// The Settings app's row icon: a white symbol on a coloured rounded square.
struct SettingsIcon: View {
    let systemName: String
    let color: Color
    /// Plays the symbol's variable colour while something is in progress.
    var active = false

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(.white)
            .symbolEffect(.variableColor.iterative, isActive: active)
            .frame(width: 28, height: 28)
            .background(color.gradient, in: .rect(cornerRadius: 6.5))
            .accessibilityHidden(true)
    }
}

/// Icon, title and a trailing value, as in the Settings app.
struct SettingsRow<Value: View>: View {
    let icon: String
    let color: Color
    let title: LocalizedStringKey
    var active = false
    @ViewBuilder let value: Value

    var body: some View {
        // The Settings app's row: 28 pt icon, 52 pt row (List's default insets
        // around a 28 pt icon give 58, hence the 3 pt trimmed on each side).
        HStack(spacing: 14) {
            SettingsIcon(systemName: icon, color: color, active: active)
            Text(title)
            Spacer(minLength: 8)
            value
        }
        .padding(.vertical, -3)
        .padding(.leading, -2) // icon 18 pt from the card's edge, as in Settings
    }
}

// MARK: - Gateway

extension AppModel {
    /// The gateway's name as it reports it, else the name from the pairing link.
    var gatewayName: String {
        line.gatewayName.isEmpty ? (pairing?.gatewayName ?? "") : line.gatewayName
    }

    /// This iPhone's device ID as the gateway lists it (32 hex digits, the
    /// router's Hedy page, `hedy-gateway devices`), nil while unpaired.
    var deviceID: String? { pairing.map { $0.deviceID.hex } }
}
