import Foundation

struct ProviderEndpoint: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case openAICompatible
        case anthropic
    }

    var kind: Kind = .openAICompatible
    var id: String
    var name: String
    var baseURL: URL
    var apiKey: String?
    /// Hosted APIs: unavailable until a key is set, and the key can be set from the app.
    var requiresAPIKey = false
}

struct ServerConfig: Sendable {
    var host: String
    var port: Int
    var token: String?
    var providers: [ProviderEndpoint]
    var defaultProviderID: String
    var defaultModel: String?
    var useToolFallback: Bool
    var historyTokenBudget: Int
    var anthropicEffort: String
    var dataDirectory: URL

    static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> ServerConfig {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let providers = [
            ProviderEndpoint(
                id: "omlx",
                name: "oMLX",
                baseURL: URL(string: env["CORVID_OMLX_URL"] ?? "http://127.0.0.1:8000/v1")!,
                apiKey: env["OMLX_API_KEY"].nonEmpty
            ),
            ProviderEndpoint(
                id: "ollama",
                name: "Ollama",
                baseURL: URL(string: env["CORVID_OLLAMA_URL"] ?? "http://127.0.0.1:11434/v1")!,
                apiKey: nil
            ),
            ProviderEndpoint(
                kind: .anthropic,
                id: "anthropic",
                name: "Anthropic",
                baseURL: URL(string: env["CORVID_ANTHROPIC_URL"] ?? "https://api.anthropic.com")!,
                apiKey: env["ANTHROPIC_API_KEY"].nonEmpty,
                requiresAPIKey: true
            ),
            ProviderEndpoint(
                id: "openrouter",
                name: "OpenRouter",
                baseURL: URL(string: env["CORVID_OPENROUTER_URL"] ?? "https://openrouter.ai/api/v1")!,
                apiKey: env["OPENROUTER_API_KEY"].nonEmpty,
                requiresAPIKey: true
            ),
        ]
        return ServerConfig(
            host: env["CORVID_HOST"] ?? "127.0.0.1",
            port: env["CORVID_PORT"].flatMap(Int.init) ?? 8080,
            token: env["CORVID_TOKEN"].nonEmpty,
            providers: providers,
            defaultProviderID: env["CORVID_PROVIDER"] ?? "omlx",
            defaultModel: env["CORVID_MODEL"].nonEmpty,
            useToolFallback: env["CORVID_TOOL_FALLBACK"] == "1",
            historyTokenBudget: env["CORVID_HISTORY_TOKENS"].flatMap(Int.init) ?? 128_000,
            anthropicEffort: env["CORVID_ANTHROPIC_EFFORT"].nonEmpty ?? "high",
            dataDirectory: env["CORVID_DATA_DIR"].map { URL(fileURLWithPath: $0) }
                ?? support.appendingPathComponent("Corvid", isDirectory: true)
        )
    }
}

private extension Optional where Wrapped == String {
    var nonEmpty: String? {
        guard let self, !self.isEmpty else { return nil }
        return self
    }
}
