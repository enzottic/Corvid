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

    /// When `messages[start...]` no longer fits `tokenBudget`, returns a later turn start
    /// to summarize up to, so what remains fills about `keepFraction` of the budget.
    /// Cutting deeper than strictly needed means a summary runs every so often, not every turn.
    static func compactionCut(_ messages: [LLMMessage], from start: Int, tokenBudget: Int, keepFraction: Double = 0.75) -> Int? {
        guard start < messages.count else { return nil }
        let window = Array(messages[start...])
        let total = window.reduce(0) { $0 + estimatedTokens($1) }
        guard total > tokenBudget else { return nil }
        let kept = fit(window, tokenBudget: Int(Double(tokenBudget) * keepFraction))
        let cut = messages.count - kept.count
        return cut > start ? cut : nil
    }

    static let unansweredNote = "[No reply: this turn ended before I answered it.]"

    /// A run that failed or was cut off can leave a user message with no reply, or with an
    /// empty one. Sent as-is, the model reads that message as still open and answers it
    /// alongside the next one. Drops empty replies and closes each unanswered turn with a note,
    /// so the newest message is the request (and "try again" still has the old one to go on).
    static func closingUnansweredTurns(_ messages: [LLMMessage]) -> [LLMMessage] {
        var result: [LLMMessage] = []
        for message in messages {
            if message.role == .assistant, message.contentBlocks.isEmpty { continue }
            if isTurnStart(message), let previous = result.last, isTurnStart(previous) {
                result.append(.text(role: .assistant, unansweredNote))
            }
            result.append(message)
        }
        return result
    }

    /// Roughly what one attached image costs a vision model.
    static let tokensPerImage = 1_600

    static func estimatedTokens(_ message: LLMMessage) -> Int {
        // Image bytes don't reach the model as text, so count them at a flat rate instead.
        var withoutImages = message
        withoutImages.contentBlocks.removeAll { if case .image = $0 { return true } else { return false } }
        let bytes = (try? JSONEncoder().encode(withoutImages).count) ?? message.textContent.utf8.count
        return bytes / 4 + 1 + message.images.count * tokensPerImage
    }

    /// How much of an earlier turn's tool result is sent again.
    static let maxOldToolResultCharacters = 2_000

    /// Cuts tool results down to their start. The model already answered from them in full;
    /// later runs only need the gist, and they'd otherwise be resent on every call.
    /// The same messages always clip the same way, so the history still caches.
    static func clippingToolResults(_ messages: [LLMMessage], limit: Int = maxOldToolResultCharacters) -> [LLMMessage] {
        messages.map { message in
            var clipped = message
            clipped.contentBlocks = message.contentBlocks.map { block in
                guard case .toolResult(let id, let content, let isError) = block, content.count > limit else { return block }
                let note = "\n\n[Cut to the first \(limit) of \(content.count) characters. Run the tool again if you need the rest.]"
                return .toolResult(toolUseId: id, content: String(content.prefix(limit)) + note, isError: isError)
            }
            return clipped
        }
    }

    private static func isTurnStart(_ message: LLMMessage) -> Bool {
        message.role == .user && !message.contentBlocks.contains {
            if case .toolResult = $0 { return true }
            return false
        }
    }
}
