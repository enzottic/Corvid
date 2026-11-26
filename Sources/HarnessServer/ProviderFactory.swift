import Foundation
import HarnessShared
import SwiftAgentCore

enum ProviderFactory {
    static func make(_ endpoint: ProviderEndpoint, model: String, useToolFallback: Bool) -> LLMProvider {
        let base = OpenAICompatibleProvider(
            displayName: endpoint.name,
            profile: endpoint.id == "ollama" ? .ollama : .generic(endpoint.id),
            config: LLMProviderConfig(
                baseURL: endpoint.baseURL,
                authMethod: endpoint.apiKey.map(LLMAuthMethod.apiKey) ?? .none,
                model: model
            )
        )
        return useToolFallback ? StructuredToolFallbackProvider(base: base) : base
    }

    static func models(of endpoint: ProviderEndpoint) async -> [String]? {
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
                        models: models ?? []
                    ))
                }
            }
            var results: [(Int, ProviderModels)] = []
            for await result in group { results.append(result) }
            return results.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }
}
