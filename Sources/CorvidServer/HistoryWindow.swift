import Foundation
import SwiftAgentCore

enum HistoryWindow {
    /// Keeps the newest messages that fit in `tokenBudget`, starting at a user message
    /// so a tool call is never separated from its result.
    static func fit(_ messages: [LLMMessage], tokenBudget: Int) -> [LLMMessage] {
        var used = 0
        var cut = messages.endIndex
        for index in messages.indices.reversed() {
            used += estimatedTokens(messages[index])
            if used > tokenBudget { break }
            cut = index
        }
        guard cut > messages.startIndex else { return messages }

        let turnStarts = messages.indices.filter { isTurnStart(messages[$0]) }
        guard let start = turnStarts.first(where: { $0 >= cut }) ?? turnStarts.last else { return messages }
        return Array(messages[start...])
    }

    static func estimatedTokens(_ message: LLMMessage) -> Int {
        let bytes = (try? JSONEncoder().encode(message).count) ?? message.textContent.utf8.count
        return bytes / 4 + 1
    }

    private static func isTurnStart(_ message: LLMMessage) -> Bool {
        message.role == .user && !message.contentBlocks.contains {
            if case .toolResult = $0 { return true }
            return false
        }
    }
}
