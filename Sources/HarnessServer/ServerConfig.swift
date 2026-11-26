import Foundation

struct ProviderEndpoint: Sendable, Equatable {
    var id: String
    var name: String
    var baseURL: URL
    var apiKey: String?
}

struct ServerConfig: Sendable {
    var host: String
    var port: Int
    var token: String?
    var providers: [ProviderEndpoint]
    var defaultProviderID: String
    var defaultModel: String?
    var useToolFallback: Bool
    var dataDirectory: URL

    func provider(_ id: String) -> ProviderEndpoint? {
        providers.first { $0.id == id }
    }

    static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> ServerConfig {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let providers = [
            ProviderEndpoint(
                id: "omlx",
                name: "oMLX",
                baseURL: URL(string: env["HARNESS_OMLX_URL"] ?? "http://127.0.0.1:8000/v1")!,
                apiKey: env["OMLX_API_KEY"].nonEmpty
            ),
            ProviderEndpoint(
                id: "ollama",
                name: "Ollama",
                baseURL: URL(string: env["HARNESS_OLLAMA_URL"] ?? "http://127.0.0.1:11434/v1")!,
                apiKey: nil
            ),
        ]
        return ServerConfig(
            host: env["HARNESS_HOST"] ?? "127.0.0.1",
            port: env["HARNESS_PORT"].flatMap(Int.init) ?? 8080,
            token: env["HARNESS_TOKEN"].nonEmpty,
            providers: providers,
            defaultProviderID: env["HARNESS_PROVIDER"] ?? "omlx",
            defaultModel: env["HARNESS_MODEL"].nonEmpty,
            useToolFallback: env["HARNESS_TOOL_FALLBACK"] == "1",
            dataDirectory: env["HARNESS_DATA_DIR"].map { URL(fileURLWithPath: $0) }
                ?? support.appendingPathComponent("AgentHarness", isDirectory: true)
        )
    }
}

private extension Optional where Wrapped == String {
    var nonEmpty: String? {
        guard let self, !self.isEmpty else { return nil }
        return self
    }
}
