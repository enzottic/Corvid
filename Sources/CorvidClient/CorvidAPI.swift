import Foundation
import CorvidShared

@_exported import CorvidShared

public struct CorvidConnection: Codable, Sendable, Equatable {
    public var baseURL: URL
    public var token: String?

    public init(baseURL: URL, token: String? = nil) {
        self.baseURL = baseURL
        self.token = token
    }

    public static let localDefault = CorvidConnection(baseURL: URL(string: "http://127.0.0.1:8080")!)
}

public enum CorvidAPIError: LocalizedError, Sendable {
    case badStatus(Int, String)
    case runGone
    case unreachable(URL)

    public var errorDescription: String? {
        switch self {
        case .badStatus(401, _): return "The server rejected the token."
        case .badStatus(let code, let body):
            if let message = Self.serverMessage(in: body) { return message }
            return body.isEmpty ? "Server error (\(code))." : "Server error (\(code)): \(body)"
        case .runGone: return "The run is no longer available on the server."
        case .unreachable(let url): return "Can't reach the Corvid server at \(url.absoluteString). Is it running?"
        }
    }

    /// Pulls `error.message` out of a Hummingbird `{"error":{"message":…}}` body.
    private static func serverMessage(in body: String) -> String? {
        struct Envelope: Decodable {
            struct Inner: Decodable { let message: String? }
            let error: Inner
        }
        guard let message = try? JSONDecoder().decode(Envelope.self, from: Data(body.utf8)).error.message,
              !message.isEmpty else { return nil }
        return message
    }
}

public final class CorvidAPI: Sendable {
    public let connection: CorvidConnection
    private let session: URLSession

    public init(connection: CorvidConnection) {
        self.connection = connection
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 600
        configuration.waitsForConnectivity = false
        self.session = URLSession(configuration: configuration)
    }

    public func health() async throws {
        _ = try await send(request("GET", "health"))
    }

    public func models() async throws -> ModelList {
        try await get("api/models")
    }

    public func listChats() async throws -> [ChatSummary] {
        try await get("api/chats")
    }

    public func createChat(providerID: String? = nil, model: String? = nil) async throws -> ChatSummary {
        var req = request("POST", "api/chats")
        req.httpBody = try JSONEncoder.corvid.encode(CreateChatRequest(providerID: providerID, model: model))
        return try await decode(send(req))
    }

    public func chat(_ id: UUID) async throws -> ChatDetail {
        try await get("api/chats/\(id.uuidString)")
    }

    public func changeModel(of chatID: UUID, providerID: String, model: String) async throws -> ChatSummary {
        var req = request("PUT", "api/chats/\(chatID.uuidString)/model")
        req.httpBody = try JSONEncoder.corvid.encode(ChangeModelRequest(providerID: providerID, model: model))
        return try await decode(send(req))
    }

    public func updateChat(_ chatID: UUID, title: String? = nil, isPinned: Bool? = nil) async throws -> ChatSummary {
        var req = request("PATCH", "api/chats/\(chatID.uuidString)")
        req.httpBody = try JSONEncoder.corvid.encode(UpdateChatRequest(title: title, isPinned: isPinned))
        return try await decode(send(req))
    }

    public func memories() async throws -> [MemoryFact] {
        try await get("api/memory")
    }

    public func deleteMemory(_ id: UUID) async throws {
        _ = try await send(request("DELETE", "api/memory/\(id.uuidString)"))
    }

    public func deleteAllMemories() async throws {
        _ = try await send(request("DELETE", "api/memory"))
    }

    public func deleteChat(_ id: UUID) async throws {
        _ = try await send(request("DELETE", "api/chats/\(id.uuidString)"))
    }

    public func sendMessage(_ text: String, to chatID: UUID) async throws -> UUID {
        var req = request("POST", "api/chats/\(chatID.uuidString)/messages")
        req.httpBody = try JSONEncoder.corvid.encode(SendMessageRequest(text: text))
        let response: StartRunResponse = try await decode(send(req))
        return response.runID
    }

    public func respondToApproval(_ approvalID: UUID, in runID: UUID, approved: Bool) async throws {
        var req = request("POST", "api/runs/\(runID.uuidString)/approvals/\(approvalID.uuidString)")
        req.httpBody = try JSONEncoder.corvid.encode(ApprovalDecision(approved: approved))
        _ = try await send(req)
    }

    public func cancelRun(_ runID: UUID) async throws {
        _ = try await send(request("POST", "api/runs/\(runID.uuidString)/cancel"))
    }

    public func events(runID: UUID, after: Int = 0) -> AsyncThrowingStream<SequencedEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var lastSeq = after
                var failures = 0
                while !Task.isCancelled {
                    do {
                        var req = request("GET", "api/runs/\(runID.uuidString)/events", query: [URLQueryItem(name: "after", value: String(lastSeq))])
                        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                        let (bytes, response) = try await session.bytes(for: req)
                        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                        if status == 404 { throw CorvidAPIError.runGone }
                        guard (200..<300).contains(status) else { throw CorvidAPIError.badStatus(status, "") }

                        for try await line in bytes.lines {
                            guard line.hasPrefix("data:") else { continue }
                            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                            let event = try JSONDecoder.corvid.decode(SequencedEvent.self, from: Data(payload.utf8))
                            guard event.seq > lastSeq else { continue }
                            lastSeq = event.seq
                            failures = 0
                            continuation.yield(event)
                            if event.event == .done {
                                continuation.finish()
                                return
                            }
                        }
                    } catch let error as CorvidAPIError {
                        continuation.finish(throwing: error)
                        return
                    } catch {
                        if Task.isCancelled { break }
                        failures += 1
                        if failures > 8 {
                            continuation.finish(throwing: unreachableIfOffline(error))
                            return
                        }
                    }
                    try? await Task.sleep(for: .milliseconds(min(250 * (1 << failures), 4000)))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func request(_ method: String, _ path: String, query: [URLQueryItem] = []) -> URLRequest {
        var components = URLComponents(url: connection.baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query }
        var req = URLRequest(url: components.url!)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token = connection.token, !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return req
    }

    private func get<T: Decodable>(_ path: String) async throws -> T {
        try await decode(send(request("GET", path)))
    }

    private func send(_ request: URLRequest) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw unreachableIfOffline(error)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw CorvidAPIError.badStatus(status, String(decoding: data, as: UTF8.self))
        }
        return data
    }

    private func unreachableIfOffline(_ error: Error) -> Error {
        let offlineCodes: Set<URLError.Code> = [
            .cannotConnectToHost, .cannotFindHost, .notConnectedToInternet, .timedOut, .networkConnectionLost, .dnsLookupFailed,
        ]
        guard let urlError = error as? URLError, offlineCodes.contains(urlError.code) else { return error }
        return CorvidAPIError.unreachable(connection.baseURL)
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        try JSONDecoder.corvid.decode(T.self, from: data)
    }
}
