import SwiftUI

@main
struct CorvidApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #else
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #endif
    @State private var connection: ServerConnection
    @State private var personaList: PersonaListModel
    @State private var catalog: ModelCatalog
    @State private var sessions: ChatSessions
    @State private var notifications: NotificationManager

    init() {
        let connection = ServerConnection()
        _connection = State(initialValue: connection)
        _personaList = State(initialValue: PersonaListModel(connection: connection))
        _catalog = State(initialValue: ModelCatalog(connection: connection))
        let notifications = NotificationManager(connection: connection)
        AppDelegate.notifications = notifications
        _notifications = State(initialValue: notifications)
        let sessions = ChatSessions(connection: connection)
        // Ask for permission the first time a persona schedules something, when it makes sense to.
        sessions.onScheduled = { Task { await notifications.requestPermissionIfUndecided() } }
        _sessions = State(initialValue: sessions)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(connection)
                .environment(personaList)
                .environment(catalog)
                .environment(sessions)
                .environment(notifications)
        }
        #if os(macOS)
        Settings {
            NavigationStack { SettingsView() }
                .environment(connection)
                .environment(catalog)
                .environment(personaList)
                .environment(notifications)
                .frame(width: 460, height: 520)
        }
        #endif
    }
}
