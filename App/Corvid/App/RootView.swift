import CorvidClient
import SwiftUI

/// What the persona editor sheet is showing.
private enum EditorTarget: Identifiable {
    case new
    case edit(Persona)

    var id: String {
        switch self {
        case .new: return "new"
        case .edit(let persona): return persona.id.uuidString
        }
    }
}

struct RootView: View {
    @Environment(ServerConnection.self) private var connection
    @Environment(PersonaListModel.self) private var personaList
    @Environment(ModelCatalog.self) private var catalog
    @Environment(ChatSessions.self) private var sessions
    @Environment(NotificationManager.self) private var notifications
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedPersonaID: UUID?
    @State private var showingSettings = false
    @State private var editor: EditorTarget?
    @State private var loadedSettings: CorvidConnection?

    var body: some View {
        NavigationSplitView {
            PersonaSidebar(
                selection: $selectedPersonaID,
                showSettings: { showingSettings = true },
                newPersona: { editor = .new },
                refresh: refresh,
                edit: { editor = .edit($0) },
                clear: clear,
                delete: delete
            )
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("New Persona", systemImage: "plus") { editor = .new }
                        .keyboardShortcut("n", modifiers: .command)
                }
                #if os(iOS)
                ToolbarItem(placement: .topBarLeading) {
                    Button("Settings", systemImage: "gearshape") { showingSettings = true }
                }
                #endif
            }
        } detail: {
            if let id = selectedPersonaID {
                ChatView(
                    model: sessions.session(
                        for: id,
                        initialPersona: personaList.persona(id),
                        onPersonaChange: personaList.moveToTop
                    ),
                    edit: { if let persona = personaList.persona(id) { editor = .edit(persona) } }
                )
                .id(id)
            } else {
                ContentUnavailableView("Pick a persona", systemImage: "person.2", description: Text("Or make a new one to chat with."))
            }
        }
        .sheet(isPresented: $showingSettings) {
            NavigationStack { SettingsView() }
        }
        .sheet(item: $editor) { target in
            NavigationStack {
                switch target {
                case .new:
                    PersonaEditor(persona: nil) { selectedPersonaID = $0.id }
                case .edit(let persona):
                    PersonaEditor(persona: persona) { sessions.update($0) }
                }
            }
        }
        .task(id: connection.settings) {
            // Switching servers drops chats from the old one; the first load keeps a persona a tapped notification opened.
            if let loadedSettings, loadedSettings != connection.settings {
                sessions.closeAll()
                selectedPersonaID = nil
            }
            loadedSettings = connection.settings
            await refresh()
            await notifications.refresh()
        }
        .onChange(of: selectedPersonaID, initial: true) { _, id in
            notifications.visiblePersonaID = id
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                sessions.reload()
                Task { await refresh() }
            }
        }
        .onChange(of: notifications.arrivals?.count) {
            guard let id = notifications.arrivals?.personaID else { return }
            sessions.reload(id)
            Task { await personaList.refresh() }
        }
        .onChange(of: notifications.personaToOpen, initial: true) { _, id in
            guard let id else { return }
            selectedPersonaID = id
            notifications.personaToOpen = nil
        }
    }

    private func refresh() async {
        async let personas: Void = personaList.refresh()
        async let models: Void = catalog.refresh()
        _ = await (personas, models)
    }

    private func clear(_ persona: Persona) async {
        if let cleared = await personaList.clearConversation(persona) {
            sessions.cleared(cleared)
        }
    }

    private func delete(_ persona: Persona) async {
        sessions.close(persona.id)
        if selectedPersonaID == persona.id { selectedPersonaID = nil }
        await personaList.delete(persona)
    }
}

private struct PersonaSidebar: View {
    @Environment(PersonaListModel.self) private var personaList
    @Binding var selection: UUID?
    let showSettings: () -> Void
    let newPersona: () -> Void
    let refresh: () async -> Void
    let edit: (Persona) -> Void
    let clear: (Persona) async -> Void
    let delete: (Persona) async -> Void
    @State private var searchText = ""
    @State private var confirming: PendingConfirmation?

    private struct PendingConfirmation {
        enum Action { case clear, delete }
        let action: Action
        let persona: Persona
    }

    private var visiblePersonas: [Persona] {
        guard !searchText.isEmpty else { return personaList.personas }
        return personaList.personas.filter {
            $0.name.localizedCaseInsensitiveContains(searchText)
                || ($0.preview?.localizedCaseInsensitiveContains(searchText) ?? false)
        }
    }

