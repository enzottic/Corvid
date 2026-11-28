import Foundation
import CorvidShared
import SwiftAgentCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Apps Corvid knows how to connect to. Anything else can be added by its MCP server's URL.
enum ConnectorCatalog {
    static let all: [ConnectorCatalogEntry] = [
        ConnectorCatalogEntry(
            id: "notion", name: "Notion", url: URL(string: "https://mcp.notion.com/mcp")!,
            summary: "Search, read and edit pages and databases in your workspace."
        ),
    ]
}

enum ConnectorError: LocalizedError {
    case unknownConnector
    case unknownCatalogEntry
    case invalidURL
    case emptyName
    case alreadyAdded(String)
    case signInExpired
    case signInDenied(String)
    case noSignInNeeded

    var errorDescription: String? {
        switch self {
        case .unknownConnector: return "That app isn't connected."
        case .unknownCatalogEntry: return "Corvid doesn't know that app."
        case .invalidURL: return "Use the server's full https:// URL."
        case .emptyName: return "Give the app a name."
        case .alreadyAdded(let name): return "\(name) is already connected."
        case .signInExpired: return "That sign-in took too long. Try again."
        case .signInDenied(let reason): return "Sign-in didn't finish: \(reason)"
        case .noSignInNeeded: return "This app doesn't need signing in."
        }
    }
}

/// A connected app as saved in `connectors.json`, sign-in tokens included, so the file is owner-only.
struct StoredConnector: Codable, Sendable, Equatable {
    var id: String
    var name: String
    var url: URL
    var catalogID: String?
    /// The server turned down a call without a token, so it needs signing in.
    var requiresSignIn: Bool
    var server: OAuthServerInfo?
    var client: OAuthClient?
    var tokens: OAuthTokens?
}

