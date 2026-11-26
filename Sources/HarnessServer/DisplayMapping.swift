import Foundation
import HarnessShared
import SwiftAgentCore

enum DisplayMapping {
    static func items(from messages: [LLMMessage], reasoningByMessageIndex: [Int: String] = [:]) -> [DisplayItem] {
        var items: [DisplayItem] = []
        var toolRowIndex: [String: Int] = [:]

        for (messageIndex, message) in messages.enumerated() {
            switch message.role {
            case .user:
                let text = message.textContent
                if !text.isEmpty { items.append(DisplayItem(id: "\(messageIndex)", kind: .user, text: text)) }
            case .assistant:
                if let reasoning = reasoningByMessageIndex[messageIndex]?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !reasoning.isEmpty {
                    items.append(DisplayItem(id: "\(messageIndex).reasoning", kind: .reasoning, text: reasoning))
                }
                for (blockIndex, block) in message.contentBlocks.enumerated() {
                    let id = "\(messageIndex).\(blockIndex)"
                    switch block {
                    case .text(let text) where !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
                        items.append(DisplayItem(id: id, kind: .assistant, text: text))
                    case .toolUse(let callID, let name, let input):
                        toolRowIndex[callID] = items.count
                        items.append(DisplayItem(id: id, kind: .tool, text: argumentSummary(input), toolName: name))
                    default:
                        break
                    }
                }
            case .tool:
                for case .toolResult(let id, let content, let isError) in message.contentBlocks {
                    if let index = toolRowIndex[id], isError {
                        items[index].isError = true
                        items[index].text = content
                    }
                }
            case .system:
                break
            }
        }
        return items
    }

    static func argumentSummary(_ input: JSONObject) -> String {
        input.keys.sorted().compactMap { key in
            guard let value = input[key] else { return nil }
            let rendered: String
            switch value {
            case .string(let s): rendered = s
            case .number(let n): rendered = n.rounded() == n ? String(Int(n)) : String(n)
            case .bool(let b): rendered = String(b)
            default: rendered = "…"
            }
            return "\(key): \(rendered)"
        }
        .joined(separator: ", ")
    }
}