    var body: some View {
        List(selection: $selection) {
            // Favorites come first: the list is sorted that way.
            grid(visiblePersonas)
        }
        .navigationTitle("Personas")
        .searchable(text: $searchText, placement: .sidebar)
        .overlay { emptyState }
        .refreshable { await refresh() }
        .confirmationDialog(
            confirmationTitle,
            isPresented: isConfirming,
            titleVisibility: .visible,
            presenting: confirming
        ) { pending in
            switch pending.action {
            case .clear:
                Button("Clear Conversation", role: .destructive) { Task { await clear(pending.persona) } }
            case .delete:
                Button("Delete Persona", role: .destructive) { Task { await delete(pending.persona) } }
            }
        } message: { pending in
            switch pending.action {
            case .clear: Text("\(pending.persona.name) stays, but every message is erased. This can't be undone.")
            case .delete: Text("\(pending.persona.name) and the whole conversation are erased. This can't be undone.")
            }
        }
    }

    private var confirmationTitle: String {
        guard let confirming else { return "" }
        switch confirming.action {
        case .clear: return "Clear your conversation with \(confirming.persona.name)?"
        case .delete: return "Delete \(confirming.persona.name)?"
        }
    }

    private var isConfirming: Binding<Bool> {
        Binding { confirming != nil } set: { if !$0 { confirming = nil } }
    }

    /// Every persona as a big avatar tile, like pinned conversations in Messages.
    private func grid(_ personas: [Persona]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 88), spacing: 8)], spacing: 14) {
            ForEach(personas) { persona in
                // A List cell honors only one context menu, so each tile is a Menu instead:
                // tap opens the chat, long-press (or right-click) shows that persona's actions.
                Menu {
                    menu(for: persona)
                } label: {
                    PersonaTile(persona: persona, isSelected: selection == persona.id)
                } primaryAction: {
                    selection = persona.id
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
            }
        }
        .padding(.vertical, 6)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 8, trailing: 8))
        .selectionDisabled()
    }

    @ViewBuilder
    private func menu(for persona: Persona) -> some View {
        Button("Edit", systemImage: "slider.horizontal.3") { edit(persona) }
        favoriteButton(persona)
        Divider()
        Button("Clear Conversation", systemImage: "eraser") {
            confirming = PendingConfirmation(action: .clear, persona: persona)
        }
        deleteButton(persona)
    }

    private func favoriteButton(_ persona: Persona) -> some View {
        Button(persona.isPinned ? "Remove from Favorites" : "Add to Favorites",
               systemImage: persona.isPinned ? "star.slash" : "star") {
            Task { await personaList.toggleFavorite(persona) }
        }
    }

    private func deleteButton(_ persona: Persona) -> some View {
        Button("Delete", systemImage: "trash", role: .destructive) {
            confirming = PendingConfirmation(action: .delete, persona: persona)
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if personaList.personas.isEmpty {
            if let error = personaList.loadError {
                ContentUnavailableView {
                    Label("Can't reach the server", systemImage: "wifi.exclamationmark")
                } description: {
                    Text(error)
                } actions: {
                    Button("Settings", action: showSettings)
                    Button("Retry") { Task { await refresh() } }
                }
            } else {
                ContentUnavailableView {
                    Label("No personas yet", systemImage: "person.2")
                } description: {
                    Text("Make a persona, like a programmer, a tutor or an expert on something you love, and keep one ongoing conversation with it.")
                } actions: {
                    Button("New Persona", action: newPersona)
                        .buttonStyle(.borderedProminent)
                }
            }
        }
    }
}

/// A persona's avatar and name. A favorite wears a star.
private struct PersonaTile: View {
    let persona: Persona
    let isSelected: Bool

    var body: some View {
        VStack(spacing: 6) {
            PersonaAvatar(style: persona.avatar, size: 64)
                .padding(3)
                .overlay {
                    if isSelected {
                        Circle().strokeBorder(.tint, lineWidth: 2.5)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if persona.isPinned {
                        Image(systemName: "star.fill")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(5)
                            .background(.orange, in: .circle)
                            // A ring in the background color separates it from the avatar.
                            .overlay { Circle().stroke(.background, lineWidth: 2) }
                    }
                }
            Text(persona.name)
                .font(.caption)
                .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(persona.isPinned ? "\(persona.name), favorite" : persona.name)
        .accessibilityAddTraits(.isButton)
    }
}
