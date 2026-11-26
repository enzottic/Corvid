import Foundation
import Hummingbird
import SwiftAgentCore

@main
struct HarnessServer {
    static func main() async throws {
        let config = ServerConfig.fromEnvironment()
        let store = ChatStore(directory: config.dataDirectory)
        let tools: [AgentTool] = [CurrentTimeTool(), FetchURLTool()]
        let runs = RunManager(store: store, config: config, tools: tools)

        let router = buildRouter(Services(config: config, store: store, runs: runs))
        let app = Application(
            router: router,
            configuration: .init(address: .hostname(config.host, port: config.port), serverName: "AgentHarness")
        )

        print("""
        AgentHarness server
          listening: http://\(config.host):\(config.port)
          providers: \(config.providers.map { "\($0.id) \($0.baseURL.absoluteString)" }.joined(separator: ", "))
          default:   \(config.defaultProviderID)\(config.defaultModel.map { " / \($0)" } ?? "")
          data:      \(config.dataDirectory.path)
          auth:      \(config.token == nil ? "OFF (set HARNESS_TOKEN before exposing beyond localhost)" : "bearer token")
        """)
        if config.token == nil, config.host != "127.0.0.1", config.host != "localhost" {
            print("WARNING: listening beyond localhost without HARNESS_TOKEN. Anyone who can reach this port can use your agent.")
        }

        try await app.runService()
    }
}
