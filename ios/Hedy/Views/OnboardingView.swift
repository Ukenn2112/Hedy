import HedyKit
import SwiftUI
import VisionKit

/// Steps 1–3 while unpaired: Welcome, turning Hedy on on the router, scanning
/// its QR code (or pasting the pairing link). Pairing switches RootView to
/// SetupView, which continues with step 4.
struct OnboardingView: View {
    enum Step: Hashable { case router, scan }
    @State private var path: [Step]

    /// `startAtScan` opens the scan step with Welcome and Router behind it, so
    /// its back button still leads there (after "Scan Again" in SetupView).
    init(startAtScan: Bool = false) {
        _path = State(initialValue: startAtScan ? [.router, .scan] : [])
    }

    var body: some View {
        NavigationStack(path: $path) {
            WelcomeStep { path.append(.router) }
                .navigationDestination(for: Step.self) { step in
                    switch step {
                    case .router: RouterStep { path.append(.scan) }
                    case .scan: ScanStep()
                    }
                }
        }
    }
}

// MARK: - 1 Welcome

private struct WelcomeStep: View {
    let next: () -> Void
    @State private var viewport: CGFloat = 0
    private static let textDelay = 0.45

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HedyMarkView(size: 44, drawsIn: true)
                .foregroundStyle(.primary)
                .frame(height: Theme.navRow)
                .padding(.horizontal, Theme.margin)
            // Bottom-anchored text; it scrolls when Dynamic Type makes it taller.
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // They follow the mark while it is still drawing.
                    OnboardingTitle("Welcome to Hedy", welcome: true)
                        .entrance(0, delay: Self.textDelay, rise: 20)
                    OnboardingMessage("Make calls and send messages on this iPhone with the SIM card in your home gateway. At home Hedy connects to the gateway directly; elsewhere it connects through an encrypted relay.")
                        .entrance(1, delay: Self.textDelay, rise: 20)
                }
                .padding(.horizontal, Theme.margin)
                .padding(.top, 24)
                .padding(.bottom, 36) // 48 to the button with the actions' 12
                .frame(maxWidth: .infinity, minHeight: viewport, alignment: .bottomLeading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .defaultScrollAnchor(.bottom)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewport = $0 }
            OnboardingActions {
                Button(action: next) {
                    Text("Get Started").primaryActionLabel()
                }
                .primaryActionStyle()
                .entrance(3, delay: Self.textDelay)
                EmptySecondarySlot()
            }
        }
        .ignoresSafeArea(.container, edges: .bottom)
        .toolbarVisibility(.hidden, for: .navigationBar)
    }
}

// MARK: - 2 Router

private struct RouterStep: View {
    let scan: () -> Void

    var body: some View {
        OnboardingPage(step: 1, glyph: "wifi.router", title: "Turn On Hedy on Your Router") {
            HairlineList {
                NumberedRow(number: 1, text: "Open your router's admin page on a computer.")
                NumberedRow(number: 2, text: "Go to Services > Hedy.")
                NumberedRow(number: 3, text: "A pairing QR code appears on the page.")
            }
        } actions: {
            Button(action: scan) {
                Text("Scan QR Code").primaryActionLabel()
            }
            .primaryActionStyle()
            PastePairingLinkButton()
        }
    }
}

// MARK: - 3 Scan

