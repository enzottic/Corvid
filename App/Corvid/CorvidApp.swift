import SwiftUI

@main
struct CorvidApp: App {
    @State private var connection: ServerConnection
    @State private var personaList: PersonaListModel
    @State private var catalog: ModelCatalog
    @State private var sessions: ChatSessions

    init() {
        let connection = ServerConnection()
        _connection = State(initialValue: connection)
        _personaList = State(initialValue: PersonaListModel(connection: connection))
        _catalog = State(initialValue: ModelCatalog(connection: connection))
        _sessions = State(initialValue: ChatSessions(connection: connection))
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(connection)
                .environment(personaList)
                .environment(catalog)
                .environment(sessions)
        }
        #if os(macOS)
        Settings {
            NavigationStack { SettingsView() }
                .environment(connection)
                .environment(catalog)
                .frame(width: 460, height: 320)
        }
        #endif
    }
}
