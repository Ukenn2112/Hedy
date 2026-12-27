import HedyKit
import SwiftUI

/// About Me: what the assistant knows about its owner and may tell callees,
/// how it speaks, and a field to tell it more. Pushed from the Assistant tab
/// and from Settings.
struct AssistantProfileView: View {
    @Environment(AppModel.self) private var model
    @State private var words = ""
    @State private var editing: AssistantProfile.Item?
    @State private var adding = false
    private static let wordsField = "words"

    var body: some View {
        let assistant = model.assistant
        ScrollViewReader { scroll in
            List {
                if let me = assistant.state.profile {
                    Section {
                        FixedItemRow(title: "Name for Callees", value: me.name) { assistant.setName($0) }
                        FixedItemRow(title: "Callback Number", value: me.callback, isNumber: true) { assistant.setCallback($0) }
                    } footer: {
                        Text("How callees are told who is calling, and the number they may be given.")
                    }

                    Section {
                        NavigationLink {
                            AssistantVoicesView()
                        } label: {
                            LabeledContent("Voice", value: me.voice.capitalized)
                        }
                        LanguagePicker(language: me.language)
                    }

                    Section {
                        OwnWordsField(prompt: "For example: I can't eat shrimp", text: $words, isSending: assistant.isWaiting(.learn),
                                      reveal: { scroll.scrollTo(Self.wordsField, anchor: .bottom) }) { assistant.learn($0) }
                            .id(Self.wordsField)
                    } header: {
                        Text("Tell the Assistant About You")
                    } footer: {
                        Text("It proposes what to remember. Nothing is kept until you confirm.")
                    }

                    ForEach(assistant.state.changes) { AssistantChangesSection(changes: $0).id($0.id) }

                    remembered(me.items)
                    if let lessons = me.lessons { learned(lessons) }
                }
            }
            // It comes up below what the owner was looking at.
            .onChange(of: assistant.state.changes.last?.id) { _, id in
                guard let id else { return }
                Task {
                    try? await Task.sleep(for: .milliseconds(100)) // its rows are there only then
                    withAnimation(Motion.settle) { scroll.scrollTo(id, anchor: .top) }
                }
            }
        }
        .assistantList()
        .overlay {
            if assistant.state.profile == nil, assistant.isReachable { ProgressView() }
        }
        .animation(Motion.settle, value: assistant.state.profile)
        .animation(Motion.settle, value: assistant.state.changes)
        .navigationTitle("About Me")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $editing) { AssistantItemEditor(item: $0) }
        .sheet(isPresented: $adding) { AssistantItemEditor(item: nil) }
        // The words have served once there is a proposal.
        .onChange(of: assistant.isWaiting(.learn)) { _, waiting in
            if !waiting, assistant.failure == nil { words = "" }
        }
    }

    private func remembered(_ items: [AssistantProfile.Item]) -> some View {
        Section {
            ForEach(items) { item in
                Button { editing = item } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Text(verbatim: item.label)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            if item.askFirst { AsksFirstTag() }
                        }
                        Text(verbatim: item.value)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .swipeActions {
                    Button("Delete", systemImage: "trash", role: .destructive) { model.assistant.forget(item.label) }
                }
            }
            Button("Add Item", systemImage: "plus") { adding = true }
                .foregroundStyle(.primary)
        } header: {
            Text("Remembered")
        } footer: {
            Text("The assistant tells callees who ask, except for items marked with a lock: for those it asks you each time. Passwords, codes, cards and ID numbers are never stored.")
        }
        .disabled(!model.assistant.isReachable)
    }

    private func learned(_ lessons: [AssistantProfile.Lesson]) -> some View {
        Section {
            ForEach(lessons) { lesson in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: lesson.text)
                    Text(verbatim: lesson.note)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .swipeActions {
                    Button("Delete", systemImage: "trash", role: .destructive) { model.assistant.unlearn(lesson) }
                }
            }
            if lessons.isEmpty { Text("Nothing Yet").foregroundStyle(.secondary) }
        } header: {
            Text("Learned from Calls")
        } footer: {
            Text("After each call the assistant looks at how it spoke. It keeps to what you tell it, and to what it has noticed in more than one call.")
        }
        .disabled(!model.assistant.isReachable)
    }
}

private extension AssistantProfile.Lesson {
    /// "From you · Only for さくら亭"
    var note: String {
        let origin = if !isUsed {
            String(localized: "Seen once, not used yet")
        } else if fromOwner {
            String(localized: "From you")
        } else {
            String(localized: "From its calls")
        }
        guard let callee else { return origin }
        return origin + " · " + String(localized: "Only for \(callee)")
    }
}

/// The name or the callback number, edited in an alert.
private struct FixedItemRow: View {
    @Environment(AppModel.self) private var model
    let title: LocalizedStringKey
    let value: String
    var isNumber = false
    let save: (String) -> Void
    @State private var editing = false
    @State private var text = ""

    var body: some View {
        Button {
            text = value
            editing = true
        } label: {
            LabeledContent(title) {
                if value.isEmpty {
                    Text("Not Set")
                } else {
                    Text(verbatim: isNumber ? PhoneFormat.formatted(value) : value)
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!model.assistant.isReachable)
        .alert(title, isPresented: $editing) {
            TextField(title, text: $text)
                .keyboardType(isNumber ? .phonePad : .default)
            Button("Cancel", role: .cancel) {}
            Button("Save") { save(text.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
    }
}

/// The language the assistant writes to its owner in. It goes by English names.
private struct LanguagePicker: View {
    @Environment(AppModel.self) private var model
    let language: String

    private static let known = [("Simplified Chinese", "zh-Hans"), ("Traditional Chinese", "zh-Hant"), ("Japanese", "ja"),
                                ("English", "en"), ("Korean", "ko")]

    var body: some View {
        Picker("Your Language", selection: Binding(get: { language }, set: { model.assistant.setLanguage($0) })) {
            ForEach(Self.known, id: \.0) { name, code in
                Text(verbatim: Locale.current.localizedString(forIdentifier: code) ?? name).tag(name)
            }
            if !Self.known.contains(where: { $0.0 == language }) { Text(verbatim: language).tag(language) }
        }
        .tint(.secondary)
        .disabled(!model.assistant.isReachable)
    }
}

/// Adds an item, or changes the value of one. The label is what the assistant
/// knows it by, so it stays.
private struct AssistantItemEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let item: AssistantProfile.Item?
    @State private var label = ""
    @State private var value = ""
    @State private var askFirst = false

    var body: some View {
        let label = label.trimmingCharacters(in: .whitespacesAndNewlines), value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        NavigationStack {
            Form {
                Section {
                    if item == nil {
                        TextField("What It Is", text: $label, prompt: Text("For example: Allergy"))
                    }
                    TextField("Content", text: $value, axis: .vertical)
                        .lineLimit(1...6)
                }
                Section {
                    Toggle("Ask Me Each Time", isOn: $askFirst).tint(.green)
                } footer: {
                    Text("Before a callee is told, the assistant asks you: before the call, or while it is going on.")
                }
            }
            .navigationTitle(item.map { Text(verbatim: $0.label) } ?? Text("New Item"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        model.assistant.set(.init(label: label, value: value, askFirst: askFirst))
                        dismiss()
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(label.isEmpty || value.isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear {
            guard let item else { return }
            self.label = item.label
            self.value = item.value
            askFirst = item.askFirst
        }
    }
}
