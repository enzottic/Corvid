import CorvidShared
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import SwiftAgentCore
import XCTest
@testable import CorvidServer

final class RecurrenceTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }()

    private func date(_ text: String) -> Date {
        ScheduleTools.parse(text, calendar: calendar)!
    }

    func testDailyKeepsClockTimeAcrossDST() {
        // DST ends Nov 1, 2026 in New York.
        let start = date("2026-10-31T09:00")
        let next = Recurrence.next(after: date("2026-10-31T10:00"), startsAt: start, repeats: .daily, calendar: calendar)
        XCTAssertEqual(next, date("2026-11-01T09:00"))
    }

    func testWeekdaysSkipWeekends() {
        let friday = date("2026-11-27T08:00")
        XCTAssertEqual(Recurrence.next(after: friday, startsAt: friday, repeats: .weekdays, calendar: calendar), date("2026-11-30T08:00"))
    }

    func testMonthlyFromThe31stDoesNotDrift() {
        let start = date("2026-01-31T12:00")
        let feb = Recurrence.next(after: start, startsAt: start, repeats: .monthly, calendar: calendar)
        XCTAssertEqual(feb, date("2026-02-28T12:00"))
        XCTAssertEqual(Recurrence.next(after: feb, startsAt: start, repeats: .monthly, calendar: calendar), date("2026-03-31T12:00"))
    }

    func testLongDowntimeJumpsToTheNextFutureRun() {
        let start = date("2025-01-01T07:00")
        let now = date("2026-11-27T12:00")
        XCTAssertEqual(Recurrence.next(after: now, startsAt: start, repeats: .hourly, calendar: calendar), date("2026-11-27T13:00"))
        XCTAssertEqual(Recurrence.next(after: now, startsAt: start, repeats: .weekly, calendar: calendar), date("2026-12-02T07:00"))
    }
}

final class ScheduleToolTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Phoenix")!
        return calendar
    }()

    private func makeStore() -> ScheduleStore {
        ScheduleStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), calendar: calendar)
    }

    func testLocalTimesUseTheServerZoneAndPastTimesAreRejected() throws {
        let now = ScheduleTools.parse("2026-11-27T10:00", calendar: calendar)!
        let at = try ScheduleTools.time(from: ["at": .string("2026-11-27T17:30")], now: now, calendar: calendar)
        XCTAssertEqual(at, ScheduleTools.parse("2026-11-28T00:30:00Z", calendar: calendar))
        XCTAssertEqual(try ScheduleTools.time(from: ["in_minutes": .string("20")], now: now, calendar: calendar), now.addingTimeInterval(1_200))
        XCTAssertThrowsError(try ScheduleTools.time(from: ["at": .string("2026-11-27T08:00")], now: now, calendar: calendar))
        XCTAssertThrowsError(try ScheduleTools.time(from: ["at": .string("tomorrow-ish")], now: now, calendar: calendar))
    }

    func testCreateListAndCancel() async throws {
        let store = makeStore()
        let persona = UUID()
        let tools = ScheduleTools.make(schedules: store, personaID: persona, calendar: calendar)
        let tool = { (name: String) in tools.first { $0.name == name }! }

        _ = try await tool("set_reminder").execute(input: ["message": .string("Call mom"), "in_minutes": .number(30)])
        _ = try await tool("schedule_task").execute(input: [
            "title": .string("Morning news"), "instructions": .string("Summarize the news"),
            "in_minutes": .number(60), "repeat": .string("daily"),
        ])
        let other = ScheduleTools.make(schedules: store, personaID: UUID(), calendar: calendar)
        _ = try await other[0].execute(input: ["message": .string("Not mine"), "in_minutes": .number(5)])

        let listed = try await tool("list_scheduled").execute(input: [:])
        XCTAssertTrue(listed.contains("Call mom"))
        XCTAssertTrue(listed.contains("every day"))
        XCTAssertFalse(listed.contains("Not mine"))

        _ = try await tool("cancel_scheduled").execute(input: ["id": .string("news")])
        let remaining = await store.all(persona: persona)
        XCTAssertEqual(remaining.map(\.title), ["Call mom"])
        XCTAssertEqual(remaining.first?.kind, .reminder)
    }

    func testRepeatingItemsAdvanceAndOneTimeItemsFinish() async {
        let store = makeStore()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let once = ScheduledItem(personaID: UUID(), kind: .reminder, title: "a", message: "a", startsAt: start)
        let daily = ScheduledItem(personaID: UUID(), kind: .task, title: "b", message: "b", startsAt: start, repeats: .daily)
        await store.add(once)
        await store.add(daily)
        let later = start.addingTimeInterval(90)
        let due = await store.due(at: later)
        XCTAssertEqual(Set(due.map(\.id)), [once.id, daily.id])
        await store.markRan(once.id, at: later)
        await store.markRan(daily.id, at: later)
        let onceAfter = await store.get(once.id)
        let dailyAfter = await store.get(daily.id)
        let dueAfter = await store.due(at: later)
        XCTAssertNil(onceAfter?.nextRunAt)
        XCTAssertEqual(dailyAfter?.nextRunAt, start.addingTimeInterval(86_400))
        XCTAssertTrue(dueAfter.isEmpty)
    }
}

