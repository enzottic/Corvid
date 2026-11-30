import Foundation
import CorvidShared
import SwiftAgentCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// An app in the catalog, with what the server needs to sign in to it.
struct CatalogApp: Sendable {
    var entry: ConnectorCatalogEntry
    /// Scopes to ask for, in place of everything the server's metadata lists.
    var scopes: [String]?
    /// Extra parameters for the sign-in page, like Google's `access_type=offline`.
    var authorizationParameters: [String: String] = [:]
    /// The server answers some calls without a token, so the first probe can't tell that it needs signing in.
    var requiresSignIn = false
}

/// Apps Corvid knows how to connect to. Anything else can be added by its MCP server's URL.
enum ConnectorCatalog {
    static let googleClientSetup = OAuthClientSetup(
        group: "google",
        setupURL: URL(string: "https://console.cloud.google.com/auth/overview/personal?apis=ws,wsmcp,tasksmcp&clientType=web&isAgent=true")!,
        instructions: """
        Google needs your own OAuth client. Open Google Cloud's personal setup, which makes a client only your Google \
        account can use. Keep "Use this client for an AI-powered agent" on, add the redirect address below as an \
        authorized redirect URI, then paste the client ID and secret here. Gmail and Google Drive share it.
        """
    )

    /// Google's servers return a refresh token only for offline access, and again only if consent is asked for.
    private static let googleParameters = ["access_type": "offline", "prompt": "consent"]

