import Foundation
import HarnessClient
import Observation

@Observable
@MainActor
final class ChatSessions {
    @ObservationIgnored private var sessionsByChatID: [UUID: ChatViewModel] = [:]
    @ObservationIgnored private let connection: ServerConnection

    init(connection: ServerConnection) {
        self.connection = connection
    }

    func session(for chatID: UUID, onSummaryChange: @escaping (ChatSummary) -> Void) -> ChatViewModel {
        if let existing = sessionsByChatID[chatID] { return existing }
        let session = ChatViewModel(chatID: chatID, api: connection.api, onSummaryChange: onSummaryChange)
        sessionsByChatID[chatID] = session
        return session
    }

    func close(_ chatID: UUID) {
        sessionsByChatID.removeValue(forKey: chatID)?.stopListening()
    }

    func closeAll() {
        sessionsByChatID.values.forEach { $0.stopListening() }
        sessionsByChatID.removeAll()
    }
}
