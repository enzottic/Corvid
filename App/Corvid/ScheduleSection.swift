import CorvidClient
import SwiftUI

/// Reminders and scheduled tasks, for one persona or (with `personaID` nil) all of them.
struct ScheduleSection: View {
    var personaID: UUID?
    var personaName: (UUID) -> String? = { _ in nil }
    @Environment(ServerConnection.self) private var connection
    @State private var items: [ScheduledItem] = []
    @State private var errorMessage: String?
    @State private var showsFinished = false

    private var upcoming: [ScheduledItem] { items.filter { !$0.isFinished } }
    private var finished: [ScheduledItem] { items.filter(\.isFinished) }

    var body: some View {
        Section {
            if upcoming.isEmpty {
                Text(personaID == nil
                     ? "Nothing scheduled. Ask a persona to remind you of something or to do a task on a schedule."
                     : "Nothing scheduled. Ask in the chat, like \"remind me at 5 to call Mom\" or \"every morning at 8, send me the news\".")
                    .foregroundStyle(.secondary)
            }
            ForEach(upcoming) { item in
                row(item)
            }
            .onDelete { offsets in offsets.map { upcoming[$0] }.forEach(delete) }
            if !finished.isEmpty {
                DisclosureGroup("Done (\(finished.count))", isExpanded: $showsFinished) {
                    ForEach(finished) { row($0) }
                        .onDelete { offsets in offsets.map { finished[$0] }.forEach(delete) }
                }
            }
            if let errorMessage {
                Text(errorMessage).font(.callout).foregroundStyle(.red)
            }
        } header: {
            Text("Scheduled")
        } footer: {
            Text("Reminders and tasks your personas set up. Each one sends a notification when it comes due. Swipe or right-click to pause or delete.")
        }
        .task(id: connection.settings) { await load() }
    }

    private func row(_ item: ScheduledItem) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: item.kind == .reminder ? "bell" : "sparkles")
                .foregroundStyle(item.isPaused || item.isFinished ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .foregroundStyle(item.isFinished ? .secondary : .primary)
                Text(detail(item))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if item.kind == .task, let result = item.lastResult {
                    Text(result)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            #if os(macOS)
            Spacer()
            if !item.isFinished {
                Button(item.isPaused ? "Resume" : "Pause", systemImage: item.isPaused ? "play" : "pause") { togglePause(item) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            }
            Button("Delete", systemImage: "trash", role: .destructive) { delete(item) }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
            #endif
        }
        .contextMenu {
            if !item.isFinished {
                Button(item.isPaused ? "Resume" : "Pause", systemImage: item.isPaused ? "play" : "pause") { togglePause(item) }
            }
            Button("Delete", systemImage: "trash", role: .destructive) { delete(item) }
        }
        #if os(iOS)
        .swipeActions(edge: .leading) {
            if !item.isFinished {
                Button(item.isPaused ? "Resume" : "Pause", systemImage: item.isPaused ? "play" : "pause") { togglePause(item) }
                    .tint(.orange)
            }
        }
        #endif
    }

    private func detail(_ item: ScheduledItem) -> String {
        var parts: [String] = []
        if personaID == nil, let name = personaName(item.personaID) { parts.append(name) }
        if item.isPaused {
            parts.append("Paused")
        } else if let next = item.nextRunAt {
            parts.append(next.formatted(.relative(presentation: .named)).capitalizedFirst + ", " + next.formatted(date: .abbreviated, time: .shortened))
        } else if let last = item.lastRunAt {
            parts.append("Ran " + last.formatted(date: .abbreviated, time: .shortened))
        }
        if let repeats = item.repeats { parts.append(repeats.label) }
        return parts.joined(separator: " · ")
    }

    private func load() async {
        do {
            items = try await connection.api.schedules(persona: personaID)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func togglePause(_ item: ScheduledItem) {
        Task {
            do {
                let updated = try await connection.api.updateSchedule(item.id, UpdateScheduleRequest(isPaused: !item.isPaused))
                if let index = items.firstIndex(where: { $0.id == item.id }) { items[index] = updated }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func delete(_ item: ScheduledItem) {
        items.removeAll { $0.id == item.id }
        Task {
            do {
                try await connection.api.deleteSchedule(item.id)
            } catch {
                errorMessage = error.localizedDescription
                await load()
            }
        }
    }
}

/// Permission, server push setup, and a test button.
struct NotificationSection: View {
    @Environment(ServerConnection.self) private var connection
    @Environment(NotificationManager.self) private var notifications
    @State private var serverStatus: NotificationStatus?
    @State private var testResult: String?
    @State private var testing = false

    var body: some View {
        Section {
            LabeledContent("This device") {
                switch notifications.authorization {
                case .notDetermined:
                    Button("Allow") { Task { await notifications.requestPermission(); await load() } }
                case .denied:
                    Text("Off in system settings")
                default:
                    Text(notifications.registrationError == nil ? "On" : "Allowed, not registered")
                }
            }
            if let serverStatus {
                LabeledContent("Server push", value: serverStatus.isConfigured ? "Set up" : "Not set up")
                if serverStatus.isConfigured {
                    Button(testing ? "Sending…" : "Send Test Notification") { Task { await test() } }
                        .disabled(testing || serverStatus.deviceCount == 0)
                }
            }
            if let message = notifications.registrationError ?? testResult {
                Text(message).font(.callout).foregroundStyle(.secondary)
            }
        } header: {
            Text("Notifications")
        } footer: {
            if serverStatus?.isConfigured == false {
                Text("The server needs an APNs key before it can send notifications. On the Mac, run scripts/corvid apns-key with the .p8 key from developer.apple.com.")
            } else {
                Text("Reminders and scheduled tasks notify every device you've allowed.")
            }
        }
        .task(id: connection.settings) {
            await notifications.refresh()
            await load()
        }
    }

    private func load() async {
        serverStatus = try? await connection.api.notificationStatus()
    }

    private func test() async {
        testing = true
        defer { testing = false }
        do {
            let delivered = try await connection.api.sendTestNotification()
            testResult = delivered == 0 ? "No device accepted it. Check the server log." : "Sent to \(delivered) device(s)."
        } catch {
            testResult = error.localizedDescription
        }
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