private struct ScanStep: View {
    @Environment(AppModel.self) private var model
    @State private var rejected = false
    /// Counts rejected codes, so the viewfinder shakes for each one.
    @State private var rejections = 0
    private let available = DataScannerViewController.isSupported && DataScannerViewController.isAvailable

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if available {
                    Viewfinder(rejections: rejections)
                        .anchorPreference(key: ViewfinderBounds.self, value: .bounds) { $0 }
                } else {
                    ContentUnavailableView("Camera Unavailable", systemImage: "camera",
                                           description: Text(phrased: "Allow camera access in Settings."))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            OnboardingActions {
                // In the primary button's place, at its height.
                ZStack {
                    ActionSlotPlaceholder(prominent: true)
                    Text(phrased: rejected ? "This isn't a Hedy pairing code." : "Point the camera at the QR code on the router page.")
                        .font(.body)
                        .foregroundStyle(.white.opacity(0.85))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .id(rejected)
                        .transition(.blurReplace)
                        .accessibilityAddTraits(.updatesFrequently)
                }
                .animation(Motion.respond, value: rejected)
                PastePairingLinkButton()
            }
        }
        .ignoresSafeArea(.container, edges: .bottom)
        // Dims the camera outside the viewfinder (above the camera, below the content).
        .backgroundPreferenceValue(ViewfinderBounds.self) { anchor in
            if let anchor {
                GeometryReader { proxy in
                    let hole = proxy[anchor]
                    Color.black.opacity(0.55)
                        .overlay {
                            RoundedRectangle(cornerRadius: 20)
                                .frame(width: hole.width, height: hole.height)
                                .position(x: hole.midX, y: hole.midY)
                                .blendMode(.destinationOut)
                        }
                        .compositingGroup()
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
            }
        }
        .background {
            ZStack {
                Color(red: 11 / 255, green: 11 / 255, blue: 12 / 255)
                if available {
                    DataScanner(onCode: accept)
                }
            }
            .ignoresSafeArea()
        }
        .onboardingCounter(2)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .environment(\.colorScheme, .dark)
        .sensoryFeedback(.error, trigger: rejected) { _, new in new }
        .task(id: rejected) {
            guard rejected else { return }
            try? await Task.sleep(for: .seconds(2.5))
            rejected = false
        }
    }

    /// Returns whether scanning should stop.
    private func accept(_ code: String) -> Bool {
        guard code.lowercased().hasPrefix("hedy://pair") else {
            reject()
            return false
        }
        model.pair(code)
        if model.pairingError == nil { return true }
        model.pairingError = nil
        reject()
        return false
    }

    private func reject() {
        rejected = true
        rejections += 1
    }
}

private struct ViewfinderBounds: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

/// Four rounded corners and a scan line, 240 pt. The corners swell and shake
/// when a code is rejected.
private struct Viewfinder: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    static let side: CGFloat = 240
    let rejections: Int

    private struct Shake {
        var x: CGFloat = 0
        var scale: CGFloat = 1
    }

    var body: some View {
        let still = reduceMotion
        ZStack(alignment: .top) {
            ViewfinderCorners()
                .stroke(.white, lineWidth: 3)
                .keyframeAnimator(initialValue: Shake(), trigger: rejections) { corners, shake in
                    corners
                        .scaleEffect(still ? 1 : shake.scale)
                        .offset(x: still ? 0 : shake.x)
                } keyframes: { _ in
                    KeyframeTrack(\.scale) {
                        SpringKeyframe(1.05, duration: 0.15, spring: .snappy)
                        SpringKeyframe(1, duration: 0.45, spring: .smooth)
                    }
                    KeyframeTrack(\.x) {
                        CubicKeyframe(-8, duration: 0.07)
                        CubicKeyframe(7, duration: 0.09)
                        CubicKeyframe(-5, duration: 0.09)
                        CubicKeyframe(3, duration: 0.08)
                        CubicKeyframe(0, duration: 0.1)
                    }
                }
            if !reduceMotion {
                Rectangle()
                    .fill(.white.opacity(0.8))
                    .frame(height: 1)
                    .padding(.horizontal, 20)
                    .phaseAnimator([false, true]) { line, down in
                        line.offset(y: down ? 220 : 14)
                    } animation: { _ in
                        .easeInOut(duration: 1.3)
                    }
            }
        }
        .frame(width: Self.side, height: Self.side)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct ViewfinderCorners: Shape {
    func path(in rect: CGRect) -> Path {
        let arm: CGFloat = 40, radius: CGFloat = 20
        let r = rect.insetBy(dx: 1.5, dy: 1.5)
        var p = Path()
        // top left
        p.move(to: CGPoint(x: r.minX, y: r.minY + arm))
        p.addArc(tangent1End: CGPoint(x: r.minX, y: r.minY), tangent2End: CGPoint(x: r.minX + arm, y: r.minY), radius: radius)
        p.addLine(to: CGPoint(x: r.minX + arm, y: r.minY))
        // top right
        p.move(to: CGPoint(x: r.maxX - arm, y: r.minY))
        p.addArc(tangent1End: CGPoint(x: r.maxX, y: r.minY), tangent2End: CGPoint(x: r.maxX, y: r.minY + arm), radius: radius)
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY + arm))
        // bottom right
        p.move(to: CGPoint(x: r.maxX, y: r.maxY - arm))
        p.addArc(tangent1End: CGPoint(x: r.maxX, y: r.maxY), tangent2End: CGPoint(x: r.maxX - arm, y: r.maxY), radius: radius)
        p.addLine(to: CGPoint(x: r.maxX - arm, y: r.maxY))
        // bottom left
        p.move(to: CGPoint(x: r.minX + arm, y: r.maxY))
        p.addArc(tangent1End: CGPoint(x: r.minX, y: r.maxY), tangent2End: CGPoint(x: r.minX, y: r.maxY - arm), radius: radius)
        p.addLine(to: CGPoint(x: r.minX, y: r.maxY - arm))
        return p
    }
}

