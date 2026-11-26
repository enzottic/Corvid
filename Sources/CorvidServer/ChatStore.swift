import Foundation
import CorvidShared
import SwiftAgentCore

struct StoredChat: Codable, Sendable {
    var summary: ChatSummary
    var messages: [LLMMessage]
    var reasoningByMessageIndex: [Int: String]?
}

actor ChatStore {
    private var chats: [UUID: StoredChat] = [:]
    private let directory: URL

    init(directory: URL) {
        self.directory = directory.appendingPathComponent("chats", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        let decoder = JSONDecoder.corvid
        let files = (try? FileManager.default.contentsOfDirectory(at: self.directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "json" {
            do {
                let chat = try decoder.decode(StoredChat.self, from: Data(contentsOf: file))
                chats[chat.summary.id] = chat
            } catch {
                print("WARNING: skipping unreadable chat file \(file.lastPathComponent): \(error)")
            }
        }
    }

    func list() -> [ChatSummary] {
        chats.values.map(\.summary).sorted(by: ChatSummary.listOrder)
    }

    func get(_ id: UUID) -> StoredChat? {
        chats[id]
    }

    func create(providerID: String, model: String) -> ChatSummary {
        let summary = ChatSummary(id: UUID(), title: "New chat", providerID: providerID, model: model, updatedAt: Date())
        chats[summary.id] = StoredChat(summary: summary, messages: [])
        persist(summary.id)
        return summary
    }

    func changeModel(of id: UUID, providerID: String, model: String) -> ChatSummary? {
        guard var chat = chats[id] else { return nil }
        chat.summary.providerID = providerID
        chat.summary.model = model
        chats[id] = chat
        persist(id)
        return chat.summary
    }

    func update(_ id: UUID, with changes: UpdateChatRequest) -> ChatSummary? {
        guard var chat = chats[id] else { return nil }
        if let title = changes.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            chat.summary.title = title
        }
        if let isPinned = changes.isPinned {
            chat.summary.isPinned = isPinned
        }
        chats[id] = chat
        persist(id)
        return chat.summary
    }

    func delete(_ id: UUID) {
        chats[id] = nil
        try? FileManager.default.removeItem(at: fileURL(id))
    }

    func append(_ message: LLMMessage, reasoning: String? = nil, to id: UUID) {
        guard var chat = chats[id] else { return }
        if let reasoning, !reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            chat.reasoningByMessageIndex = (chat.reasoningByMessageIndex ?? [:])
                .merging([chat.messages.count: reasoning]) { $1 }
        }
        chat.messages.append(message)
        chat.summary.updatedAt = Date()
        if chat.summary.title == "New chat", message.role == .user {
            chat.summary.title = Self.title(from: message.textContent)
        }
        if let preview = Self.preview(of: message) {
            chat.summary.preview = preview
        }
        chats[id] = chat
        persist(id)
    }

    private func persist(_ id: UUID) {
        guard let chat = chats[id], let data = try? JSONEncoder.corvid.encode(chat) else { return }
        try? data.write(to: fileURL(id), options: .atomic)
    }

    private func fileURL(_ id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).json")
    }

    static func preview(of message: LLMMessage) -> String? {
        guard message.role == .user || message.role == .assistant else { return nil }
        let text = message.textContent
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        return text.count > 120 ? String(text.prefix(120)) + "…" : text
    }

    static func title(from text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "New chat" }
        return trimmed.count > 48 ? String(trimmed.prefix(48)) + "…" : trimmed
    }
}
