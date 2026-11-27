import CorvidShared
import Foundation
import SwiftAgentCore

enum ScheduleToolError: LocalizedError {
    case missing(String)
    case badTime(String)
    case inThePast(String)
    case notFound(String)
    case ambiguous(String)

    var errorDescription: String? {
        switch self {
        case .missing(let field): return "Missing \(field)."
        case .badTime(let raw): return "Couldn't read the time \"\(raw)\". Use local time like 2026-11-28T09:00, or in_minutes."
        case .inThePast(let now): return "That time has already passed. It's now \(now)."
        case .notFound(let query): return "No scheduled item matches \"\(query)\". Use list_scheduled to see them."
        case .ambiguous(let matches): return "More than one item matches: \(matches). Pass its id."
        }
    }
}

/// Tools for setting reminders and scheduled tasks. Built per run, since each acts for one persona.
enum ScheduleTools {
    static let names: Set<String> = ["set_reminder", "schedule_task", "list_scheduled", "cancel_scheduled"]

    static func make(schedules: ScheduleStore, personaID: UUID, calendar: Calendar = .current) -> [AgentTool] {
        [
            CreateScheduleTool(kind: .reminder, schedules: schedules, personaID: personaID, calendar: calendar),
            CreateScheduleTool(kind: .task, schedules: schedules, personaID: personaID, calendar: calendar),
            ListScheduledTool(schedules: schedules, personaID: personaID, calendar: calendar),
            CancelScheduledTool(schedules: schedules, personaID: personaID),
        ]
    }

    static let timeProperties: [String: JSONValue] = [
        "at": .object([
            "type": .string("string"),
            "description": .string("When, in the user's local time: YYYY-MM-DDTHH:MM (e.g. 2026-11-28T09:00). Use this or in_minutes."),
        ]),
        "in_minutes": .object([
            "type": .string("number"),
            "description": .string("Minutes from now, for relative times like \"in 20 minutes\". Use this or at."),
        ]),
        "repeat": .object([
            "type": .string("string"),
            "enum": .array(RepeatFrequency.allCases.map { .string($0.rawValue) }),
            "description": .string("Leave out for a one-time item. Repeats keep the first time's clock time."),
        ]),
    ]

    /// Reads `at` or `in_minutes`. Times without a UTC offset are in the server's time zone.
    static func time(from input: JSONObject, now: Date, calendar: Calendar) throws -> Date {
        if let minutes = input["in_minutes"]?.doubleValue ?? input["in_minutes"]?.stringValue.flatMap(Double.init) {
            guard minutes > 0 else { throw ScheduleToolError.inThePast(format(now, calendar: calendar)) }
            return now.addingTimeInterval(minutes * 60)
        }
        guard let raw = input["at"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            throw ScheduleToolError.missing("at or in_minutes")
        }
        guard let date = parse(raw, calendar: calendar) else { throw ScheduleToolError.badTime(raw) }
        // A minute of slack for "now"-ish requests that took a moment to write.
        guard date > now.addingTimeInterval(-60) else { throw ScheduleToolError.inThePast(format(now, calendar: calendar)) }
        return max(date, now.addingTimeInterval(5))
    }

    static func parse(_ raw: String, calendar: Calendar) -> Date? {
        let iso = ISO8601DateFormatter()
        for options: ISO8601DateFormatter.Options in [[.withInternetDateTime], [.withInternetDateTime, .withFractionalSeconds]] {
            iso.formatOptions = options
            if let date = iso.date(from: raw) { return date }
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: raw) { return date }
        }
        return nil
    }

    static func format(_ date: Date, calendar: Calendar) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "EEEE, MMMM d 'at' h:mm a zzz"
        return formatter.string(from: date)
    }

    static func describe(_ item: ScheduledItem, calendar: Calendar) -> String {
        var parts = ["[\(shortID(item.id))] \(item.kind == .reminder ? "Reminder" : "Task"): \(item.title)"]
        if let next = item.nextRunAt {
            parts.append("next \(format(next, calendar: calendar))")
        } else {
            parts.append("done")
        }
        if let repeats = item.repeats { parts.append(repeats.label.lowercased()) }
        if item.isPaused { parts.append("paused") }
        return parts.joined(separator: ", ")
    }

    static func shortID(_ id: UUID) -> String {
        String(id.uuidString.prefix(8)).lowercased()
    }

    static func clip(_ text: String, to limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit - 1)) + "…" : text
    }
}

struct CreateScheduleTool: AgentTool {
    let kind: ScheduledItem.Kind
    let schedules: ScheduleStore
    let personaID: UUID
    let calendar: Calendar
    var now: () -> Date = Date.init

    var name: String { kind == .reminder ? "set_reminder" : "schedule_task" }

