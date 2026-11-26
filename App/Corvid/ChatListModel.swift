import Foundation
import CorvidClient
import Observation

@Observable
@MainActor
final class ChatListModel {
    private(set) var chats: [ChatSummary] = []
    private(set) var loadError: String?
    private let connection: ServerConnection

    init(connection: ServerConnection) {
        self.connection = connection
    }

    func refresh() async {
        do {
            chats = try await connection.api.listChats()
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
    }

    func create(providerID: String? = nil, model: String? = nil) async -> ChatSummary? {
        do {
            let chat = try await connection.api.createChat(providerID: providerID, model: model)
            chats.insert(chat, at: 0)
            return chat
        } catch {
            loadError = error.localizedDescription
            return nil
        }
    }

    func delete(_ chat: ChatSummary) async {
        chats.removeAll { $0.id == chat.id }
        try? await connection.api.deleteChat(chat.id)
    }

    func rename(_ chat: ChatSummary, to title: String) async -> ChatSummary? {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title != chat.title else { return nil }
        var renamed = chat
        renamed.title = title
        return await save(renamed) { try await $0.updateChat(chat.id, title: title) }
    }

    func togglePin(_ chat: ChatSummary) async {
        var toggled = chat
        toggled.isPinned.toggle()
        _ = await save(toggled) { try await $0.updateChat(chat.id, isPinned: toggled.isPinned) }
    }

    func moveToTop(_ summary: ChatSummary) {
        replace(summary)
    }

    private func save(_ optimistic: ChatSummary, _ update: (CorvidAPI) async throws -> ChatSummary) async -> ChatSummary? {
        let original = chats.first { $0.id == optimistic.id }
        replace(optimistic)
        do {
            let saved = try await update(connection.api)
            replace(saved)
            return saved
        } catch {
            if let original { replace(original) }
            loadError = error.localizedDescription
            return nil
        }
    }

    private func replace(_ summary: ChatSummary) {
        chats.removeAll { $0.id == summary.id }
        chats.append(summary)
        chats.sort(by: ChatSummary.listOrder)
    }
}
