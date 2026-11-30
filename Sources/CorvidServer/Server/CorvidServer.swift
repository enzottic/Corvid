import Foundation
import Hummingbird
import SwiftAgentCore

@main
struct CorvidServer {
    static func main() async throws {
        // Line-buffer stdout so prints reach `docker logs` and log files as they happen, not when a buffer fills.
        setvbuf(stdout, nil, _IOLBF, 0)
        let config = ServerConfig.fromEnvironment()
        let store = PersonaStore(directory: config.dataDirectory)
        let memory = MemoryStore(directory: config.dataDirectory)
        let search = SearchSettings(directory: config.dataDirectory)
        let timeZone = UserTimeZone(directory: config.dataDirectory)
        let tools: [AgentTool] = [
            CurrentTimeTool(timeZone: timeZone), WebSearchTool(settings: search), FetchURLTool(), RememberTool(memory: memory), ForgetTool(memory: memory),
            ListDirectoryTool(), ReadFileTool(), WriteFileTool(), EditFileTool(), RunCommandTool(),
        ]
        let keys = ProviderKeys(endpoints: config.providers, directory: config.dataDirectory)
        let schedules = ScheduleStore(directory: config.dataDirectory, calendar: timeZone.calendar)
        let apns = APNsCredentials.load(from: config.dataDirectory)
        let notifier = Notifier(directory: config.dataDirectory, credentials: apns)
        let connectors = ConnectorStore(directory: config.dataDirectory)
        // Fetch connected apps' tools now, so the first message doesn't wait for them.
        Task { _ = await connectors.tools() }
        let runs = RunManager(store: store, config: config, keys: keys, tools: tools, memory: memory, schedules: schedules, connectors: connectors, timeZone: timeZone, notifier: notifier)
        let scheduler = Scheduler(schedules: schedules, store: store, runs: runs, notifier: notifier)
        await scheduler.start()

        let router = buildRouter(Services(
            config: config, store: store, runs: runs, memory: memory, keys: keys, search: search, schedules: schedules, notifier: notifier,
            connectors: connectors, timeZone: timeZone
        ))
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
          time zone: \(timeZone.current.identifier)
          push:      \(apns.map { "APNs key \($0.keyID) for \($0.topic)" } ?? "off (run scripts/corvid apns-key to set up)")
          one-click: \(await connectors.oneClickGroups.isEmpty ? "none (`corvid google-client` sets up Gmail and Drive)" : await connectors.oneClickGroups.joined(separator: ", "))
          auth:      \(config.token == nil ? "OFF (set CORVID_TOKEN before exposing beyond localhost)" : "bearer token")
        """)
        if config.token == nil, config.host != "127.0.0.1", config.host != "localhost" {
            print("WARNING: listening beyond localhost without CORVID_TOKEN. Anyone who can reach this port can use your agent.")
        }

        try await app.runService()
    }
}
