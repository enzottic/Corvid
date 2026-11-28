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
    /// What the persona is doing while a tool runs, phrased for a live status line.
    static func activity(toolName: String, input: JSONObject) -> String {
        phrases(toolName: toolName, input: input).running
    }

    /// What the persona is doing once a tool has returned, while the model works through the
    /// result. Model turns can take far longer than the tool itself, so this keeps the context.
    static func followUp(toolName: String, input: JSONObject) -> String? {
        phrases(toolName: toolName, input: input).after
    }

    private static func phrases(toolName: String, input: JSONObject) -> (running: String, after: String?) {
        func string(_ key: String) -> String? {
            guard let value = input[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else { return nil }
            return value
        }
        func fileName(_ key: String) -> String? {
            string(key).map { URL(fileURLWithPath: ComputerAccess.display(raw: $0)).lastPathComponent }
        }

        switch toolName {
        case "web_search":
            guard let query = string("query").map({ clip($0) }) else { return ("Searching the web", "Looking over the results") }
            return ("Searching \(query)", "Looking over results for \(query)")
        case "fetch_url":
            guard let raw = string("url") else { return ("Opening a web page", "Reading through the page") }
            let site = URL(string: raw)?.host()?.replacingOccurrences(of: "www.", with: "") ?? clip(raw)
            return ("Opening \(site)", "Reading through \(site)")
        case "current_time":
            return ("Checking the time", nil)
        case "remember":
            return ("Saving to memory", nil)
        case "forget":
            return ("Updating memory", nil)
        case "set_reminder":
            return ("Setting a reminder", nil)
        case "schedule_task":
            return (string("title").map { "Scheduling \(clip($0))" } ?? "Scheduling a task", nil)
        case "list_scheduled":
            return ("Checking what's scheduled", nil)
        case "cancel_scheduled":
            return ("Cancelling a scheduled item", nil)
        case "list_directory":
            guard let folder = fileName("path").map({ clip($0) }) else { return ("Looking through files", nil) }
            return ("Looking in \(folder)", "Going through \(folder)")
        case "read_file":
            guard let file = fileName("path").map({ clip($0) }) else { return ("Reading a file", nil) }
            return ("Reading \(file)", "Going through \(file)")
        case "write_file":
            return (fileName("path").map { "Writing \(clip($0))" } ?? "Writing a file", nil)
        case "edit_file":
            return (fileName("path").map { "Editing \(clip($0))" } ?? "Editing a file", nil)
        case "run_command":
            guard let command = string("command") else { return ("Running a command", "Checking the output") }
            return ("Running \(clip(command.components(separatedBy: .newlines)[0], to: 40))", "Checking the output")
        default:
            if let split = toolName.range(of: MCPTool.separator) {
                // A connected app's tool, like notion__notion-search.
                let app = toolName[..<split.lowerBound].replacingOccurrences(of: "_", with: " ").capitalized
                return ("Working in \(app)", "Looking over what \(app) sent back")
            }
            return ("Using \(toolName.replacingOccurrences(of: "_", with: " "))", nil)
        }
    }

    private static func clip(_ text: String, to limit: Int = 60) -> String {
        text.count > limit ? text.prefix(limit - 1) + "…" : text
    }
}
