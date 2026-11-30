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

/// Personas and their conversations, kept in memory and saved to `corvid.sqlite` in the data directory.
///
/// Each change writes only what changed: sending a message inserts one row instead of rewriting the conversation.
/// A data directory from before SQLite has a `personas` folder of JSON files; they're imported the first time
/// and moved to `personas-imported`, which can be deleted once the import looks right.
actor PersonaStore {
    private var personas: [UUID: StoredPersona] = [:]
    private let database: SQLiteDatabase

    static let databaseName = "corvid.sqlite"
    static let schemaVersion = 1

    init(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent(Self.databaseName).path
        // Conversations are private. SQLite gives the -wal and -shm files it creates the database file's permissions,
        // so the file is made owner-only before SQLite opens it, and ones left by an earlier run are tightened too.
        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: path) {
            fileManager.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        for suffix in ["", "-wal", "-shm"] where fileManager.fileExists(atPath: path + suffix) {
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path + suffix)
        }
        do {
            database = try SQLiteDatabase(path: path)
            try Self.migrate(database)
            Self.importJSONFiles(from: directory.appendingPathComponent("personas", isDirectory: true), into: database)
            personas = try Self.loadAll(from: database)
        } catch {
            fatalError("Couldn't open the conversation database at \(path): \(error)")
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
            updatedAt: Date()
        )
        let stored = StoredPersona(persona: persona, messages: [])
        personas[persona.id] = stored
        save("the new persona \(name)") { try Self.insert(stored, into: $0) }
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
        if let isPinned = changes.isPinned {
            stored.persona.isPinned = isPinned
        }
        personas[id] = stored
        save("changes to \(stored.persona.name)") { try Self.updatePersona(stored.persona, in: $0) }
        return stored.persona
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
        save("clearing \(stored.persona.name)'s conversation") { database in
            try database.transaction {
                try database.run("DELETE FROM messages WHERE persona_id = ?", [.text(id.uuidString)])
                try database.run(
                    "UPDATE personas SET summary = NULL, summarized_through = NULL WHERE id = ?", [.text(id.uuidString)]
                )
                try Self.updatePersona(stored.persona, in: database)
            }
        }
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
        save("\(stored.persona.name)'s conversation summary") {
            try $0.run(
                "UPDATE personas SET summary = ?, summarized_through = ? WHERE id = ?",
                [.text(summary), .int(through), .text(id.uuidString)]
            )
        }
        return true
    }

    func delete(_ id: UUID) {
        guard personas.removeValue(forKey: id) != nil else { return }
        // Its messages go with it (ON DELETE CASCADE).
        save("deleting a persona") { try $0.run("DELETE FROM personas WHERE id = ?", [.text(id.uuidString)]) }
    }

    func append(_ message: LLMMessage, reasoning: String? = nil, to id: UUID) {
        guard var stored = personas[id] else { return }
        let position = stored.messages.count
        let reasoning = reasoning.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        if let reasoning {
            stored.reasoningByMessageIndex = (stored.reasoningByMessageIndex ?? [:]).merging([position: reasoning]) { $1 }
        }
        stored.messages.append(message)
        stored.persona.updatedAt = Date()
        if let preview = Self.preview(of: message) {
            stored.persona.preview = preview
        }
        personas[id] = stored
        save("a message to \(stored.persona.name)") { database in
            try database.transaction {
                try Self.insert(message, at: position, reasoning: reasoning, persona: id, date: stored.persona.updatedAt, into: database)
                try Self.updatePersona(stored.persona, in: database)
            }
        }
    }

    // MARK: - Database

    /// Writes a change made in memory. A failed write is logged rather than thrown: the change stands for now,
    /// and the next change to the same persona writes its row again.
    private func save(_ what: String, _ write: (SQLiteDatabase) throws -> Void) {
        do {
            try write(database)
        } catch {
            print("WARNING: couldn't save \(what): \(error)")
        }
    }

    private static func migrate(_ database: SQLiteDatabase) throws {
        let version = try database.userVersion
        guard version < schemaVersion else { return }
        try database.transaction {
            if version < 1 {
                // A persona's settings are one JSON column, so adding a setting needs no migration.
                // Each message is a row, numbered from 0 in conversation order.
                try database.execute("""
                CREATE TABLE personas (
                    id TEXT PRIMARY KEY NOT NULL,
                    persona TEXT NOT NULL,
                    summary TEXT,
                    summarized_through INTEGER
                );
                CREATE TABLE messages (
                    persona_id TEXT NOT NULL REFERENCES personas(id) ON DELETE CASCADE,
                    position INTEGER NOT NULL,
                    role TEXT NOT NULL,
                    message TEXT NOT NULL,
                    reasoning TEXT,
                    created_at REAL NOT NULL,
                    PRIMARY KEY (persona_id, position)
                ) WITHOUT ROWID;
                """)
            }
            try database.setUserVersion(schemaVersion)
        }
    }

    private static func loadAll(from database: SQLiteDatabase) throws -> [UUID: StoredPersona] {
        let decoder = JSONDecoder.corvid
        var personas: [UUID: StoredPersona] = [:]
        try database.query("SELECT id, persona, summary, summarized_through FROM personas") { row in
            guard let data = row.data(1) else { return }
            do {
                let persona = try decoder.decode(Persona.self, from: data)
                personas[persona.id] = StoredPersona(
                    persona: persona, messages: [], summary: row.text(2), summarizedThrough: row.int(3)
                )
            } catch {
                print("WARNING: skipping unreadable persona \(row.text(0) ?? "?"): \(error)")
            }
        }
        try database.query("SELECT persona_id, position, message, reasoning FROM messages ORDER BY persona_id, position") { row in
            guard let id = row.text(0).flatMap(UUID.init(uuidString:)), personas[id] != nil,
                  let position = row.int(1), let data = row.data(2) else { return }
            guard let message = try? decoder.decode(LLMMessage.self, from: data) else {
                print("WARNING: skipping unreadable message \(position) of persona \(id)")
                return
            }
            if let reasoning = row.text(3) {
                // Reasoning belongs to the message's index in memory, which a skipped message would shift.
                let index = personas[id]!.messages.count
                personas[id]!.reasoningByMessageIndex = (personas[id]!.reasoningByMessageIndex ?? [:]).merging([index: reasoning]) { $1 }
            }
            personas[id]!.messages.append(message)
        }
        return personas
    }

    private static func insert(_ stored: StoredPersona, into database: SQLiteDatabase) throws {
        try database.run(
            "INSERT INTO personas (id, persona, summary, summarized_through) VALUES (?, ?, ?, ?)",
            [.text(stored.persona.id.uuidString), .text(try json(stored.persona)),
             stored.summary.map(SQLValue.text) ?? .null, stored.summarizedThrough.map(SQLValue.int) ?? .null]
        )
        for (position, message) in stored.messages.enumerated() {
            try insert(message, at: position, reasoning: stored.reasoningByMessageIndex?[position],
                       persona: stored.persona.id, date: stored.persona.updatedAt, into: database)
        }
    }

    private static func insert(_ message: LLMMessage, at position: Int, reasoning: String?, persona id: UUID,
                               date: Date, into database: SQLiteDatabase) throws {
        // REPLACE, so rewriting a row a failed write left behind can't collide with it.
        try database.run(
            "INSERT OR REPLACE INTO messages (persona_id, position, role, message, reasoning, created_at) VALUES (?, ?, ?, ?, ?, ?)",
            [.text(id.uuidString), .int(position), .text(message.role.rawValue), .text(try json(message)),
             reasoning.map(SQLValue.text) ?? .null, .double(date.timeIntervalSince1970)]
        )
    }

    private static func updatePersona(_ persona: Persona, in database: SQLiteDatabase) throws {
        try database.run("UPDATE personas SET persona = ? WHERE id = ?", [.text(try json(persona)), .text(persona.id.uuidString)])
    }

    private static func json<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try JSONEncoder.corvid.encode(value), as: UTF8.self)
    }

    /// Imports the JSON files personas were saved in before SQLite, once, then moves them aside.
    /// A file that can't be read stays where it is, so nothing is lost.
    private static func importJSONFiles(from folder: URL, into database: SQLiteDatabase) {
        let fileManager = FileManager.default
        let files = ((try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }
        guard !files.isEmpty else { return }
        let imported = folder.deletingLastPathComponent().appendingPathComponent("personas-imported", isDirectory: true)
        try? fileManager.createDirectory(at: imported, withIntermediateDirectories: true)
        var count = 0
        for file in files {
            do {
                let stored = try JSONDecoder.corvid.decode(StoredPersona.self, from: Data(contentsOf: file))
                try database.transaction {
                    // A persona already in the database wins: it was imported before and may have changed since.
                    var exists = false
                    try database.query("SELECT 1 FROM personas WHERE id = ?", [.text(stored.persona.id.uuidString)]) { _ in exists = true }
                    if !exists { try insert(stored, into: database) }
                }
                let destination = imported.appendingPathComponent(file.lastPathComponent)
                try? fileManager.removeItem(at: destination)
                try fileManager.moveItem(at: file, to: destination)
                count += 1
            } catch {
                print("WARNING: couldn't import persona file \(file.lastPathComponent), leaving it in place: \(error)")
            }
        }
        if (try? fileManager.contentsOfDirectory(atPath: folder.path))?.isEmpty == true {
            try? fileManager.removeItem(at: folder)
        }
        if count > 0 {
            print("Imported \(count) persona\(count == 1 ? "" : "s") into \(databaseName). The old files are in \(imported.path).")
        }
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
