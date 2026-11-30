import Foundation
import SwiftAgentCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum AnthropicProviderError: LocalizedError {
    case missingAPIKey
    case invalidHTTPResponse
    case requestFailed(statusCode: Int, message: String)
    case streamError(type: String, message: String)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "No Anthropic API key. Add one in the app under Settings → Anthropic, or run `scripts/corvid anthropic-key`."
        case .invalidHTTPResponse:
            return "Received an invalid response from the Anthropic API."
        case .requestFailed(let statusCode, let message):
            return "Anthropic request failed (\(statusCode)): \(message)"
        case .streamError(let type, let message):
            return "Anthropic stream error (\(type)): \(message)"
        }
    }
}

/// Claude through the Anthropic Messages API, streamed.
///
/// Corvid's history only keeps text and tool calls, so thinking blocks aren't stored between runs.
/// Within one run (one user message and its tool loop) the provider keeps each response's raw
/// content and replays it verbatim, so Claude keeps its reasoning across tool calls. Dropping all
/// earlier runs' thinking is a leading-run removal, which the API accepts; anything else that changes
/// the prefix (a memory update rebuilding the system prompt) is handled by `drop_block`.
/// A provider instance is made per run, so this cache never outlives one.
final actor AnthropicProvider: LLMProvider {
    nonisolated let providerType: LLMProviderType = .claude
    nonisolated let displayName: String

    private static let apiVersion = "2026-10-21"
    private static let maxTokens = 64_000
    private static let maxRetries = 2

    private let baseURL: URL
    private let apiKey: String?
    private let model: String
    private let effort: String

    /// Raw assistant content from this run, keyed by the first tool_use id in it.
    private var rawContentByToolUseID: [String: [[String: Any]]] = [:]

    init(displayName: String, baseURL: URL, apiKey: String?, model: String, effort: String) {
        self.displayName = displayName
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.model = model
        self.effort = effort
    }

    func checkAvailability() async -> Bool {
        (try? await availableModels()) != nil
    }

    func availableModels() async throws -> [LLMModelInfo] {
        guard let apiKey else { throw AnthropicProviderError.missingAPIKey }
        var models: [LLMModelInfo] = []
        var afterID: String?
        repeat {
            var components = URLComponents(url: baseURL.appendingPathComponent("v1/models"), resolvingAgainstBaseURL: false)!
            components.queryItems = [URLQueryItem(name: "limit", value: "100")]
                + (afterID.map { [URLQueryItem(name: "after_id", value: $0)] } ?? [])
            var request = URLRequest(url: components.url!)
            request.timeoutInterval = 15
            Self.applyHeaders(to: &request, apiKey: apiKey, betas: [])

            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw AnthropicProviderError.invalidHTTPResponse }
            guard (200..<300).contains(http.statusCode) else {
                throw AnthropicProviderError.requestFailed(statusCode: http.statusCode, message: Self.errorMessage(from: data))
            }
            let page = try JSONDecoder().decode(ModelPage.self, from: data)
            models += page.data.map {
                LLMModelInfo(id: $0.id, name: $0.displayName ?? $0.id, contextWindow: $0.maxInputTokens)
            }
            afterID = page.hasMore ? page.lastID : nil
        } while afterID != nil
        return models
    }

    func sendMessage(
        system: String,
        messages: [LLMMessage],
        tools: [ToolDefinition],
        onTextDelta: @escaping (String) -> Void
    ) async throws -> LLMResponse {
        try await sendMessage(system: system, messages: messages, tools: tools, onTextDelta: onTextDelta, onReasoningDelta: { _ in })
    }

    func sendMessage(
        system: String,
        messages: [LLMMessage],
        tools: [ToolDefinition],
        onTextDelta: @escaping (String) -> Void,
        onReasoningDelta: @escaping (String) -> Void
    ) async throws -> LLMResponse {
        guard let apiKey else { throw AnthropicProviderError.missingAPIKey }
        let capabilities = ModelCapabilities(model: model)

        var request = URLRequest(url: baseURL.appendingPathComponent("v1/messages"))
        request.httpMethod = "POST"
        request.timeoutInterval = 300 // idle time between streamed bytes
        Self.applyHeaders(to: &request, apiKey: apiKey, betas: capabilities.betas)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload(
            system: system, messages: messages, tools: tools, capabilities: capabilities
        ))

        let bytes = try await openStream(request)
        var stream = StreamState()
        var eventName = ""
        for try await line in bytes.lines {
            if line.hasPrefix("event:") {
                eventName = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("data:") {
                let json = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                guard let data = json.data(using: .utf8),
                      let event = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                else { continue }
                try stream.apply(event, named: eventName, onTextDelta: onTextDelta, onReasoningDelta: onReasoningDelta)
            }
        }
        return finish(stream)
    }

    // MARK: - Request

    private func payload(
        system: String,
        messages: [LLMMessage],
        tools: [ToolDefinition],
        capabilities: ModelCapabilities
    ) -> [String: Any] {
        let systemText = ([system] + messages.filter { $0.role == .system }.map(\.textContent))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")

        var body: [String: Any] = [
            "model": model,
            "max_tokens": Self.maxTokens,
            "stream": true,
            "messages": anthropicMessages(messages.filter { $0.role != .system }),
            // Cache the stable prefix (tools, system, earlier turns) automatically.
            "cache_control": ["type": "ephemeral"],
        ]
        if !systemText.isEmpty { body["system"] = systemText }
        if !tools.isEmpty {
            body["tools"] = tools.map {
                ["name": $0.name, "description": $0.description, "input_schema": $0.inputSchema.mapValues(\.anyValue)]
            }
        }
        if capabilities.adaptiveThinking {
            body["thinking"] = [
                "type": "adaptive",
                "display": "summarized",
                "block_binding": ["prefix_mismatch_behavior": "drop_block"],
            ]
            body["output_config"] = ["effort": effort]
        }
        if capabilities.serverFallbacks {
            body["fallbacks"] = "default"
        }
        return body
    }

    private func anthropicMessages(_ messages: [LLMMessage]) -> [[String: Any]] {
        var output: [[String: Any]] = []
        for message in messages {
            switch message.role {
            case .system:
                continue
            case .user:
                let blocks: [[String: Any]] = message.contentBlocks.compactMap {
                    switch $0 {
                    case .text(let text) where !text.isEmpty:
                        return ["type": "text", "text": text]
                    case .image(let mediaType, let data):
                        return [
                            "type": "image",
                            "source": ["type": "base64", "media_type": mediaType, "data": data.base64EncodedString()],
                        ]
                    default:
                        return nil
                    }
                }
                if !blocks.isEmpty { append(role: "user", blocks, to: &output) }
            case .assistant:
                let firstToolUseID = message.contentBlocks.lazy.compactMap { block -> String? in
                    if case .toolUse(let id, _, _) = block { return id }
                    return nil
                }.first
                if let firstToolUseID, let raw = rawContentByToolUseID[firstToolUseID] {
                    append(role: "assistant", raw, to: &output)
                    continue
                }
                var blocks: [[String: Any]] = []
                for block in message.contentBlocks {
                    switch block {
                    case .text(let text) where !text.isEmpty:
                        blocks.append(["type": "text", "text": text])
                    case .toolUse(let id, let name, let input):
                        blocks.append(["type": "tool_use", "id": id, "name": name, "input": input.mapValues(\.anyValue)])
                    default:
                        continue
                    }
                }
                if !blocks.isEmpty { append(role: "assistant", blocks, to: &output) }
            case .tool:
                let results: [[String: Any]] = message.contentBlocks.compactMap {
                    guard case .toolResult(let id, let content, let isError) = $0 else { return nil }
                    var result: [String: Any] = ["type": "tool_result", "tool_use_id": id, "content": content]
                    if isError { result["is_error"] = true }
                    return result
                }
                if !results.isEmpty { append(role: "user", results, to: &output) }
            }
        }
        return output
    }

    /// Merges consecutive same-role messages, since the API requires roles to alternate.
    private func append(role: String, _ blocks: [[String: Any]], to output: inout [[String: Any]]) {
        if var last = output.last, last["role"] as? String == role, let existing = last["content"] as? [[String: Any]] {
            last["content"] = existing + blocks
            output[output.count - 1] = last
        } else {
            output.append(["role": role, "content": blocks])
        }
    }

    private static func applyHeaders(to request: inout URLRequest, apiKey: String, betas: [String]) {
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue(apiVersion, forHTTPHeaderField: "anthropic-version")
        if !betas.isEmpty {
            request.setValue(betas.joined(separator: ","), forHTTPHeaderField: "anthropic-beta")
        }
    }

    /// Opens the stream, retrying rate limits and overloads before any output arrives.
    private func openStream(_ request: URLRequest) async throws -> URLSession.AsyncBytes {
        var attempt = 0
        while true {
            let (bytes, response) = try await URLSession.shared.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw AnthropicProviderError.invalidHTTPResponse }
            if (200..<300).contains(http.statusCode) { return bytes }

            var data = Data()
            for try await byte in bytes { data.append(byte) }
            let retryable = http.statusCode == 429 || http.statusCode >= 500
            guard retryable, attempt < Self.maxRetries else {
                throw AnthropicProviderError.requestFailed(statusCode: http.statusCode, message: Self.errorMessage(from: data))
            }
            attempt += 1
            let delay = http.value(forHTTPHeaderField: "retry-after").flatMap(Double.init) ?? Double(2 << attempt)
            try await Task.sleep(for: .seconds(min(delay, 60)))
        }
    }

    // MARK: - Response

    private func finish(_ stream: StreamState) -> LLMResponse {
        var raw = stream.orderedBlocks()

        // After a mid-stream fallback, only text before the last fallback boundary is kept:
        // reasoning and tool calls from the declined attempt are neither run nor echoed back.
        if let boundary = raw.lastIndex(where: { $0["type"] as? String == "fallback" }) {
            raw = raw[..<boundary].filter { $0["type"] as? String == "text" } + raw[boundary...]
        }

        let refused = stream.stopReason == "refusal"
        var blocks: [ContentBlock] = []
        for block in raw {
            switch block["type"] as? String {
            case "text":
                if let text = block["text"] as? String, !text.isEmpty { blocks.append(.text(text)) }
            case "tool_use" where !refused:
                guard let id = block["id"] as? String, let name = block["name"] as? String,
                      let input = block["input"] as? [String: Any]
                else { continue } // incomplete input (for example cut off by max_tokens)
                blocks.append(.toolUse(id: id, name: name, input: input.mapValues(JSONValue.from(any:))))
            default:
                continue
            }
        }
        if refused {
            blocks.append(.text("\n\n_Claude declined to continue this request._"))
        }

        let hasToolUse = blocks.contains { if case .toolUse = $0 { return true } else { return false } }
        // Keep the raw content for replay later in this run, unless a tool call in it never parsed.
        let rawIsComplete = !raw.contains { $0["type"] as? String == "tool_use" && $0["input"] == nil }
        if rawIsComplete, case .toolUse(let id, _, _)? = blocks.first(where: { if case .toolUse = $0 { return true } else { return false } }) {
            rawContentByToolUseID[id] = raw
        }

        let usage = LLMUsage(
            inputTokens: stream.inputTokens,
            outputTokens: stream.outputTokens,
            totalTokens: stream.inputTokens.flatMap { input in stream.outputTokens.map { input + $0 } },
            cachedInputTokens: stream.cachedInputTokens
        )
        return LLMResponse(contentBlocks: blocks, stopReason: hasToolUse ? .toolUse : .endTurn, usage: usage)
    }

    private static func errorMessage(from data: Data) -> String {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let error = object["error"] as? [String: Any],
           let message = error["message"] as? String {
            return message
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    private struct ModelPage: Decodable {
        struct Model: Decodable {
            let id: String
            let displayName: String?
            let maxInputTokens: Int?
            enum CodingKeys: String, CodingKey {
                case id
                case displayName = "display_name"
                case maxInputTokens = "max_input_tokens"
            }
        }
        let data: [Model]
        let hasMore: Bool
        let lastID: String?
        enum CodingKeys: String, CodingKey {
            case data
            case hasMore = "has_more"
            case lastID = "last_id"
        }
    }
}

/// What a model accepts, so older Claude models still work when picked.
struct ModelCapabilities: Equatable {
    var adaptiveThinking: Bool
    var serverFallbacks: Bool

    init(model: String) {
        // Models before 4.6 take budget_tokens thinking and no effort; send neither.
        let legacy = ["claude-3", "claude-haiku-4-5", "claude-sonnet-4-5", "claude-opus-4-5",
                      "claude-opus-4-1", "claude-opus-4-0", "claude-sonnet-4-0"]
        let isLegacy = legacy.contains { model.hasPrefix($0) } || model == "claude-opus-4" || model == "claude-sonnet-4"
        adaptiveThinking = !isLegacy
        // Models whose safety classifiers can decline, and that accept server-side fallbacks.
        let withFallbacks = ["claude-fable-5-2", "claude-fable-5-1", "claude-mythos-5-2", "claude-mythos-5-1",
                             "claude-opus-5-5", "claude-opus-5", "claude-sonnet-5-5"]
        serverFallbacks = withFallbacks.contains { model == $0 || model.hasPrefix($0 + "-") }
    }

    var betas: [String] {
        var betas: [String] = []
        if serverFallbacks { betas.append("server-side-fallback-2026-07-01") }
        if adaptiveThinking { betas.append("thinking-binding-controls-2026-08-01") }
        return betas
    }
}

/// Accumulates server-sent events into content blocks.
struct StreamState {
    private var blocks: [Int: [String: Any]] = [:]
    private var partialJSON: [Int: String] = [:]
    private(set) var stopReason: String?
    private(set) var inputTokens: Int?
    private(set) var outputTokens: Int?
    private(set) var cachedInputTokens: Int?

    mutating func apply(
        _ event: [String: Any],
        named name: String,
        onTextDelta: (String) -> Void,
        onReasoningDelta: (String) -> Void
    ) throws {
        let type = event["type"] as? String ?? name
        let index = event["index"] as? Int ?? 0
        switch type {
        case "message_start":
            let message = event["message"] as? [String: Any]
            if let usage = message?["usage"] as? [String: Any] {
                inputTokens = Self.totalInput(usage)
                cachedInputTokens = usage["cache_read_input_tokens"] as? Int ?? cachedInputTokens
            }
        case "content_block_start":
            guard var block = event["content_block"] as? [String: Any] else { return }
            if block["type"] as? String == "tool_use" { block["input"] = nil }
            blocks[index] = block
        case "content_block_delta":
            guard let delta = event["delta"] as? [String: Any], var block = blocks[index] else { return }
            switch delta["type"] as? String {
            case "text_delta":
                let text = delta["text"] as? String ?? ""
                block["text"] = (block["text"] as? String ?? "") + text
                onTextDelta(text)
            case "thinking_delta":
                let text = delta["thinking"] as? String ?? ""
                block["thinking"] = (block["thinking"] as? String ?? "") + text
                onReasoningDelta(text)
            case "signature_delta":
                block["signature"] = (block["signature"] as? String ?? "") + (delta["signature"] as? String ?? "")
            case "input_json_delta":
                partialJSON[index, default: ""] += delta["partial_json"] as? String ?? ""
            default:
                break
            }
            blocks[index] = block
        case "content_block_stop":
            guard var block = blocks[index], block["type"] as? String == "tool_use" else { return }
            let json = partialJSON[index] ?? ""
            if json.isEmpty {
                block["input"] = [String: Any]()
            } else if let data = json.data(using: .utf8),
                      let input = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                block["input"] = input
            }
            blocks[index] = block
        case "message_delta":
            if let delta = event["delta"] as? [String: Any], let reason = delta["stop_reason"] as? String {
                stopReason = reason
            }
            if let usage = event["usage"] as? [String: Any] {
                if let output = usage["output_tokens"] as? Int { outputTokens = output }
                if usage["input_tokens"] != nil { inputTokens = Self.totalInput(usage) }
                if let cached = usage["cache_read_input_tokens"] as? Int { cachedInputTokens = cached }
            }
        case "error":
            let error = event["error"] as? [String: Any]
            throw AnthropicProviderError.streamError(
                type: error?["type"] as? String ?? "error",
                message: error?["message"] as? String ?? "Unknown error"
            )
        default:
            break // ping, message_stop
        }
    }

    /// Blocks in stream order. Tool calls whose input never parsed keep no `input` key.
    func orderedBlocks() -> [[String: Any]] {
        blocks.keys.sorted().compactMap { blocks[$0] }
    }

    private static func totalInput(_ usage: [String: Any]) -> Int? {
        let parts = ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"]
            .compactMap { usage[$0] as? Int }
        return parts.isEmpty ? nil : parts.reduce(0, +)
    }
}
