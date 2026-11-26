import CorvidShared
import Foundation
import SwiftAgentCore

extension PersonaCapability {
    /// The server tools this capability turns on.
    var toolNames: Set<String> {
        switch self {
        case .clock: return ["current_time"]
        case .web: return ["web_search", "fetch_url"]
        case .memory: return ["remember", "forget"]
        }
    }
}

enum PersonaPrompt {
    static let defaultInstructions = "A friendly, capable assistant who helps with all kinds of tasks."

    /// Tools the persona may use. Tools no capability claims are always available.
    static func tools(_ tools: [AgentTool], for persona: Persona) -> [AgentTool] {
        let blocked = persona.disabledCapabilities.reduce(into: Set<String>()) { $0.formUnion($1.toolNames) }
        return tools.filter { !blocked.contains($0.name) }
    }

    /// The persona's own instructions set who it is; the harness rules after them always apply.
    static func build(persona: Persona, memories: [MemoryFact], now: Date = Date()) -> String {
        let instructions = persona.instructions.isEmpty ? defaultInstructions : persona.instructions
        var rules = [
            "Stay in character as \(persona.name) for the whole conversation.",
            "This is one long-running conversation with the user. Older messages may have been trimmed, so don't assume you remember everything.",
            "Use the available tools when they help you answer accurately; never invent tool results.",
        ]
        if persona.allows(.web) {
            rules.append("Before you search the web or fetch a page, start your reply with a short heads-up like \"One sec, checking.\" so the user knows you're on it.")
            rules.append("Use web_search for anything current or that you're unsure of, then fetch_url if the snippets aren't enough.")
        }
        if persona.allows(.memory) {
            rules.append("When the user shares something lasting about themselves (preferences, people, pets, plans), save it with remember without making a fuss about it. Use forget when they ask you to drop something. These facts are shared with the user's other personas.")
        }

        let formatter = DateFormatter()
        formatter.dateStyle = .full
        formatter.timeStyle = .short

        var prompt = """
        You are \(persona.name), one of the user's personas in the Corvid app.
        \(instructions)

        Ground rules:
        \(rules.map { "- \($0)" }.joined(separator: "\n"))

        """
        if persona.allows(.memory), !memories.isEmpty {
            prompt += "\nWhat you know about the user:\n" + memories.map { "- \($0.text)" }.joined(separator: "\n") + "\n"
        }
        prompt += "\nCurrent date and time: \(formatter.string(from: now))."
        return prompt
    }
}
