import Foundation
import CorvidClient
import Observation

@Observable
@MainActor
final class ChatSessions {
    @ObservationIgnored private var sessionsByChatID: [UUID: ChatViewModel] = [:]
    @ObservationIgnored private let connection: ServerConnection

    init(connection: ServerConnection) {
        self.connection = connection
    }

    func session(
        for chatID: UUID,
        initialSummary: ChatSummary? = nil,
        onSummaryChange: @escaping (ChatSummary) -> Void
    ) -> ChatViewModel {
        if let existing = sessionsByChatID[chatID] { return existing }
        let session = ChatViewModel(
            chatID: chatID,
            initialSummary: initialSummary,
            api: connection.api,
            onSummaryChange: onSummaryChange
        )
        sessionsByChatID[chatID] = session
        return session
    }

    func update(_ summary: ChatSummary) {
        sessionsByChatID[summary.id]?.update(with: summary)
    }

    func close(_ chatID: UUID) {
        sessionsByChatID.removeValue(forKey: chatID)?.stopListening()
    }

    func closeAll() {
        sessionsByChatID.values.forEach { $0.stopListening() }
        sessionsByChatID.removeAll()
    }
}
