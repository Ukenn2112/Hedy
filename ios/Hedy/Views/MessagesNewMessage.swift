import HedyKit
import SwiftUI

/// New Message (D10): a short sheet above the keyboard asking for the number.
struct NewMessageSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var number = ""
    @FocusState private var focused: Bool
    /// One compact detent: with a medium or large detent available, the sheet
    /// jumps to full height when the keyboard comes up instead of floating above it.
    @ScaledMetric(relativeTo: .title2) private var sheetHeight: CGFloat = 250
    let open: (String) -> Void

    private var key: String { number.phoneKey }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 0) {
                Text("To:")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)
                    .accessibilityHidden(true)
                TextField(text: $number, prompt: Text(verbatim: "")) { Text("To:") }
                    .font(.title2)
                    .keyboardType(.phonePad)
                    .textContentType(.telephoneNumber)
                    .focused($focused)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 52)
                    .background(Color(.tertiarySystemFill), in: .capsule)
                if let line = model.line.number, !line.isEmpty {
                    Text("Sent from \(PhoneFormat.formatted(line)).")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.top, 18)
            .navigationTitle("New Message")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Next") { open(key) }
                        .buttonStyle(.glassProminent)
                        .disabled(key.isEmpty)
                        .animation(Motion.respond, value: key.isEmpty)
                }
            }
            .onAppear { focused = true }
        }
        .presentationDetents([.height(sheetHeight)])
        // Opaque, as in the design: on glass the field picks up the list behind it.
        .presentationBackground(Color(.systemBackground))
    }
}
