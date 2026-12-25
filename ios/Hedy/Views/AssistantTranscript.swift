import HedyKit
import SwiftUI

/// A line of the call or something done during it, as in a conversation: the
/// callee on the left, the assistant or the owner on the right.
struct TranscriptEntry: View {
    let entry: AssistantTranscript.Entry

    var body: some View {
        switch entry {
        case .line(let line): TranscriptBubble(side: line.side, text: line.text, translation: line.translation)
        case .note(_, let note): TranscriptNote(note: note)
        }
    }
}

/// What was said, and under it the translation once there is one.
struct TranscriptBubble: View {
    let side: AssistantTranscript.Side
    let text: String
    var translation = ""
    /// Still being said.
    var isPartial = false

    var body: some View {
        let mine = side != .callee
        HStack(spacing: 0) {
            if mine { Spacer(minLength: 44) }
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .lastTextBaseline, spacing: 6) {
                    Text(verbatim: text)
                        .opacity(isPartial ? 0.65 : 1)
                    if isPartial {
                        Image(systemName: "waveform")
                            .font(.footnote.weight(.semibold))
                            .symbolEffect(.variableColor.iterative, options: .repeat(.continuous))
                            .accessibilityHidden(true)
                    }
                }
                if !translation.isEmpty {
                    Text(verbatim: translation)
                        .padding(.top, 7)
                        .alignmentGuide(.translation) { $0[.top] }
                        .transition(.opacity)
                }
            }
            // As an overlay it is as wide as the text; in the stack it would
            // stretch every bubble to the full width.
            .overlay(alignment: Alignment(horizontal: .center, vertical: .translation)) {
                if !translation.isEmpty { Rectangle().opacity(0.18).frame(height: 1) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(side == .owner ? .white : mine ? Color(.systemBackground) : Color(.label))
            .padding(.horizontal, 13)
            .padding(.vertical, 9)
            .background(side == .owner ? Color.blue : mine ? Color(.label) : Color(.systemGray5), in: .rect(cornerRadius: 18, style: .continuous))
            .contextMenu {
                Button("Copy", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = translation.isEmpty ? text : "\(text)\n\(translation)"
                }
            }
            if !mine { Spacer(minLength: 44) }
        }
        .animation(Motion.respond, value: translation)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(side == .owner ? Text("You") : mine ? Text("Assistant") : Text("Callee"))
        .accessibilityValue(Text(verbatim: translation.isEmpty ? text : translation))
        .accessibilityHint(translation.isEmpty ? Text(verbatim: "") : Text(verbatim: text))
    }
}

private extension VerticalAlignment {
    private enum Translation: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat { context[.bottom] }
    }

    /// Where the translation starts in a bubble.
    static let translation = VerticalAlignment(Translation.self)
}

/// What the owner sent during the call, or keys the assistant pressed, small
/// between the lines.
private struct TranscriptNote: View {
    let note: AssistantJob.Note

    var body: some View {
        Label {
            if note.kind == .bye { Text("Say Goodbye") } else if note.byAssistant { kind } else { Text(verbatim: note.text) }
        } icon: {
            Image(systemName: symbol)
        }
        .font(.footnote.weight(.medium))
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.trailing)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 44)
        .padding(.trailing, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(kind)
    }

    private var symbol: String {
        switch note.kind {
        case .answer: "arrowshape.turn.up.left.fill"
        case .steer: "text.bubble.fill"
        case .say: "quote.bubble.fill"
        case .keys: "circle.grid.3x3.fill"
        case .bye: "hand.wave.fill"
        }
    }

    private var kind: Text {
        switch note.kind {
        case .answer: Text("You answered: \(note.text)")
        case .steer: Text("You told the assistant: \(note.text)")
        case .say: Text("You had it say: \(note.text)")
        case .keys: note.byAssistant ? Text("The assistant pressed \(note.text)") : Text("You pressed \(note.text)")
        case .bye: Text("You had it say goodbye")
        }
    }
}