/// The user's connected apps: their MCP servers, sign-ins and tools.
actor ConnectorStore {
    static let toolCacheLifetime: TimeInterval = 300
    static let signInLifetime: TimeInterval = 900

    private struct PendingSignIn {
        var connectorID: String
        var verifier: String
        var startedAt: Date
    }

    private let directory: URL
    private let catalog: [ConnectorCatalogEntry]
    private let session: URLSession
    private var connectors: [StoredConnector] = []
    private var clients: [String: MCPClient] = [:]
    private var toolCache: [String: (tools: [MCPToolInfo], fetchedAt: Date)] = [:]
    private var problems: [String: String] = [:]
    /// What each server's last 401 said, for finding its sign-in server.
    private var challenges: [String: (resourceMetadata: URL?, scope: String?)] = [:]
    private var pendingSignIns: [String: PendingSignIn] = [:]
    /// One refresh at a time per connector: servers that rotate refresh tokens reject the second.
    private var refreshes: [String: Task<OAuthTokens, Error>] = [:]

    init(directory: URL, catalog: [ConnectorCatalogEntry] = ConnectorCatalog.all, session: URLSession = .shared) {
        self.directory = directory
        self.catalog = catalog
        self.session = session
        let saved = (try? Data(contentsOf: Self.fileURL(in: directory)))
            .flatMap { try? JSONDecoder.corvid.decode([StoredConnector].self, from: $0) }
        connectors = saved ?? []
    }

    private static func fileURL(in directory: URL) -> URL { directory.appendingPathComponent("connectors.json") }
    private var fileURL: URL { Self.fileURL(in: directory) }

    // MARK: - Listing and adding

    func list() -> ConnectorList {
        let added = Set(connectors.compactMap(\.catalogID))
        return ConnectorList(connectors: connectors.map(info), catalog: catalog.filter { !added.contains($0.id) })
    }

    func info(_ id: String) -> ConnectorInfo? {
        connectors.first { $0.id == id }.map(info)
    }

    private func info(_ connector: StoredConnector) -> ConnectorInfo {
        let status: ConnectorInfo.Status
        if connector.requiresSignIn, connector.tokens == nil {
            status = .needsSignIn
        } else if problems[connector.id] != nil {
            status = .unavailable
        } else {
            status = .connected
        }
        return ConnectorInfo(
            id: connector.id, name: connector.name, url: connector.url, status: status,
            detail: status == .unavailable ? problems[connector.id] : nil,
            toolCount: toolCache[connector.id]?.tools.count, catalogID: connector.catalogID
        )
    }

    /// Adds an app and checks whether it needs signing in.
    func add(_ request: AddConnectorRequest) async throws -> ConnectorInfo {
        let name: String, url: URL, catalogID: String?
        if let id = request.catalogID {
            guard let entry = catalog.first(where: { $0.id == id }) else { throw ConnectorError.unknownCatalogEntry }
            if connectors.contains(where: { $0.catalogID == id }) { throw ConnectorError.alreadyAdded(entry.name) }
            (name, url, catalogID) = (entry.name, entry.url, id)
        } else {
            guard let given = request.url, let scheme = given.scheme?.lowercased(), given.host() != nil,
                  scheme == "https" || (scheme == "http" && Self.isLocal(given)) else { throw ConnectorError.invalidURL }
            let trimmed = request.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmed.isEmpty else { throw ConnectorError.emptyName }
            (name, url, catalogID) = (trimmed, given, nil)
        }
        let connector = StoredConnector(
            id: uniqueID(for: catalogID ?? name), name: name, url: url, catalogID: catalogID, requiresSignIn: false
        )
        connectors.append(connector)
        try persist()
        _ = await tools(of: connector.id, forceRefresh: true)
        return info(connector.id) ?? info(connector)
    }

    func remove(_ id: String) throws {
        guard connectors.contains(where: { $0.id == id }) else { throw ConnectorError.unknownConnector }
        connectors.removeAll { $0.id == id }
        forgetSession(id)
        problems[id] = nil
        challenges[id] = nil
        try persist()
    }

    /// A short id from the name, like "notion" or "my_wiki_2", that's safe at the front of a tool name.
    private func uniqueID(for name: String) -> String {
        let base = Self.slug(name)
        var candidate = base
        var n = 2
        while connectors.contains(where: { $0.id == candidate }) {
            candidate = "\(base)_\(n)"
            n += 1
        }
        return candidate
    }

    static func slug(_ name: String) -> String {
        let lowered = name.lowercased().unicodeScalars.map { CharacterSet.alphanumerics.contains($0) && $0.isASCII ? Character($0) : "_" }
        let collapsed = String(lowered).split(separator: "_").joined(separator: "_")
        return collapsed.isEmpty ? "app" : String(collapsed.prefix(20))
    }

    private static func isLocal(_ url: URL) -> Bool {
        ["localhost", "127.0.0.1", "::1"].contains(url.host() ?? "")
    }

    // MARK: - Sign-in

    /// Starts signing in to an app. Open the returned URL; it comes back to `redirectURI` for `finishSignIn`.
    func startSignIn(_ id: String, redirectURI: String) async throws -> URL {
        guard let connector = connectors.first(where: { $0.id == id }) else { throw ConnectorError.unknownConnector }
        var server = connector.server
        if server == nil {
            server = try await OAuth.discover(mcpURL: connector.url, challenge: challenges[id] ?? (nil, nil), session: session)
        }
        guard let server else { throw ConnectorError.noSignInNeeded }
        var client = connector.client
        if client?.redirectURI != redirectURI {
            client = try await OAuth.register(with: server, redirectURI: redirectURI, session: session)
        }
        guard let client else { throw OAuthError.noRegistration }
        // Tokens may have been renewed while discovery and registration ran; change only what they found.
        guard var latest = connectors.first(where: { $0.id == id }) else { throw ConnectorError.unknownConnector }
        latest.server = server
        latest.client = client
        save(latest)
        try persist()

        let pkce = OAuth.makePKCE()
        let state = OAuth.randomURLSafe(bytes: 24)
        pendingSignIns = pendingSignIns.filter { Date().timeIntervalSince($0.value.startedAt) < Self.signInLifetime }
        pendingSignIns[state] = PendingSignIn(connectorID: id, verifier: pkce.verifier, startedAt: Date())
        return OAuth.authorizationURL(server: server, client: client, state: state, challenge: pkce.challenge)
    }

    /// Finishes a sign-in from the URL the sign-in page redirected to.
    func finishSignIn(callbackURL: URL) async throws -> ConnectorInfo {
        let items = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard let state = value("state"), let pending = pendingSignIns.removeValue(forKey: state),
              Date().timeIntervalSince(pending.startedAt) < Self.signInLifetime else { throw ConnectorError.signInExpired }
        if let error = value("error") { throw ConnectorError.signInDenied(value("error_description") ?? error) }
        guard let code = value("code"),
              var connector = connectors.first(where: { $0.id == pending.connectorID }),
              let server = connector.server, let client = connector.client else { throw ConnectorError.signInExpired }

        connector.tokens = try await OAuth.exchange(code: code, verifier: pending.verifier, server: server, client: client, session: session)
        connector.requiresSignIn = true
        save(connector)
        try persist()
        forgetSession(connector.id)
        _ = await tools(of: connector.id, forceRefresh: true)
        return info(connector.id) ?? info(connector)
    }

    /// The token to send to an app's server: the saved one, renewed when it's run out or `refresh` is set.
    func accessToken(for id: String, refresh: Bool) async throws -> String? {
        guard let connector = connectors.first(where: { $0.id == id }) else { throw ConnectorError.unknownConnector }
        guard let tokens = connector.tokens else {
            if connector.requiresSignIn { throw MCPError.unauthorized(resourceMetadata: nil, scope: nil) }
            return nil
        }
        guard refresh || tokens.isExpired() else { return tokens.accessToken }
        guard let refreshToken = tokens.refreshToken, let server = connector.server, let client = connector.client else {
            signedOut(id)
            throw MCPError.unauthorized(resourceMetadata: nil, scope: nil)
        }

        let task: Task<OAuthTokens, Error>
        if let running = refreshes[id] {
            task = running
        } else {
            let session = self.session
            task = Task { try await OAuth.refresh(refreshToken, server: server, client: client, session: session) }
            refreshes[id] = task
        }
        defer { refreshes[id] = nil }
        do {
            let renewed = try await task.value
            if var latest = connectors.first(where: { $0.id == id }) {
                latest.tokens = renewed
                save(latest)
                try? persist()
            }
            return renewed.accessToken
        } catch OAuthError.tokenRequestFailed(let status, _) where (400..<500).contains(status) {
            // The sign-in server turned the refresh token down (invalid_grant and the like): it's no good any more.
            signedOut(id)
            throw MCPError.unauthorized(resourceMetadata: nil, scope: nil)
        }
        // Network trouble or a server error: keep the sign-in and let the call fail, so the app shows as unavailable.
    }

    private func signedOut(_ id: String) {
        guard var connector = connectors.first(where: { $0.id == id }) else { return }
        connector.tokens = nil
        connector.requiresSignIn = true
        save(connector)
        try? persist()
    }

    // MARK: - Tools

    /// Tools from every connected app that is working, the names of those apps, and the names of those that aren't.
    /// Connected apps are shared: every persona gets all of them.
    func tools() async -> (tools: [AgentTool], connected: [String], unavailable: [String]) {
        let wanted = connectors
        var fetched: [(StoredConnector, [MCPToolInfo])] = []
        var unavailable: [String] = []
        await withTaskGroup(of: (StoredConnector, [MCPToolInfo]?).self) { group in
            for connector in wanted {
                group.addTask { (connector, await self.tools(of: connector.id, forceRefresh: false)) }
            }
            for await (connector, infos) in group {
                guard let infos else {
                    unavailable.append(connector.name)
                    continue
                }
                fetched.append((connector, infos))
            }
        }
        // Names are cleaned up and cut to 64 characters, so two tools can end up with the same one;
        // model APIs turn down a request with duplicate tool names.
        var tools: [AgentTool] = []
        var used: Set<String> = []
        for (connector, infos) in fetched.sorted(by: { $0.0.id < $1.0.id }) {
            for info in infos {
                let base = MCPTool.toolName(connectorID: connector.id, tool: info.name)
                var name = base
                var n = 2
                while used.contains(name) {
                    let suffix = "_\(n)"
                    name = String(base.prefix(64 - suffix.count)) + suffix
                    n += 1
                }
                used.insert(name)
                tools.append(MCPTool(
                    name: name, connectorID: connector.id, connectorName: connector.name, info: info,
                    // Only apps from the catalog are trusted to say which of their tools just read.
                    trustsReadOnlyHints: connector.catalogID != nil, store: self
                ))
            }
        }
        return (tools.sorted { $0.name < $1.name }, fetched.map(\.0.name).sorted(), unavailable.sorted())
    }

    /// The app's tools, from the cache when it's fresh. Nil when the app needs signing in or failed.
    private func tools(of id: String, forceRefresh: Bool) async -> [MCPToolInfo]? {
        if !forceRefresh, let cached = toolCache[id], Date().timeIntervalSince(cached.fetchedAt) < Self.toolCacheLifetime {
            return cached.tools
        }
        do {
            let tools = try await client(for: id).listTools()
            toolCache[id] = (tools, Date())
            problems[id] = nil
            return tools
        } catch {
            record(error, for: id)
            return nil
        }
    }

    func call(connectorID: String, tool: String, arguments: JSONObject) async throws -> (text: String, isError: Bool) {
        do {
            return try await client(for: connectorID).callTool(tool, arguments: arguments)
        } catch MCPError.rpc(let code, let message) {
            // The server answered, it just turned this call down (bad arguments and the like): the app is fine.
            throw MCPError.rpc(code: code, message: message)
        } catch {
            record(error, for: connectorID)
            throw error
        }
    }

    private func record(_ error: Error, for id: String) {
        toolCache[id] = nil
        if case MCPError.unauthorized(let metadata, let scope) = error {
            challenges[id] = (metadata ?? challenges[id]?.resourceMetadata, scope ?? challenges[id]?.scope)
            if var connector = connectors.first(where: { $0.id == id }), !connector.requiresSignIn || connector.tokens != nil {
                connector.requiresSignIn = true
                connector.tokens = nil
                save(connector)
                try? persist()
            }
            problems[id] = nil
        } else {
            problems[id] = error.localizedDescription
        }
    }

    private func client(for id: String) throws -> MCPClient {
        if let client = clients[id] { return client }
        guard let connector = connectors.first(where: { $0.id == id }) else { throw ConnectorError.unknownConnector }
        let client = MCPClient(url: connector.url, session: session) { [weak self] refresh in
            guard let self else { return nil }
            return try await self.accessToken(for: id, refresh: refresh)
        }
        clients[id] = client
        return client
    }

    private func forgetSession(_ id: String) {
        clients[id] = nil
        toolCache[id] = nil
    }

    private func save(_ connector: StoredConnector) {
        guard let index = connectors.firstIndex(where: { $0.id == connector.id }) else { return }
        connectors[index] = connector
    }

    private func persist() throws {
        let data = try JSONEncoder.corvid.encode(connectors)
        try writeOwnerOnly(String(decoding: data, as: UTF8.self), to: fileURL, in: directory)
    }
}

