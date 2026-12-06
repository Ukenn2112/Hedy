import HedyKit
import SwiftUI

/// The Messages tab: conversations, newest first (D08).
struct MessagesView: View {
    @Environment(AppModel.self) private var model
    @State private var path: [String] = []
    @State private var composing = false
    @State private var search = ""

    private var threads: [AppModel.Thread] {
        let all = model.threads
        let query = search.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return all }
        return all.filter {
            PhoneFormat.display($0.peer).localizedCaseInsensitiveContains(query)
                || $0.peer.localizedCaseInsensitiveContains(query)
                || $0.last.body.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            let threads = self.threads
            List {
                ForEach(threads) { t in
                    Button { path = [t.peer] } label: { ThreadRow(thread: t) }
                        .buttonStyle(.plain)
                        .listRowInsets(EdgeInsets(top: 9, leading: Theme.margin, bottom: 9, trailing: Theme.margin))
                        // The separator runs from the text to the trailing margin.
                        .alignmentGuide(.listRowSeparatorTrailing) { d in d[.trailing] }
                        .listRowSeparator(t.id == threads.first?.id ? .hidden : .automatic, edges: .top)
                        .swipeActions {
                            Button("Delete", systemImage: "trash", role: .destructive) {
                                withAnimation(Motion.settle) { model.deleteConversation(peer: t.peer) }
                            }
                        }
                }
            }
            .listStyle(.plain)
            // A new message lifts its conversation to the top; search narrows the list.
            .animation(Motion.settle, value: threads.map(\.id))
            .overlay {
                if threads.isEmpty {
                    Group {
                        if search.isEmpty {
                            ContentUnavailableView("No Messages", systemImage: "message")
                        } else {
                            ContentUnavailableView.search(text: search)
                        }
                    }
                    .transition(.blurReplace)
                }
            }
            .animation(Motion.settle, value: threads.isEmpty)
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: Text("Search"))
            .navigationTitle("Messages")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: String.self) { peer in ConversationView(peer: peer) }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("New Message", systemImage: "square.and.pencil") { composing = true }
                }
            }
            .onChange(of: model.openThread, initial: true) { _, peer in
                if let peer {
                    path = [peer]
                    model.openThread = nil
                }
            }
            .sheet(isPresented: $composing) {
                NewMessageSheet { peer in
                    composing = false
                    path = [peer]
                }
            }
        }
    }
}

/// Avatar, name, date and a two-line preview; unread threads carry a dot in the
/// leading margin.
private struct ThreadRow: View {
    let thread: AppModel.Thread

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Avatar(peer: thread.peer, size: 44)
                .overlay(alignment: .leading) {
                    if thread.unread > 0 {
                        // Centred in the 20 pt margin.
                        Circle()
                            .fill(.tint)
                            .frame(width: 10, height: 10)
                            .offset(x: -(Theme.margin / 2 + 5))
                            .transition(.scale.combined(with: .opacity))
                            .accessibilityHidden(true)
                    }
                }
                .animation(Motion.respond, value: thread.unread > 0)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(PhoneFormat.display(thread.peer))
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(PhoneFormat.date(thread.last.date))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .layoutPriority(1)
                        .contentTransition(.numericText())
                    Image(systemName: "chevron.forward")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                Text(thread.last.body)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2, reservesSpace: true)
                    .contentTransition(.opacity)
            }
        }
        .animation(Motion.settle, value: thread.last.id)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityValue(thread.unread > 0 ? Text("Unread") : Text(verbatim: ""))
    }
}
