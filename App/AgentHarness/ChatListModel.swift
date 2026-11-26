import Foundation
import HarnessClient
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

    func moveToTop(_ summary: ChatSummary) {
        chats.removeAll { $0.id == summary.id }
        chats.insert(summary, at: 0)
    }
}
