import Foundation
import CorvidShared
import SwiftAgentCore

enum DisplayMapping {
    static func items(from messages: [LLMMessage], reasoningByMessageIndex: [Int: String] = [:]) -> [DisplayItem] {
        var items: [DisplayItem] = []
        var toolRowIndex: [String: Int] = [:]
        var toolCalls: [String: (name: String, input: JSONObject)] = [:]
        var turnSources = SourceCollector()
        var turnReply = ""
        var lastReplyIndex: Int?

        /// Puts the turn's web sources on its last reply, then starts a new turn.
        func finishTurn() {
            if let lastReplyIndex, !turnSources.isEmpty {
                let sources = turnSources.sources(forReply: turnReply)
                if !sources.isEmpty { items[lastReplyIndex].sources = sources }
            }
            turnSources = SourceCollector()
            turnReply = ""
            lastReplyIndex = nil
        }

        for (messageIndex, message) in messages.enumerated() {
            switch message.role {
            case .user:
                let text = message.textContent
                let images = message.contentBlocks.indices.compactMap { blockIndex -> String? in
                    guard case .image = message.contentBlocks[blockIndex] else { return nil }
                    return "\(messageIndex).\(blockIndex)"
                }
                if !text.isEmpty || !images.isEmpty {
                    finishTurn()
                    if images.isEmpty, let label = ScheduledNote.label(text) {
                        items.append(DisplayItem(id: "\(messageIndex)", kind: .scheduled, text: label))
                    } else {
                        items.append(DisplayItem(
                            id: "\(messageIndex)", kind: .user, text: text, images: images.isEmpty ? nil : images
                        ))
                    }
                }
            case .assistant:
                if let reasoning = reasoningByMessageIndex[messageIndex]?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !reasoning.isEmpty {
                    items.append(DisplayItem(id: "\(messageIndex).reasoning", kind: .reasoning, text: reasoning))
                }
                for (blockIndex, block) in message.contentBlocks.enumerated() {
                    let id = "\(messageIndex).\(blockIndex)"
                    switch block {
                    case .text(let text) where !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
                        lastReplyIndex = items.count
                        turnReply += text + "\n"
                        items.append(DisplayItem(id: id, kind: .assistant, text: text))
                    case .toolUse(let callID, let name, let input):
                        toolRowIndex[callID] = items.count
                        toolCalls[callID] = (name, input)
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
                    if !isError, let call = toolCalls[id] {
                        turnSources.add(toolName: call.name, url: call.input["url"]?.stringValue, output: content)
                    }
                }
            case .system:
                break
            }
        }
        finishTurn()
        return items
    }

    static let imageTypes: Set<String> = ["image/jpeg", "image/png", "image/gif", "image/webp"]

    /// The image a `DisplayItem.images` ref ("message.block") points at.
    static func image(_ ref: String, in messages: [LLMMessage]) -> (mediaType: String, data: Data)? {
        let parts = ref.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 2, messages.indices.contains(parts[0]) else { return nil }
        let blocks = messages[parts[0]].contentBlocks
        guard blocks.indices.contains(parts[1]), case .image(let mediaType, let data) = blocks[parts[1]] else { return nil }
        return (mediaType, data)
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

extension DisplayMapping {
    /// The status line while a tool runs: one short, plain phrase per kind of action, like other agent apps show.
    /// The details (the query, the full command) are in the activity row; between steps it's back to thinking.
    static func activity(toolName: String, input: JSONObject) -> String {
        func fileName(_ key: String) -> String? {
            guard let raw = input[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
            return clip(URL(fileURLWithPath: ComputerAccess.display(raw: raw)).lastPathComponent)
        }

        switch toolName {
        case "web_search":
            return "Searching the web"
        case "fetch_url":
            let site = input["url"]?.stringValue.flatMap { URL(string: $0)?.host() }?.replacingOccurrences(of: "www.", with: "")
            return site.map { "Reading \(clip($0))" } ?? "Reading a web page"
        case "current_time":
            return "Checking the time"
        case "remember", "forget":
            return "Updating memory"
        case "set_reminder":
            return "Setting a reminder"
        case "schedule_task":
            return "Scheduling a task"
        case "list_scheduled":
            return "Checking your schedule"
        case "cancel_scheduled":
            return "Updating your schedule"
        case "list_directory":
            return "Looking through files"
        case "read_file":
            return fileName("path").map { "Reading \($0)" } ?? "Reading a file"
        case "write_file":
            return fileName("path").map { "Writing \($0)" } ?? "Writing a file"
        case "edit_file":
            return fileName("path").map { "Editing \($0)" } ?? "Editing a file"
        case "run_command":
            return "Running a command"
        default:
            if let split = toolName.range(of: MCPTool.separator) {
                // A connected app's tool, like notion__notion-search.
                let app = toolName[..<split.lowerBound].replacingOccurrences(of: "_", with: " ").capitalized
                return "Working in \(app)"
            }
            return "Using \(toolName.replacingOccurrences(of: "_", with: " "))"
        }
    }

    private static func clip(_ text: String, to limit: Int = 60) -> String {
        text.count > limit ? text.prefix(limit - 1) + "…" : text
    }
}
