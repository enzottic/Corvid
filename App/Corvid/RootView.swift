import CorvidClient
import SwiftUI

struct RootView: View {
    @Environment(ServerConnection.self) private var connection
    @Environment(ChatListModel.self) private var chatList
    @Environment(ModelCatalog.self) private var catalog
    @Environment(ChatSessions.self) private var sessions
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedChatID: UUID?
    @State private var showingSettings = false

    var body: some View {
        NavigationSplitView {
            ChatSidebar(
                selection: $selectedChatID,
                showSettings: { showingSettings = true },
                refresh: refresh,
                rename: rename,
                delete: delete
            )
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    NewChatMenu(create: create)
                }
                #if os(iOS)
                ToolbarItem(placement: .topBarLeading) {
                    Button("Settings", systemImage: "gearshape") { showingSettings = true }
                }
                #endif
            }
        } detail: {
            if let id = selectedChatID {
                ChatView(model: sessions.session(
                    for: id,
                    initialSummary: chatList.chats.first { $0.id == id },
                    onSummaryChange: chatList.moveToTop
                ))
                    .id(id)
            } else {
                ContentUnavailableView("Select or start a chat", systemImage: "sparkles")
            }
        }
        .sheet(isPresented: $showingSettings) {
            NavigationStack { SettingsView() }
        }
        .task(id: connection.settings) {
            sessions.closeAll()
            selectedChatID = nil
            await refresh()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await refresh() } }
        }
    }

    private func refresh() async {
        async let chats: Void = chatList.refresh()
        async let models: Void = catalog.refresh()
        _ = await (chats, models)
    }

    private func create(providerID: String?, model: String?) async {
        if let chat = await chatList.create(providerID: providerID, model: model) {
            selectedChatID = chat.id
        }
    }

    private func rename(_ chat: ChatSummary, to title: String) async {
        if let renamed = await chatList.rename(chat, to: title) {
            sessions.update(renamed)
        }
    }

    private func delete(_ chat: ChatSummary) async {
        sessions.close(chat.id)
        if selectedChatID == chat.id { selectedChatID = nil }
        await chatList.delete(chat)
    }
}

private struct ChatSidebar: View {
    @Environment(ChatListModel.self) private var chatList
    @Binding var selection: UUID?
    let showSettings: () -> Void
    let refresh: () async -> Void
    let rename: (ChatSummary, String) async -> Void
    let delete: (ChatSummary) async -> Void
    @State private var searchText = ""
    @State private var renaming: ChatSummary?
    @State private var newTitle = ""

    private var visibleChats: [ChatSummary] {
        guard !searchText.isEmpty else { return chatList.chats }
        return chatList.chats.filter {
            $0.title.localizedCaseInsensitiveContains(searchText)
                || ($0.preview?.localizedCaseInsensitiveContains(searchText) ?? false)
        }
    }

    var body: some View {
        let pinned = visibleChats.filter(\.isPinned)
        let others = visibleChats.filter { !$0.isPinned }
        List(selection: $selection) {
            if pinned.isEmpty {
                rows(others)
            } else {
                Section("Pinned") { rows(pinned) }
                Section("Chats") { rows(others) }
            }
        }
        .navigationTitle("Chats")
        .searchable(text: $searchText, placement: .sidebar)
        .overlay { emptyState }
        .refreshable { await refresh() }
        .alert("Rename Chat", isPresented: isRenaming) {
            TextField("Title", text: $newTitle)
            Button("Cancel", role: .cancel) {}
            Button("Rename") {
                guard let chat = renaming else { return }
                Task { await rename(chat, newTitle) }
            }
        }
    }

    private func rows(_ chats: [ChatSummary]) -> some View {
        ForEach(chats) { chat in
            ChatRow(chat: chat)
                .tag(chat.id)
                .contextMenu {
                    pinButton(chat)
                    renameButton(chat)
                    Divider()
                    deleteButton(chat)
                }
                .swipeActions(edge: .leading) { pinButton(chat).tint(.orange) }
                .swipeActions(edge: .trailing) {
                    deleteButton(chat)
                    renameButton(chat)
                }
        }
    }

    private var isRenaming: Binding<Bool> {
        Binding { renaming != nil } set: { if !$0 { renaming = nil } }
    }

    private func pinButton(_ chat: ChatSummary) -> some View {
        Button(chat.isPinned ? "Unpin" : "Pin", systemImage: chat.isPinned ? "pin.slash" : "pin") {
            Task { await chatList.togglePin(chat) }
        }
    }

    private func renameButton(_ chat: ChatSummary) -> some View {
        Button("Rename", systemImage: "pencil") {
            newTitle = chat.title
            renaming = chat
        }
    }

    private func deleteButton(_ chat: ChatSummary) -> some View {
        Button("Delete", systemImage: "trash", role: .destructive) {
            Task { await delete(chat) }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if chatList.chats.isEmpty {
            if let error = chatList.loadError {
                ContentUnavailableView {
                    Label("Can't reach the server", systemImage: "wifi.exclamationmark")
                } description: {
                    Text(error)
                } actions: {
                    Button("Settings", action: showSettings)
                    Button("Retry") { Task { await refresh() } }
                }
            } else {
                ContentUnavailableView("No chats yet", systemImage: "bubble.left.and.bubble.right")
            }
        }
    }
}

private struct NewChatMenu: View {
    @Environment(ModelCatalog.self) private var catalog
    let create: (_ providerID: String?, _ model: String?) async -> Void

    var body: some View {
        Menu("New Chat", systemImage: "square.and.pencil") {
            ForEach(catalog.reachableProviders) { provider in
                Section(provider.name) {
                    ForEach(provider.models, id: \.self) { model in
                        Button(model) {
                            Task { await create(provider.id, model) }
                        }
                    }
                }
            }
        } primaryAction: {
            Task { await create(nil, nil) }
        }
        .keyboardShortcut("n", modifiers: .command)
    }
}

private struct ChatRow: View {
    let chat: ChatSummary

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ChatAvatar(chatID: chat.id)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(chat.title)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(ChatTimestamp.text(for: chat.updatedAt))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(chat.preview ?? chat.model)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 4)
    }
}
