import Foundation

/// The user's time zone, which reminders, schedules and the clock go by.
///
/// The server's own zone is often wrong for this: a Docker container runs in UTC unless told otherwise, and a server
/// can be anywhere. So the app sends the device's zone with each message, and it's saved in `time-zone` for
/// scheduled tasks that run with no app around. Until the app has sent one, it's the server's zone.
final class UserTimeZone: @unchecked Sendable {
    private let lock = NSLock()
    private var zone: TimeZone
    private let fileURL: URL?

    init(directory: URL?) {
        fileURL = directory?.appendingPathComponent("time-zone")
        let saved = fileURL
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
            .flatMap { TimeZone(identifier: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        zone = saved ?? .current
    }

    /// A fixed zone that isn't saved, for tests.
    init(fixed zone: TimeZone) {
        self.zone = zone
        fileURL = nil
    }

    var current: TimeZone {
        lock.withLock { zone }
    }

    /// A Gregorian calendar in the user's zone.
    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = current
        return calendar
    }

    /// Switches to the zone named by an IANA identifier like "America/Chicago". Returns the new zone when it changed,
    /// nil when it's the same zone or not a zone at all.
    @discardableResult
    func update(_ identifier: String) -> TimeZone? {
        guard let new = TimeZone(identifier: identifier) else { return nil }
        let changed: Bool = lock.withLock {
            guard new.identifier != zone.identifier else { return false }
            zone = new
            return true
        }
        guard changed else { return nil }
        if let fileURL {
            try? new.identifier.write(to: fileURL, atomically: true, encoding: .utf8)
        }
        return new
    }
}
