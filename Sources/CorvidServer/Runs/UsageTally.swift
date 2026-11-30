import Foundation
import SwiftAgentCore

/// Adds up the token usage of a run's model calls, for the server log.
struct UsageTally {
    private(set) var calls = 0
    private(set) var total = LLMUsage()

    mutating func add(_ usage: LLMUsage) {
        calls += 1
        total.inputTokens = Self.sum(total.inputTokens, usage.inputTokens)
        total.outputTokens = Self.sum(total.outputTokens, usage.outputTokens)
        total.totalTokens = Self.sum(total.totalTokens, usage.totalTokens)
        total.cachedInputTokens = Self.sum(total.cachedInputTokens, usage.cachedInputTokens)
        total.reasoningTokens = Self.sum(total.reasoningTokens, usage.reasoningTokens)
        if let cost = usage.cost { total.cost = (total.cost ?? 0) + cost }
    }

    /// Like "in 41,230 (38,900 cached) · out 412 (300 thinking) · $0.0089".
    static func describe(_ usage: LLMUsage) -> String {
        var parts: [String] = []
        if let input = usage.inputTokens {
            let cached = usage.cachedInputTokens.map { " (\(number($0)) cached)" } ?? ""
            parts.append("in \(number(input))\(cached)")
        }
        if let output = usage.outputTokens {
            let thinking = usage.reasoningTokens.map { $0 > 0 ? " (\(number($0)) thinking)" : "" } ?? ""
            parts.append("out \(number(output))\(thinking)")
        }
        if let cost = usage.cost { parts.append(String(format: "$%.4f", cost)) }
        return parts.isEmpty ? "no usage reported" : parts.joined(separator: " · ")
    }

    private static func sum(_ a: Int?, _ b: Int?) -> Int? {
        switch (a, b) {
        case (nil, nil): return nil
        default: return (a ?? 0) + (b ?? 0)
        }
    }

    /// 41230 → "41,230", without locale-dependent formatters (the server also runs on Linux).
    private static func number(_ value: Int) -> String {
        let digits = String(value.magnitude)
        var grouped = ""
        for (index, digit) in digits.enumerated() {
            if index > 0, (digits.count - index) % 3 == 0 { grouped.append(",") }
            grouped.append(digit)
        }
        return (value < 0 ? "-" : "") + grouped
    }
}