final class ScheduledNoteTests: XCTestCase {
    func testNotesShowAsScheduledMarkers() {
        let item = ScheduledItem(personaID: UUID(), kind: .task, title: "Weather", message: "Check the weather", startsAt: Date())
        let items = DisplayMapping.items(from: [
            .text(role: .user, ScheduledNote.text(for: item)),
            .text(role: .assistant, "Sunny, 72°."),
        ])
        XCTAssertEqual(items.map(\.kind), [.scheduled, .assistant])
        XCTAssertEqual(items[0].text, "Task: Weather")
        XCTAssertEqual(Scheduler.lastReply(in: [.text(role: .user, "hi"), .text(role: .assistant, "old"),
                                                .text(role: .user, ScheduledNote.text(for: item)), .text(role: .assistant, "Sunny.")]), "Sunny.")
    }

    func testDueReminderLandsInTheConversation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = PersonaStore(directory: directory)
        let persona = try await store.create(CreatePersonaRequest(name: "Corvid"), providerID: "omlx", model: "m")
        let schedules = ScheduleStore(directory: directory)
        let config = ServerConfig.fromEnvironment(["CORVID_DATA_DIR": directory.path])
        let runs = RunManager(
            store: store, config: config, keys: ProviderKeys(endpoints: config.providers, directory: directory),
            tools: [], memory: MemoryStore(directory: directory), schedules: schedules
        )
        let scheduler = Scheduler(schedules: schedules, store: store, runs: runs, notifier: Notifier(directory: directory, credentials: nil))
        let item = ScheduledItem(personaID: persona.id, kind: .reminder, title: "Trash", message: "Take out the trash.", startsAt: Date())
        await schedules.add(item)

        await scheduler.tick(now: Date().addingTimeInterval(1))

        let messages = await store.get(persona.id)?.messages ?? []
        XCTAssertEqual(messages.map(\.textContent), [ScheduledNote.text(for: item), "Take out the trash."])
        let fired = await schedules.get(item.id)
        let preview = await store.get(persona.id)?.persona.preview
        XCTAssertNil(fired?.nextRunAt)
        XCTAssertEqual(preview, "Take out the trash.")
    }
}

final class NotifierTests: XCTestCase {
    func testJWTIsSignedWithTheKey() throws {
        let key = P256.Signing.PrivateKey()
        let credentials = APNsCredentials(keyID: "ABC123", teamID: "TEAM", topic: "t", privateKey: key)
        let parts = Notifier.makeJWT(credentials, issuedAt: Date(timeIntervalSince1970: 1_000)).split(separator: ".").map(String.init)
        XCTAssertEqual(parts.count, 3)
        func decode(_ s: String) -> Data {
            var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            while b.count % 4 != 0 { b += "=" }
            return Data(base64Encoded: b)!
        }
        XCTAssertEqual(String(decoding: decode(parts[0]), as: UTF8.self), #"{"alg":"ES256","kid":"ABC123"}"#)
        XCTAssertEqual(String(decoding: decode(parts[1]), as: UTF8.self), #"{"iss":"TEAM","iat":1000}"#)
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: decode(parts[2]))
        XCTAssertTrue(key.publicKey.isValidSignature(signature, for: Data("\(parts[0]).\(parts[1])".utf8)))
    }

    func testPayloadCarriesThePersona() throws {
        let id = UUID()
        let json = try JSONSerialization.jsonObject(with: Notifier.payload(for: PushMessage(title: "T", subtitle: "S", body: "B", personaID: id))) as! [String: Any]
        let aps = json["aps"] as! [String: Any]
        XCTAssertEqual((aps["alert"] as! [String: String])["subtitle"], "S")
        XCTAssertEqual(aps["thread-id"] as? String, id.uuidString)
        XCTAssertEqual(json["personaID"] as? String, id.uuidString)
    }
}
