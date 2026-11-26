import Foundation
import CorvidClient
import Observation

/// Keeps one live conversation model per persona so streams survive switching between them.
@Observable
@MainActor
final class ChatSessions {
    @ObservationIgnored private var sessionsByPersonaID: [UUID: ChatViewModel] = [:]
    @ObservationIgnored private let connection: ServerConnection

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
            onPersonaChange: onPersonaChange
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

    func close(_ personaID: UUID) {
        sessionsByPersonaID.removeValue(forKey: personaID)?.stopListening()
    }

    func closeAll() {
        sessionsByPersonaID.values.forEach { $0.stopListening() }
        sessionsByPersonaID.removeAll()
    }
}