/// One tool of a connected app, as the agent sees it: `<connector id>__<tool name>`.
struct MCPTool: AgentTool {
    /// `<connector id>__<tool name>`, made unique among the run's tools.
    let name: String
    let connectorID: String
    let connectorName: String
    let info: MCPToolInfo
    /// Whether the server's read-only hints decide which calls skip approval. Otherwise every call asks.
    let trustsReadOnlyHints: Bool
    let store: ConnectorStore

    static let separator = "__"

    /// Model APIs allow letters, digits, `_` and `-`, up to 64 characters.
    static func toolName(connectorID: String, tool: String) -> String {
        let cleaned = String(tool.unicodeScalars.map {
            CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "_" || $0 == "-" ? Character($0) : "_"
        })
        return String((connectorID + separator + cleaned).prefix(64))
    }

    var description: String { "[\(connectorName)] \(info.description)" }
    var inputSchema: JSONObject { info.inputSchema }
    var safetyLevel: ToolSafetyLevel { info.isReadOnly && trustsReadOnlyHints ? .safe : .needsConfirmation }

    func execute(input: JSONObject) async throws -> String {
        let result = try await store.call(connectorID: connectorID, tool: info.name, arguments: input)
        if result.isError { throw MCPError.rpc(code: 0, message: result.text) }
        return result.text
    }

    func humanReadableSummary(for input: JSONObject) -> String {
        let action = info.title ?? info.name.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
        let details = DisplayMapping.argumentSummary(input)
        return details.isEmpty ? "\(connectorName): \(action)" : "\(connectorName): \(action) (\(details.prefix(300)))"
    }
}
