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
    /// Set by CORVID_HISTORY_TOKENS for every provider; otherwise it depends on the provider.
    var historyTokenBudgetOverride: Int?
    var anthropicEffort: String
    /// OpenRouter's `reasoning.effort` (minimal, low, medium, high); nil leaves it to the model.
    var reasoningEffort: String?
    var dataDirectory: URL

    static let hostedHistoryTokenBudget = 32_000
    static let localHistoryTokenBudget = 128_000

    /// How much history a run resends. Hosted APIs bill every resent token on every call of the loop,
    /// so they get a tighter window; older turns live on in the summary.
    func historyTokenBudget(for endpoint: ProviderEndpoint) -> Int {
        historyTokenBudgetOverride ?? (endpoint.requiresAPIKey ? Self.hostedHistoryTokenBudget : Self.localHistoryTokenBudget)
    }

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
            historyTokenBudgetOverride: env["CORVID_HISTORY_TOKENS"].flatMap(Int.init),
            anthropicEffort: env["CORVID_ANTHROPIC_EFFORT"].nonEmpty ?? "high",
            // Thinking is billed as output. "default" sends nothing and lets the model decide.
            reasoningEffort: (env["CORVID_REASONING_EFFORT"].nonEmpty ?? "low").lowercased() == "default"
                ? nil : (env["CORVID_REASONING_EFFORT"].nonEmpty ?? "low").lowercased(),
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