// MARK: - Pairing link

/// "Paste Pairing Link" in the secondary slot (steps 2 and 3). Pairs with the
/// link on the pasteboard; with nothing to paste it opens the link field,
/// which is also in the button's context menu.
private struct PastePairingLinkButton: View {
    @Environment(AppModel.self) private var model
    @State private var entering = false
    @State private var invalid = false

    var body: some View {
        Button("Paste Pairing Link", action: paste)
            .secondaryActionStyle()
            .contextMenu {
                Button("Enter Link", systemImage: "keyboard") { entering = true }
            }
            .alert("Invalid Pairing Link", isPresented: $invalid) {
                Button("Enter Link") { entering = true }
                Button("OK", role: .cancel) {}
            } message: {
                Text("Copy the link shown below the QR code on the router page, then try again.")
            }
            .sheet(isPresented: $entering) { EnterLinkSheet() }
    }

    private func paste() {
        guard UIPasteboard.general.hasStrings,
              let link = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !link.isEmpty
        else {
            entering = true
            return
        }
        model.pair(link)
        if model.pairingError != nil {
            model.pairingError = nil
            invalid = true
        }
    }
}

private struct EnterLinkSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var failed = false
    @FocusState private var focused: Bool

    private var trimmed: String { link.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("hedy://pair?…", text: $link, axis: .vertical)
                        .lineLimit(3...8)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .font(.callout.monospaced())
                        .focused($focused)
                        .onAppear { focused = true }
                        .onChange(of: link) { failed = false }
                } footer: {
                    if failed {
                        Text("Invalid Pairing Link").foregroundStyle(.red)
                    } else {
                        Text(phrased: "Shown below the QR code.")
                    }
                }
            }
            .navigationTitle("Pairing Link")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Pair", role: .confirm) {
                        model.pair(trimmed)
                        if model.pairingError == nil {
                            dismiss()
                        } else {
                            model.pairingError = nil
                            failed = true
                        }
                    }
                    .disabled(trimmed.isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
        // Opaque: on glass the field picks up the onboarding page behind it.
        .presentationBackground(Color(.systemGroupedBackground))
        .sensoryFeedback(.error, trigger: failed) { _, new in new }
    }
}

// MARK: - Scanner

private struct DataScanner: UIViewControllerRepresentable {
    /// Returns true when scanning should stop.
    let onCode: (String) -> Bool

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let vc = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                           qualityLevel: .balanced, isHighlightingEnabled: true)
        vc.delegate = context.coordinator
        try? vc.startScanning()
        return vc
    }

    func updateUIViewController(_ vc: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ vc: DataScannerViewController, coordinator: Coordinator) {
        vc.stopScanning()
    }

    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onCode: (String) -> Bool
        private var done = false
        private var lastRejected: String?

        init(onCode: @escaping (String) -> Bool) { self.onCode = onCode }

        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let b) in items {
                guard !done, let s = b.payloadStringValue, s != lastRejected else { continue }
                if onCode(s) {
                    done = true
                    scanner.stopScanning()
                } else {
                    lastRejected = s
                }
            }
        }
    }
}
