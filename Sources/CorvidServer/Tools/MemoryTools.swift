import Foundation
import SwiftAgentCore

enum MemoryToolError: LocalizedError {
    case emptyFact

    var errorDescription: String? {
        "There was nothing to remember."
    }
}

struct RememberTool: AgentTool {
    let memory: MemoryStore
    let name = "remember"
    let description = "Save a lasting fact about the user (preferences, people, pets, plans) so you and the user's other personas know it later. Write it as a short third-person note, e.g. \"Is a Steelers fan\"."
    let safetyLevel: ToolSafetyLevel = .safe
    let inputSchema: JSONObject = [
        "type": .string("object"),
        "properties": .object([
            "fact": .object([
                "type": .string("string"),
                "description": .string("The fact to remember."),
            ])
        ]),
        "required": .array([.string("fact")]),
    ]

    func execute(input: JSONObject) async throws -> String {
        guard await memory.remember(input["fact"]?.stringValue ?? "") != nil else { throw MemoryToolError.emptyFact }
        return "Saved."
    }

    func humanReadableSummary(for input: JSONObject) -> String {
        "Remember \(input["fact"]?.stringValue ?? "a fact")"
    }
}

struct ForgetTool: AgentTool {
    let memory: MemoryStore
    let name = "forget"
    let description = "Remove saved facts about the user that contain the given text."
    let safetyLevel: ToolSafetyLevel = .safe
    let inputSchema: JSONObject = [
        "type": .string("object"),
        "properties": .object([
            "fact": .object([
                "type": .string("string"),
                "description": .string("Text that appears in the facts to remove."),
            ])
        ]),
        "required": .array([.string("fact")]),
    ]

    func execute(input: JSONObject) async throws -> String {
        let removed = await memory.forget(matching: input["fact"]?.stringValue ?? "")
        return removed.isEmpty ? "No saved facts matched." : "Forgot: " + removed.map(\.text).joined(separator: "; ")
    }

    func humanReadableSummary(for input: JSONObject) -> String {
        "Forget \(input["fact"]?.stringValue ?? "a fact")"
    }
}
