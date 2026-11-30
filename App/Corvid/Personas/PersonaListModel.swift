import Foundation
import CorvidClient
import Observation

@Observable
@MainActor
final class PersonaListModel {
    private(set) var personas: [Persona] = []
    private(set) var loadError: String?
    private let connection: ServerConnection

    init(connection: ServerConnection) {
        self.connection = connection
    }

    func persona(_ id: UUID) -> Persona? {
        personas.first { $0.id == id }
    }

    func refresh() async {
        do {
            personas = try await connection.api.listPersonas()
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
    }

    /// Throws so the editor can show the error next to the form.
    func create(_ request: CreatePersonaRequest) async throws -> Persona {
        let persona = try await connection.api.createPersona(request)
        replace(persona)
        return persona
    }

    func update(_ id: UUID, _ changes: UpdatePersonaRequest) async throws -> Persona {
        let persona = try await connection.api.updatePersona(id, changes)
        replace(persona)
        return persona
    }

    func clearConversation(_ persona: Persona) async -> Persona? {
        do {
            let cleared = try await connection.api.clearConversation(of: persona.id)
            replace(cleared)
            return cleared
        } catch {
            loadError = error.localizedDescription
            return nil
        }
    }

    func delete(_ persona: Persona) async {
        personas.removeAll { $0.id == persona.id }
        try? await connection.api.deletePersona(persona.id)
    }

    func toggleFavorite(_ persona: Persona) async {
        var toggled = persona
        toggled.isPinned.toggle()
        replace(toggled)
        do {
            replace(try await connection.api.updatePersona(persona.id, UpdatePersonaRequest(isPinned: toggled.isPinned)))
        } catch {
            replace(persona)
            loadError = error.localizedDescription
        }
    }

    func moveToTop(_ persona: Persona) {
        replace(persona)
    }

    private func replace(_ persona: Persona) {
        personas.removeAll { $0.id == persona.id }
        personas.append(persona)
        personas.sort(by: Persona.listOrder)
    }
}
