import Foundation
import SwiftAgentCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A tool an MCP server offers.
struct MCPToolInfo: Sendable, Equatable {
    var name: String
    var title: String?
    var description: String
    var inputSchema: JSONObject
    /// The server says the tool only reads. Calls to other tools wait for the user's OK.
    var isReadOnly: Bool
}

enum MCPError: LocalizedError, Equatable {
    /// The server wants a (new) access token. `resourceMetadata` is from its `WWW-Authenticate` header.
    case unauthorized(resourceMetadata: URL?, scope: String?)
    case httpStatus(Int, String)
    case rpc(code: Int, message: String)
    case badResponse(String)

    var errorDescription: String? {
        switch self {
        case .unauthorized: return "The app needs signing in again. Open Settings > Connected Apps."
        case .httpStatus(let code, let body): return body.isEmpty ? "The app's server responded with HTTP \(code)." : "HTTP \(code): \(body.prefix(300))"
        case .rpc(_, let message): return message
        case .badResponse(let detail): return "The app's server sent something unexpected: \(detail)"
        }
    }
}

/// A client for one MCP server over the Streamable HTTP transport: JSON-RPC requests POSTed to one URL,
/// answered with JSON or a short event stream.
actor MCPClient {
    static let protocolVersion = "2025-06-18"

    let url: URL
    /// Returns the bearer token to send, or nil for a server without sign-in. `refresh` asks for a new one
    /// after the server turned the last one down.
    private let token: @Sendable (_ refresh: Bool) async throws -> String?
    private let session: URLSession
    private var sessionID: String?
    private var negotiatedVersion: String?
    /// The session being set up, shared by calls that arrive meanwhile so they don't each start one.
    private var initializing: Task<Void, Error>?
    private var nextID = 1

    init(url: URL, session: URLSession = .shared, token: @escaping @Sendable (_ refresh: Bool) async throws -> String? = { _ in nil }) {
        self.url = url
        self.session = session
        self.token = token
    }

    func listTools() async throws -> [MCPToolInfo] {
        var tools: [MCPToolInfo] = []
        var cursor: String?
        repeat {
            let params: JSONObject = cursor.map { ["cursor": .string($0)] } ?? [:]
            let result = try await request("tools/list", params: params)
            for case .object(let tool) in result["tools"]?.arrayValue ?? [] {
                guard let name = tool["name"]?.stringValue else { continue }
                let annotations = tool["annotations"]?.objectValue ?? [:]
                tools.append(MCPToolInfo(
                    name: name,
                    title: tool["title"]?.stringValue ?? annotations["title"]?.stringValue,
                    description: tool["description"]?.stringValue ?? "",
                    inputSchema: tool["inputSchema"]?.objectValue ?? ["type": .string("object")],
                    isReadOnly: annotations["readOnlyHint"]?.boolValue ?? false
                ))
            }
            cursor = result["nextCursor"]?.stringValue
        } while cursor != nil && tools.count < 1_000
        return tools
    }

    /// Calls a tool and returns its result as text for the model.
    func callTool(_ name: String, arguments: JSONObject) async throws -> (text: String, isError: Bool) {
        let result = try await request("tools/call", params: ["name": .string(name), "arguments": .object(arguments)])
        return (Self.text(ofToolResult: result), result["isError"]?.boolValue ?? false)
    }

    // MARK: - JSON-RPC

    private func request(_ method: String, params: JSONObject) async throws -> JSONObject {
        try await ensureInitialized()
        do {
            return try await rpc(method, params: params)
        } catch MCPError.httpStatus(404, _) where sessionID != nil {
            // The server ended our session; start a new one and try once more.
            sessionID = nil
            negotiatedVersion = nil
            try await ensureInitialized()
            return try await rpc(method, params: params)
        }
    }

    private func ensureInitialized() async throws {
        if negotiatedVersion != nil { return }
        if let initializing { return try await initializing.value }
        let task = Task { try await self.initialize() }
        initializing = task
        defer { initializing = nil }
        try await task.value
    }

    private func initialize() async throws {
        let result = try await rpc("initialize", params: [
            "protocolVersion": .string(Self.protocolVersion),
            "capabilities": .object([:]),
            "clientInfo": .object(["name": .string("Corvid"), "version": .string("0.1")]),
        ])
        negotiatedVersion = result["protocolVersion"]?.stringValue ?? Self.protocolVersion
        _ = try await post(["jsonrpc": .string("2.0"), "method": .string("notifications/initialized")], expectsReply: false)
    }

    private func rpc(_ method: String, params: JSONObject) async throws -> JSONObject {
        let id = nextID
        nextID += 1
        let message: JSONObject = ["jsonrpc": .string("2.0"), "id": .number(Double(id)), "method": .string(method), "params": .object(params)]
        guard let reply = try await post(message, expectsReply: true, id: id) else {
            throw MCPError.badResponse("no reply to \(method)")
        }
        if case .object(let error)? = reply["error"] {
            throw MCPError.rpc(code: error["code"]?.doubleValue.map(Int.init) ?? 0, message: error["message"]?.stringValue ?? "Unknown error")
        }
        return reply["result"]?.objectValue ?? [:]
    }

    /// POSTs one message. Retries once with a refreshed token when the server says it's no longer valid.
    private func post(_ message: JSONObject, expectsReply: Bool, id: Int = 0) async throws -> JSONObject? {
        do {
            return try await send(message, expectsReply: expectsReply, id: id, refreshToken: false)
        } catch MCPError.unauthorized {
            return try await send(message, expectsReply: expectsReply, id: id, refreshToken: true)
        }
    }

    private func send(_ message: JSONObject, expectsReply: Bool, id: Int, refreshToken: Bool) async throws -> JSONObject? {
        var request = URLRequest(url: url, timeoutInterval: 120)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let negotiatedVersion { request.setValue(negotiatedVersion, forHTTPHeaderField: "MCP-Protocol-Version") }
        if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
        if let token = try await token(refreshToken) { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        request.httpBody = try JSONEncoder().encode(message)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw MCPError.badResponse("not HTTP") }
        if http.statusCode == 401 {
            let challenge = OAuth.parseChallenge(http.value(forHTTPHeaderField: "WWW-Authenticate"))
            throw MCPError.unauthorized(resourceMetadata: challenge.resourceMetadata, scope: challenge.scope)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw MCPError.httpStatus(http.statusCode, String(decoding: data.prefix(2_000), as: UTF8.self))
        }
        if let newSession = http.value(forHTTPHeaderField: "Mcp-Session-Id") { sessionID = newSession }
        guard expectsReply else { return nil }

        let contentType = http.value(forHTTPHeaderField: "Content-Type") ?? ""
        let messages = contentType.contains("text/event-stream")
            ? Self.eventStreamMessages(data)
            : [try JSONDecoder().decode(JSONValue.self, from: data)].compactMap(\.objectValue)
        return messages.first { $0["id"]?.doubleValue == Double(id) && ($0["result"] != nil || $0["error"] != nil) }
    }

    // MARK: - Parsing

    /// The JSON messages in an event stream body (`data:` lines, events split by blank lines).
    static func eventStreamMessages(_ data: Data) -> [JSONObject] {
        let text = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
        return text.components(separatedBy: "\n\n").compactMap { event in
            let payload = event.split(separator: "\n", omittingEmptySubsequences: false)
                .filter { $0.hasPrefix("data:") }
                .map { line -> Substring in
                    let rest = line.dropFirst(5)
                    return rest.first == " " ? rest.dropFirst() : rest
                }
                .joined(separator: "\n")
            guard !payload.isEmpty else { return nil }
            return (try? JSONDecoder().decode(JSONValue.self, from: Data(payload.utf8)))?.objectValue
        }
    }

    static let maxResultCharacters = 20_000

    /// Text blocks as they are, other content as a short note, cut to a size the model can take in.
    static func text(ofToolResult result: JSONObject) -> String {
        var parts: [String] = []
        for case .object(let block) in result["content"]?.arrayValue ?? [] {
            switch block["type"]?.stringValue {
            case "text":
                parts.append(block["text"]?.stringValue ?? "")
            case "resource":
                let resource = block["resource"]?.objectValue ?? [:]
                parts.append(resource["text"]?.stringValue ?? "[Resource \(resource["uri"]?.stringValue ?? "")]")
            case "resource_link":
                parts.append("[\(block["name"]?.stringValue ?? "Link"): \(block["uri"]?.stringValue ?? "")]")
            case "image": parts.append("[Image]")
            case "audio": parts.append("[Audio]")
            default: break
            }
        }
        if parts.isEmpty, let structured = result["structuredContent"],
           let data = try? JSONEncoder().encode(structured) {
            parts.append(String(decoding: data, as: UTF8.self))
        }
        let text = parts.joined(separator: "\n\n")
        guard text.count > maxResultCharacters else { return text.isEmpty ? "(No output)" : text }
        return String(text.prefix(maxResultCharacters)) + "\n\n[Truncated: the result is \(text.count) characters]"
    }
}

extension JSONValue {
    var arrayValue: [JSONValue]? { if case .array(let value) = self { return value }; return nil }
}
