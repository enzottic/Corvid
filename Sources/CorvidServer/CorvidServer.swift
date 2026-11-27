import Foundation
import Hummingbird
import SwiftAgentCore

@main
struct CorvidServer {
    static func main() async throws {
        let config = ServerConfig.fromEnvironment()
        let store = PersonaStore(directory: config.dataDirectory)
        let memory = MemoryStore(directory: config.dataDirectory)
        let tools: [AgentTool] = [
            CurrentTimeTool(), WebSearchTool(), FetchURLTool(), RememberTool(memory: memory), ForgetTool(memory: memory),
            ListDirectoryTool(), ReadFileTool(), WriteFileTool(), EditFileTool(), RunCommandTool(),
        ]
        let keys = ProviderKeys(endpoints: config.providers, directory: config.dataDirectory)
        let runs = RunManager(store: store, config: config, keys: keys, tools: tools, memory: memory)

        let router = buildRouter(Services(config: config, store: store, runs: runs, memory: memory, keys: keys))
        let app = Application(
            router: router,
            configuration: .init(address: .hostname(config.host, port: config.port), serverName: "Corvid")
        )

        print("""
        Corvid server
          listening: http://\(config.host):\(config.port)
          providers: \(config.providers.map { "\($0.id) \($0.baseURL.absoluteString)" }.joined(separator: ", "))
          default:   \(config.defaultProviderID)\(config.defaultModel.map { " / \($0)" } ?? "")
          data:      \(config.dataDirectory.path)
          auth:      \(config.token == nil ? "OFF (set CORVID_TOKEN before exposing beyond localhost)" : "bearer token")
        """)
        if config.token == nil, config.host != "127.0.0.1", config.host != "localhost" {
            print("WARNING: listening beyond localhost without CORVID_TOKEN. Anyone who can reach this port can use your agent.")
        }

        try await app.runService()
    }
}
