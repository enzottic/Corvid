import Foundation
import CorvidShared
import SwiftAgentCore

enum ProviderFactory {
    static func make(_ endpoint: ProviderEndpoint, model: String, useToolFallback: Bool, effort: String = "high",
                     reasoningEffort: String? = nil) -> LLMProvider {
        if endpoint.kind == .anthropic {
            // Claude calls tools natively; the structured fallback never applies.
            return AnthropicProvider(
                displayName: endpoint.name, baseURL: endpoint.baseURL,
                apiKey: endpoint.apiKey, model: model, effort: effort
            )
        }
        let base = OpenAICompatibleProvider(
            displayName: endpoint.name,
            profile: endpoint.id == "ollama" ? .ollama : .generic(endpoint.id),
            config: LLMProviderConfig(
                baseURL: endpoint.baseURL,
                authMethod: endpoint.apiKey.map(LLMAuthMethod.apiKey) ?? .none,
                model: model,
                extraBody: extraBody(for: endpoint, reasoningEffort: reasoningEffort)
            )
        )
        return useToolFallback ? StructuredToolFallbackProvider(base: base) : base
    }

    /// OpenRouter-only request fields; local servers get the plain request.
    static func extraBody(for endpoint: ProviderEndpoint, reasoningEffort: String?) -> JSONObject {
        guard endpoint.id == "openrouter" else { return [:] }
        // Reports the call's cost and cached tokens in the last stream chunk.
        var body: JSONObject = ["usage": .object(["include": .bool(true)])]
        if let reasoningEffort {
            body["reasoning"] = .object(["effort": .string(reasoningEffort)])
        }
        return body
    }

    static func models(of endpoint: ProviderEndpoint) async -> [String]? {
        // OpenRouter lists models without auth, so it would otherwise look usable with no key.
        if endpoint.requiresAPIKey, endpoint.apiKey == nil { return nil }
        let provider = make(endpoint, model: "", useToolFallback: false)
        return try? await provider.availableModels().map(\.id)
    }

    static func firstModel(of endpoint: ProviderEndpoint) async -> String? {
        await models(of: endpoint)?.first
    }

    static func listModels(_ endpoints: [ProviderEndpoint]) async -> [ProviderModels] {
        await withTaskGroup(of: (Int, ProviderModels).self) { group in
            for (index, endpoint) in endpoints.enumerated() {
                group.addTask {
                    let models = await models(of: endpoint)
                    return (index, ProviderModels(
                        id: endpoint.id,
                        name: endpoint.name,
                        isReachable: models != nil,
                        models: models ?? [],
                        hasAPIKey: endpoint.requiresAPIKey ? endpoint.apiKey != nil : nil
                    ))
                }
            }
            var results: [(Int, ProviderModels)] = []
            for await result in group { results.append(result) }
            return results.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }
}
