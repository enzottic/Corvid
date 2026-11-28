import Foundation
import SwiftAgentCore

/// Condenses older turns of a persona's conversation into a running summary.
enum ConversationSummarizer {
    static let maxToolResultCharacters = 300

    static func systemPrompt(personaName: String) -> String {
        """
        You maintain the long-term memory of an ongoing conversation between the user and \(personaName), an AI persona.
        You'll get the current summary (if any) and a batch of older messages that are about to scroll out of view.
        Write an updated summary that merges both. Keep what \(personaName) will need later: facts about the user, \
        decisions made, topics covered, open questions, ongoing tasks or projects, and any preferences about how to respond.
        Drop small talk and anything already resolved that won't matter again. Prefer short bullet points.
        Write in the third person ("The user…", "\(personaName)…"). Stay under 400 words.
        Reply with the summary only, no preamble.
        """
    }

    static func request(previous: String?, messages: [LLMMessage], personaName: String) -> String {
        let current = previous?.isEmpty == false ? previous! : "(none yet)"
        return """
        Current summary:
        \(current)

        Older messages to fold in:
        \(transcript(messages, personaName: personaName))
        """
    }

    static func transcript(_ messages: [LLMMessage], personaName: String) -> String {
        var lines: [String] = []
        for message in messages {
            for block in message.contentBlocks {
                switch block {
                case .text(let text):
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    let speaker = message.role == .user ? "User" : personaName
                    lines.append("\(speaker): \(trimmed)")
                case .toolUse(_, let name, _):
                    lines.append("[\(personaName) used \(name)]")
                case .toolResult(_, let content, let isError):
                    let clipped = content.count > maxToolResultCharacters
                        ? String(content.prefix(maxToolResultCharacters)) + "…"
                        : content
                    lines.append("[\(isError ? "Tool error" : "Tool result"): \(clipped)]")
                case .image:
                    lines.append("[User shared an image]")
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    static func summarize(
        provider: LLMProvider,
        personaName: String,
        previous: String?,
        messages: [LLMMessage]
    ) async throws -> String? {
        let response = try await provider.sendMessage(
            system: systemPrompt(personaName: personaName),
            messages: [.text(role: .user, request(previous: previous, messages: messages, personaName: personaName))],
            tools: [],
            onTextDelta: { _ in }
        )
        let text = response.contentBlocks.compactMap { block -> String? in
            if case .text(let text) = block { return text }
            return nil
        }.joined()
        let summary = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return summary.isEmpty ? nil : summary
    }
}
