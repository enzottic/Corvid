import CorvidShared
import Foundation

enum Recurrence {
    /// The first occurrence of a repeating item after `date`, keeping the start's wall-clock time.
    /// Counted from `start` every time, so a monthly item on the 31st stays on the last day of short months
    /// instead of drifting to the 28th.
    static func next(after date: Date, startsAt start: Date, repeats: RepeatFrequency, calendar: Calendar = .current) -> Date {
        switch repeats {
        case .weekdays:
            var day = max(1, (calendar.dateComponents([.day], from: start, to: date).day ?? 0))
            while true {
                if let candidate = calendar.date(byAdding: .day, value: day, to: start), candidate > date,
                   !calendar.isDateInWeekend(candidate) {
                    return candidate
                }
                day += 1
            }
        default:
            let (component, approximateSeconds): (Calendar.Component, Double) = switch repeats {
            case .hourly: (.hour, 3_600)
            case .daily: (.day, 86_400)
            case .weekly: (.weekOfYear, 604_800)
            default: (.month, 2_678_400)
            }
            // Jump close to `date` (slightly under, so DST and short months can't overshoot), then step.
            var step = max(1, Int(date.timeIntervalSince(start) / (approximateSeconds * 1.1)))
            while true {
                if let candidate = calendar.date(byAdding: component, value: step, to: start), candidate > date {
                    return candidate
                }
                step += 1
            }
        }
    }
}

/// Scheduled reminders and tasks, saved in `schedules.json`.
actor ScheduleStore {
    private let fileURL: URL
    private var items: [ScheduledItem]
    private var calendar: Calendar

    init(directory: URL, calendar: Calendar = .current) {
        fileURL = directory.appendingPathComponent("schedules.json")
        self.calendar = calendar
        if let data = try? Data(contentsOf: fileURL) {
            do {
                items = try JSONDecoder.corvid.decode([ScheduledItem].self, from: data)
            } catch {
                print("WARNING: schedules.json could not be read (\(error)). Starting with no schedules.")
                items = []
            }
        } else {
            items = []
        }
    }

    /// Upcoming items first, finished ones last.
    func all(persona: UUID? = nil) -> [ScheduledItem] {
        items
            .filter { persona == nil || $0.personaID == persona }
            .sorted { lhs, rhs in
                switch (lhs.nextRunAt, rhs.nextRunAt) {
                case let (l?, r?): return l < r
                case (nil, nil): return (lhs.lastRunAt ?? lhs.createdAt) > (rhs.lastRunAt ?? rhs.createdAt)
                case (nil, _): return false
                case (_, nil): return true
                }
            }
    }

    /// Repeats keep their wall-clock time in this calendar's zone; set when the user's time zone changes.
    func setCalendar(_ calendar: Calendar) {
        self.calendar = calendar
    }

    func get(_ id: UUID) -> ScheduledItem? {
        items.first { $0.id == id }
    }

    func add(_ item: ScheduledItem) {
        items.append(item)
        pruneFinished()
        persist()
    }

    /// Items whose time has come, skipping paused ones.
    func due(at now: Date) -> [ScheduledItem] {
        items.filter { !$0.isPaused && ($0.nextRunAt.map { $0 <= now } ?? false) }
    }

    /// Records that `id` ran and moves it to its next occurrence (or finishes it). Missed repeats
    /// while the server was off are skipped rather than run back to back.
    func markRan(_ id: UUID, at now: Date) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].lastRunAt = now
        if let repeats = items[index].repeats {
            items[index].nextRunAt = Recurrence.next(after: now, startsAt: items[index].startsAt, repeats: repeats, calendar: calendar)
        } else {
            items[index].nextRunAt = nil
        }
        persist()
    }

    func setResult(_ result: String, for id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].lastResult = result
        persist()
    }

    func setPaused(_ paused: Bool, for id: UUID, now: Date = Date()) -> ScheduledItem? {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return nil }
        items[index].isPaused = paused
        // A repeating item unpaused after its time doesn't fire for the missed run.
        if !paused, let repeats = items[index].repeats, let next = items[index].nextRunAt, next <= now {
            items[index].nextRunAt = Recurrence.next(after: now, startsAt: items[index].startsAt, repeats: repeats, calendar: calendar)
        }
        persist()
        return items[index]
    }

    @discardableResult
    func delete(_ id: UUID) -> ScheduledItem? {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = items.remove(at: index)
        persist()
        return removed
    }

    func deleteAll(persona: UUID) {
        items.removeAll { $0.personaID == persona }
        persist()
    }

    /// Keeps the 50 most recent finished one-time items so the list doesn't grow forever.
    private func pruneFinished() {
        let finished = items.filter(\.isFinished).sorted { ($0.lastRunAt ?? $0.createdAt) > ($1.lastRunAt ?? $1.createdAt) }
        guard finished.count > 50 else { return }
        let dropped = Set(finished.dropFirst(50).map(\.id))
        items.removeAll { dropped.contains($0.id) }
    }

    private func persist() {
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder.corvid.encode(items) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
