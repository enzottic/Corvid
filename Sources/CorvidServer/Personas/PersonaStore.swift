import Foundation
import CorvidShared
import SwiftAgentCore

struct StoredPersona: Codable, Sendable {
    var persona: Persona
    var messages: [LLMMessage]
    var reasoningByMessageIndex: [Int: String]?
    /// A running summary of `messages[..<summarizedThrough]`, which the model no longer sees directly.
    var summary: String?
    var summarizedThrough: Int?

    /// Where the history sent to the model starts.
    var historyStart: Int { min(summarizedThrough ?? 0, messages.count) }
}

enum PersonaStoreError: Error, Equatable {
    case emptyName
}

actor PersonaStore {
    private var personas: [UUID: StoredPersona] = [:]
    private let directory: URL

    init(directory: URL) {
        self.directory = directory.appendingPathComponent("personas", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        let decoder = JSONDecoder.corvid
        let files = (try? FileManager.default.contentsOfDirectory(at: self.directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "json" {
            do {
                let stored = try decoder.decode(StoredPersona.self, from: Data(contentsOf: file))
                personas[stored.persona.id] = stored
            } catch {
                print("WARNING: skipping unreadable persona file \(file.lastPathComponent): \(error)")
            }
        }
    }

    func list() -> [Persona] {
        personas.values.map(\.persona).sorted(by: Persona.listOrder)
    }

    func get(_ id: UUID) -> StoredPersona? {
        personas[id]
    }

    func create(_ request: CreatePersonaRequest, providerID: String, model: String) throws -> Persona {
        guard let name = Self.cleanName(request.name) else { throw PersonaStoreError.emptyName }
        let persona = Persona(
            id: UUID(),
            name: name,
            instructions: request.instructions.trimmingCharacters(in: .whitespacesAndNewlines),
            avatar: request.avatar,
            providerID: providerID,
            model: model,
            disabledCapabilities: request.disabledCapabilities,
            enabledCapabilities: request.enabledCapabilities ?? [],
            connectorIDs: request.connectorIDs ?? [],
            updatedAt: Date()
        )
        personas[persona.id] = StoredPersona(persona: persona, messages: [])
        persist(persona.id)
        return persona
    }

    /// Applies the non-nil fields. A blank name is ignored rather than saved.
    func update(_ id: UUID, with changes: UpdatePersonaRequest) -> Persona? {
        guard var stored = personas[id] else { return nil }
        if let name = changes.name.flatMap(Self.cleanName) {
            stored.persona.name = name
        }
        if let instructions = changes.instructions {
            stored.persona.instructions = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let avatar = changes.avatar {
            stored.persona.avatar = avatar
        }
        if let providerID = changes.providerID, let model = changes.model {
            stored.persona.providerID = providerID
            stored.persona.model = model
        }
        if let disabled = changes.disabledCapabilities {
            stored.persona.disabledCapabilities = disabled
        }
        if let enabled = changes.enabledCapabilities {
            stored.persona.enabledCapabilities = enabled
        }
        if let connectorIDs = changes.connectorIDs {
            stored.persona.connectorIDs = connectorIDs
        }
        if let isPinned = changes.isPinned {
            stored.persona.isPinned = isPinned
        }
        personas[id] = stored
        persist(id)
        return stored.persona
    }

    /// Turns a removed connected app off for every persona, so a later app given the same id starts off.
    func removeConnector(_ connectorID: String) {
        for (id, stored) in personas where stored.persona.connectorIDs.contains(connectorID) {
            personas[id]?.persona.connectorIDs.remove(connectorID)
            persist(id)
        }
    }

    /// Wipes the conversation but keeps the persona.
    func clearMessages(of id: UUID) -> Persona? {
        guard var stored = personas[id] else { return nil }
        stored.messages = []
        stored.reasoningByMessageIndex = nil
        stored.summary = nil
        stored.summarizedThrough = nil
        stored.persona.preview = nil
        personas[id] = stored
        persist(id)
        return stored.persona
    }

    /// Saves a new summary covering `messages[..<through]`, unless the conversation
    /// changed underneath it (cleared, or summarized by someone else) in the meantime.
    @discardableResult
    func applySummary(_ summary: String, through: Int, replacing previousThrough: Int, to id: UUID) -> Bool {
        guard var stored = personas[id],
              stored.historyStart == previousThrough,
              through > previousThrough, through <= stored.messages.count
        else { return false }
        stored.summary = summary
        stored.summarizedThrough = through
        personas[id] = stored
        persist(id)
        return true
    }

    func delete(_ id: UUID) {
        personas[id] = nil
        try? FileManager.default.removeItem(at: fileURL(id))
    }

    func append(_ message: LLMMessage, reasoning: String? = nil, to id: UUID) {
        guard var stored = personas[id] else { return }
        if let reasoning, !reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            stored.reasoningByMessageIndex = (stored.reasoningByMessageIndex ?? [:])
                .merging([stored.messages.count: reasoning]) { $1 }
        }
        stored.messages.append(message)
        stored.persona.updatedAt = Date()
        if let preview = Self.preview(of: message) {
            stored.persona.preview = preview
        }
        personas[id] = stored
        persist(id)
    }

    private func persist(_ id: UUID) {
        guard let stored = personas[id], let data = try? JSONEncoder.corvid.encode(stored) else { return }
        try? data.write(to: fileURL(id), options: .atomic)
    }

    private func fileURL(_ id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).json")
    }

    static func cleanName(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.count > 40 ? String(trimmed.prefix(40)) : trimmed
    }

    static func preview(of message: LLMMessage) -> String? {
        guard message.role == .user || message.role == .assistant else { return nil }
        let text = (ScheduledNote.label(message.textContent) ?? message.textContent)
            .replacingOccurrences(of: "(?m)^\\s*(#{1,6}|[-*+]|>|\\d+\\.)\\s+", with: "", options: .regularExpression)
            .replacingOccurrences(of: "```[A-Za-z0-9_+-]*", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\*\\*|__|[`*]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else {
            let count = message.images.count
            return count == 0 ? nil : count == 1 ? "Sent a photo" : "Sent \(count) photos"
        }
        return text.count > 120 ? String(text.prefix(120)) + "…" : text
    }
}
