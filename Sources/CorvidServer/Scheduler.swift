import CorvidShared
import Foundation
import SwiftAgentCore

/// The note a due item leaves in the conversation. It starts with `prefix` so the transcript can
/// show it as a small marker instead of a message from the user.
enum ScheduledNote {
    static let prefix = "[Scheduled] "

    static func text(for item: ScheduledItem) -> String {
        switch item.kind {
        case .reminder:
            return "\(prefix)Reminder: \(item.title)"
        case .task:
            return """
            \(prefix)Task: \(item.title)
            The user set this up earlier and isn't watching live. Do it now, then reply with a short, \
            self-contained result: your reply becomes their notification.

            \(item.message)
            """
        }
    }

    /// What the transcript shows for a note, or nil if `text` isn't one.
    static func label(_ text: String) -> String? {
        guard text.hasPrefix(prefix) else { return nil }
        return text.dropFirst(prefix.count).split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
    }
}

/// Fires due reminders and tasks.
actor Scheduler {
    private let schedules: ScheduleStore
    private let store: PersonaStore
    private let runs: RunManager
    private let notifier: Notifier
    private var loop: Task<Void, Never>?
    static let tickInterval: Duration = .seconds(10)

    init(schedules: ScheduleStore, store: PersonaStore, runs: RunManager, notifier: Notifier) {
        self.schedules = schedules
        self.store = store
        self.runs = runs
        self.notifier = notifier
    }

    func start() {
        guard loop == nil else { return }
        loop = Task {
            while !Task.isCancelled {
                await tick()
                try? await Task.sleep(for: Self.tickInterval)
            }
        }
    }

    func tick(now: Date = Date()) async {
        for item in await schedules.due(at: now) {
            guard let persona = await store.get(item.personaID)?.persona else {
                await schedules.delete(item.id)
                continue
            }
            // Wait for a reply in progress; the next tick tries again.
            guard await runs.activeRunID(forPersona: item.personaID) == nil else { continue }

            switch item.kind {
            case .reminder:
                do {
                    try await runs.deliverNote(
                        personaID: item.personaID,
                        note: ScheduledNote.text(for: item),
                        reply: item.message
                    )
                } catch {
                    continue
                }
                await schedules.markRan(item.id, at: now)
                await notifier.send(PushMessage(title: persona.name, body: item.message, personaID: persona.id))
            case .task:
                let runID: UUID
                do {
                    runID = try await runs.start(personaID: item.personaID, text: ScheduledNote.text(for: item))
                } catch RunError.alreadyRunning, RunError.busy {
                    continue
                } catch {
                    await schedules.markRan(item.id, at: now)
                    await report(item, persona: persona, result: "Couldn't start: \(error.localizedDescription)")
                    continue
                }
                await schedules.markRan(item.id, at: now)
                Task { await self.follow(runID: runID, item: item, persona: persona) }
            }
        }
    }

    /// Watches a scheduled task's run: asks for approvals by notification, then sends its reply.
    private func follow(runID: UUID, item: ScheduledItem, persona: Persona) async {
        guard let run = await runs.run(runID) else { return }
        var lastError: String?
        for await sequenced in await run.subscribe(after: 0) {
            switch sequenced.event {
            case .approvalRequested(_, _, let summary):
                await notifier.send(PushMessage(
                    title: persona.name,
                    subtitle: item.title,
                    body: "Needs your OK: \(summary)",
                    personaID: persona.id
                ))
            case .error(let message):
                lastError = message
            default:
                break
            }
        }
        let reply = await store.get(persona.id).flatMap { Self.lastReply(in: $0.messages) }
        let result = reply ?? lastError.map { "Didn't finish: \($0)" } ?? "Finished \(item.title)."
        await report(item, persona: persona, result: result)
    }

    private func report(_ item: ScheduledItem, persona: Persona, result: String) async {
        await schedules.setResult(String(result.prefix(500)), for: item.id)
        await notifier.send(PushMessage(title: persona.name, subtitle: item.title, body: result, personaID: persona.id))
    }

    /// The text of the persona's reply after the most recent scheduled note.
    static func lastReply(in messages: [LLMMessage]) -> String? {
        guard let noteIndex = messages.lastIndex(where: { $0.role == .user && ScheduledNote.label($0.textContent) != nil }) else { return nil }
        let text = messages[(noteIndex + 1)...]
            .filter { $0.role == .assistant }
            .map(\.textContent)
            .last { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return text?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