    // Google's `mcp/v1self` endpoints: the `mcp/v1` ones need form elicitation, which Corvid doesn't do yet.
    static let all: [CatalogApp] = [
        CatalogApp(entry: ConnectorCatalogEntry(
            id: "notion", name: "Notion", url: URL(string: "https://mcp.notion.com/mcp")!,
            summary: "Search, read and edit pages and databases in your workspace."
        )),
        CatalogApp(
            entry: ConnectorCatalogEntry(
                id: "gmail", name: "Gmail", url: URL(string: "https://gmailmcp.googleapis.com/mcp/v1self")!,
                summary: "Search and read mail, write drafts, and label, archive or trash messages.",
                oauthClientSetup: googleClientSetup
            ),
            scopes: [
                "https://www.googleapis.com/auth/gmail.readonly",
                "https://www.googleapis.com/auth/gmail.compose",
                "https://www.googleapis.com/auth/gmail.modify",
                "https://www.googleapis.com/auth/gmail.settings.basic",
            ],
            authorizationParameters: googleParameters,
            requiresSignIn: true
        ),
        CatalogApp(
            entry: ConnectorCatalogEntry(
                id: "google_drive", name: "Google Drive", url: URL(string: "https://drivemcp.googleapis.com/mcp/v1self")!,
                summary: "Search and read your files, and create or update files Corvid makes.",
                oauthClientSetup: googleClientSetup
            ),
            scopes: [
                "https://www.googleapis.com/auth/drive.readonly",
                "https://www.googleapis.com/auth/drive.file",
            ],
            authorizationParameters: googleParameters,
            requiresSignIn: true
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
    case needsOAuthClient(String)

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
        case .needsOAuthClient(let name): return "\(name) needs your own OAuth client. Paste its client ID and secret."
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
        /// Where this sign-in returns to. The token request has to name the same address, and a later sign-in
        /// (from another device, say) may have changed the client's saved one.
        var redirectURI: String
        var startedAt: Date
    }

    private let directory: URL
    private let catalog: [CatalogApp]
    private let session: URLSession
    private let toolCacheLifetime: TimeInterval
    private var connectors: [StoredConnector] = []
    private var clients: [String: MCPClient] = [:]
    private var toolCache: [String: (tools: [MCPToolInfo], fetchedAt: Date)] = [:]
    private var problems: [String: String] = [:]
    /// Apps whose tool list is being fetched again in the background.
    private var refreshing: Set<String> = []
    /// What each server's last 401 said, for finding its sign-in server.
    private var challenges: [String: (resourceMetadata: URL?, scope: String?)] = [:]
    private var pendingSignIns: [String: PendingSignIn] = [:]
    /// One refresh at a time per connector: servers that rotate refresh tokens reject the second.
    private var refreshes: [String: Task<OAuthTokens, Error>] = [:]

    /// OAuth clients set up once for the whole server, by sign-in group (like "google"). With one, the group's
    /// apps connect in one click: the app never asks for a client.
    private let serverClients: [String: OAuthClient]

    init(directory: URL, catalog: [CatalogApp] = ConnectorCatalog.all, session: URLSession = .shared,
         environment: [String: String] = ProcessInfo.processInfo.environment,
         toolCacheLifetime: TimeInterval = ConnectorStore.toolCacheLifetime) {
        self.directory = directory
        self.catalog = catalog
        self.session = session
        self.toolCacheLifetime = toolCacheLifetime
        let saved = (try? Data(contentsOf: Self.fileURL(in: directory)))
            .flatMap { try? JSONDecoder.corvid.decode([StoredConnector].self, from: $0) }
        connectors = saved ?? []
        let groups = Set(catalog.compactMap(\.entry.oauthClientSetup?.group))
        serverClients = Self.loadServerClients(groups: groups, directory: directory, environment: environment)
    }

    /// Each group's client from `<group>-oauth-client.json` in the data directory (what `corvid google-client`
    /// writes), or else `<GROUP>_OAUTH_CLIENT_ID` and `<GROUP>_OAUTH_CLIENT_SECRET` in the environment.
    static func loadServerClients(groups: Set<String>, directory: URL, environment: [String: String]) -> [String: OAuthClient] {
        struct File: Decodable { var clientID: String; var clientSecret: String? }
        var clients: [String: OAuthClient] = [:]
        for group in groups {
            let prefix = group.uppercased()
            var id = environment["\(prefix)_OAUTH_CLIENT_ID"]
            var secret = environment["\(prefix)_OAUTH_CLIENT_SECRET"]
            if let data = try? Data(contentsOf: directory.appendingPathComponent("\(group)-oauth-client.json")),
               let file = try? JSONDecoder().decode(File.self, from: data) {
                (id, secret) = (file.clientID, file.clientSecret)
            }
            let trimmedID = id?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmedID.isEmpty else { continue }
            let trimmedSecret = secret?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            clients[group] = OAuthClient(
                clientID: trimmedID, clientSecret: trimmedSecret.isEmpty ? nil : trimmedSecret,
                redirectURI: "", isUserProvided: true
            )
        }
        return clients
    }

    /// Groups whose apps connect in one click, for the startup summary.
    var oneClickGroups: [String] { serverClients.keys.sorted() }

    private static func fileURL(in directory: URL) -> URL { directory.appendingPathComponent("connectors.json") }
    private var fileURL: URL { Self.fileURL(in: directory) }

    // MARK: - Listing and adding

    func list() -> ConnectorList {
        let added = Set(connectors.compactMap(\.catalogID))
        let entries = catalog.map(\.entry).filter { !added.contains($0.id) }.map { entry -> ConnectorCatalogEntry in
            var entry = entry
            guard let group = entry.oauthClientSetup?.group else { return entry }
            if serverClients[group] != nil {
                // The server has the client, so to the app this is an ordinary one-click app.
                entry.oauthClientSetup = nil
                entry.hasOAuthClient = true
            } else {
                entry.hasOAuthClient = savedClient(group: group) != nil
            }
            return entry
        }
        return ConnectorList(connectors: connectors.map(info), catalog: entries)
    }

    private func catalogApp(_ connector: StoredConnector) -> CatalogApp? {
        connector.catalogID.flatMap { id in catalog.first { $0.entry.id == id } }
    }

    /// The server's client for `group`, or else one the user gave for another app in it, to share with this one.
    private func savedClient(group: String) -> OAuthClient? {
        if let client = serverClients[group] { return client }
        return connectors.first { catalogApp($0)?.entry.oauthClientSetup?.group == group && $0.client?.isUserProvided == true }?.client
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
            toolCount: toolCache[connector.id]?.tools.count, catalogID: connector.catalogID,
            signsInThroughServer: connector.client?.isUserProvided == true
        )
    }

