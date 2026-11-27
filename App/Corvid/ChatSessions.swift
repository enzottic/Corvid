import Foundation
import CorvidClient
import Observation

/// Keeps one live conversation model per persona so streams survive switching between them.
@Observable
@MainActor
final class ChatSessions {
    @ObservationIgnored private var sessionsByPersonaID: [UUID: ChatViewModel] = [:]
    @ObservationIgnored private let connection: ServerConnection
    /// Called when a persona sets a reminder or schedules a task.
    @ObservationIgnored var onScheduled: () -> Void = {}

    init(connection: ServerConnection) {
        self.connection = connection
    }

    func session(
        for personaID: UUID,
        initialPersona: Persona? = nil,
        onPersonaChange: @escaping (Persona) -> Void
    ) -> ChatViewModel {
        if let existing = sessionsByPersonaID[personaID] { return existing }
        let session = ChatViewModel(
            personaID: personaID,
            initialPersona: initialPersona,
            api: connection.api,
            onPersonaChange: onPersonaChange,
            onScheduled: { [weak self] in self?.onScheduled() }
        )
        sessionsByPersonaID[personaID] = session
        return session
    }

    func update(_ persona: Persona) {
        sessionsByPersonaID[persona.id]?.update(with: persona)
    }

    func cleared(_ persona: Persona) {
        sessionsByPersonaID[persona.id]?.conversationCleared(persona)
    }

    /// Picks up messages that arrived while the app wasn't watching, like a scheduled task's reply.
    func reload(_ personaID: UUID? = nil) {
        for (id, session) in sessionsByPersonaID where personaID == nil || id == personaID {
            Task { await session.load() }
        }
    }

    func close(_ personaID: UUID) {
        sessionsByPersonaID.removeValue(forKey: personaID)?.stopListening()
    }

    func closeAll() {
        sessionsByPersonaID.values.forEach { $0.stopListening() }
        sessionsByPersonaID.removeAll()
    }
}