    var description: String {
        switch kind {
        case .reminder:
            return "Remind the user of something later with a push notification. Use for plain reminders (\"remind me to call mom at 5\"). The message is sent as written."
        case .task:
            return "Schedule yourself to do something later, once or on repeat (e.g. a morning news brief, a weather check), and notify the user with the result. Write instructions that make sense on their own when they run."
        }
    }

    let safetyLevel: ToolSafetyLevel = .safe

    var inputSchema: JSONObject {
        var properties = ScheduleTools.timeProperties
        switch kind {
        case .reminder:
            properties["message"] = .object([
                "type": .string("string"),
                "description": .string("The notification text, written to the user, e.g. \"Time to call your mom.\""),
            ])
        case .task:
            properties["title"] = .object([
                "type": .string("string"),
                "description": .string("A short name for the task, e.g. \"Morning news brief\"."),
            ])
            properties["instructions"] = .object([
                "type": .string("string"),
                "description": .string("What to do each time it runs, written as instructions to yourself."),
            ])
        }
        return [
            "type": .string("object"),
            "properties": .object(properties),
            "required": .array(kind == .reminder ? [.string("message")] : [.string("title"), .string("instructions")]),
        ]
    }

    func execute(input: JSONObject) async throws -> String {
        let now = now()
        let at = try ScheduleTools.time(from: input, now: now, calendar: calendar)
        let repeats = input["repeat"]?.stringValue.flatMap(RepeatFrequency.init(rawValue:))
        let title: String
        let message: String
        switch kind {
        case .reminder:
            guard let text = input["message"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                throw ScheduleToolError.missing("message")
            }
            title = ScheduleTools.clip(text, to: 60)
            message = text
        case .task:
            guard let name = input["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
                throw ScheduleToolError.missing("title")
            }
            guard let instructions = input["instructions"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !instructions.isEmpty else {
                throw ScheduleToolError.missing("instructions")
            }
            title = ScheduleTools.clip(name, to: 60)
            message = instructions
        }
        let item = ScheduledItem(personaID: personaID, kind: kind, title: title, message: message, startsAt: at, repeats: repeats, createdAt: now)
        await schedules.add(item)
        return "Scheduled. " + ScheduleTools.describe(item, calendar: calendar)
    }

    func humanReadableSummary(for input: JSONObject) -> String {
        switch kind {
        case .reminder: return "Set a reminder: \(input["message"]?.stringValue ?? "")"
        case .task: return "Schedule \(input["title"]?.stringValue ?? "a task")"
        }
    }
}

struct ListScheduledTool: AgentTool {
    let schedules: ScheduleStore
    let personaID: UUID
    let calendar: Calendar
    let name = "list_scheduled"
    let description = "List your upcoming reminders and scheduled tasks for the user, with their ids."
    let safetyLevel: ToolSafetyLevel = .safe
    let inputSchema: JSONObject = ["type": .string("object"), "properties": .object([:])]

    func execute(input: JSONObject) async throws -> String {
        let items = await schedules.all(persona: personaID).filter { !$0.isFinished }
        guard !items.isEmpty else { return "Nothing scheduled." }
        return items.map { ScheduleTools.describe($0, calendar: calendar) }.joined(separator: "\n")
    }

    func humanReadableSummary(for input: JSONObject) -> String {
        "Check what's scheduled"
    }
}

struct CancelScheduledTool: AgentTool {
    let schedules: ScheduleStore
    let personaID: UUID
    let name = "cancel_scheduled"
    let description = "Cancel one of your reminders or scheduled tasks, by the id list_scheduled shows or by words from its title."
    let safetyLevel: ToolSafetyLevel = .safe
    let inputSchema: JSONObject = [
        "type": .string("object"),
        "properties": .object([
            "id": .object([
                "type": .string("string"),
                "description": .string("The item's id, or text from its title."),
            ])
        ]),
        "required": .array([.string("id")]),
    ]

    func execute(input: JSONObject) async throws -> String {
        let query = (input["id"]?.stringValue ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "[] ").union(.whitespacesAndNewlines))
        guard !query.isEmpty else { throw ScheduleToolError.missing("id") }
        let mine = await schedules.all(persona: personaID).filter { !$0.isFinished }
        var matches = mine.filter { $0.id.uuidString.lowercased().hasPrefix(query.lowercased()) }
        if matches.isEmpty {
            matches = mine.filter { $0.title.localizedCaseInsensitiveContains(query) }
        }
        guard !matches.isEmpty else { throw ScheduleToolError.notFound(query) }
        guard matches.count == 1 else {
            throw ScheduleToolError.ambiguous(matches.map { "[\(ScheduleTools.shortID($0.id))] \($0.title)" }.joined(separator: "; "))
        }
        await schedules.delete(matches[0].id)
        return "Cancelled \(matches[0].title)."
    }

    func humanReadableSummary(for input: JSONObject) -> String {
        "Cancel \(input["id"]?.stringValue ?? "a scheduled item")"
    }
}