    /// Adds an app and checks whether it needs signing in.
    func add(_ request: AddConnectorRequest) async throws -> ConnectorInfo {
        let name: String, url: URL, catalogID: String?
        var requiresSignIn = false
        var client: OAuthClient?
        let givenID = request.oauthClientID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !givenID.isEmpty {
            let secret = request.oauthClientSecret?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            client = OAuthClient(clientID: givenID, clientSecret: secret.isEmpty ? nil : secret, redirectURI: "", isUserProvided: true)
        }
        if let id = request.catalogID {
            guard let app = catalog.first(where: { $0.entry.id == id }) else { throw ConnectorError.unknownCatalogEntry }
            let entry = app.entry
            if connectors.contains(where: { $0.catalogID == id }) { throw ConnectorError.alreadyAdded(entry.name) }
            if let group = entry.oauthClientSetup?.group, client == nil {
                guard let shared = savedClient(group: group) else { throw ConnectorError.needsOAuthClient(entry.name) }
                client = shared
            }
            (name, url, catalogID) = (entry.name, entry.url, id)
            requiresSignIn = app.requiresSignIn
        } else {
            guard let given = request.url, let scheme = given.scheme?.lowercased(), given.host() != nil,
                  scheme == "https" || (scheme == "http" && Self.isLocal(given)) else { throw ConnectorError.invalidURL }
            let trimmed = request.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmed.isEmpty else { throw ConnectorError.emptyName }
            (name, url, catalogID) = (trimmed, given, nil)
        }
        let connector = StoredConnector(
            id: uniqueID(for: catalogID ?? name), name: name, url: url, catalogID: catalogID,
            requiresSignIn: requiresSignIn, client: client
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
        let app = catalogApp(connector)
        var server = connector.server
        if server == nil {
            server = try await OAuth.discover(mcpURL: connector.url, challenge: challenges[id] ?? (nil, nil), session: session)
            if let scopes = app?.scopes { server?.scope = scopes.joined(separator: " ") }
        }
        guard let server else { throw ConnectorError.noSignInNeeded }
        var client = connector.client
        if client?.isUserProvided == true {
            // The user's own client: it returns to whatever address they registered with it, which the app passes.
            client?.redirectURI = redirectURI
        } else if client?.redirectURI != redirectURI {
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
        pendingSignIns[state] = PendingSignIn(connectorID: id, verifier: pkce.verifier, redirectURI: client.redirectURI, startedAt: Date())
        return OAuth.authorizationURL(
            server: server, client: client, state: state, challenge: pkce.challenge,
            extraParameters: app?.authorizationParameters ?? [:]
        )
    }

    /// Finishes a sign-in from the URL the sign-in page redirected to.
    func finishSignIn(callbackURL: URL) async throws -> ConnectorInfo {
        try await finishSignIn(query: URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)?.queryItems ?? [])
    }

    func finishSignIn(query items: [URLQueryItem]) async throws -> ConnectorInfo {
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard let state = value("state"), let pending = pendingSignIns.removeValue(forKey: state),
              Date().timeIntervalSince(pending.startedAt) < Self.signInLifetime else { throw ConnectorError.signInExpired }
        if let error = value("error") { throw ConnectorError.signInDenied(value("error_description") ?? error) }
        guard let code = value("code"),
              var connector = connectors.first(where: { $0.id == pending.connectorID }),
              let server = connector.server, var client = connector.client else { throw ConnectorError.signInExpired }
        client.redirectURI = pending.redirectURI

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

    /// The app's tools, from the cache when there is one. Nil when the app needs signing in or failed.
    /// A cached list past its lifetime is still used, so a message never waits on the app, and is fetched
    /// again in the background for next time. If the app stopped working, the call that fails says so.
    private func tools(of id: String, forceRefresh: Bool) async -> [MCPToolInfo]? {
        if !forceRefresh, let cached = toolCache[id] {
            if Date().timeIntervalSince(cached.fetchedAt) >= toolCacheLifetime { refreshInBackground(id) }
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

    private func refreshInBackground(_ id: String) {
        guard refreshing.insert(id).inserted else { return }
        Task {
            _ = await self.tools(of: id, forceRefresh: true)
            self.finishedRefreshing(id)
        }
    }

    private func finishedRefreshing(_ id: String) {
        refreshing.remove(id)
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
