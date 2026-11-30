// The app's client. It streams with Apple's URLSession API, so it only builds on Apple platforms;
// on Linux the package builds just the server.
#if canImport(Darwin)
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

/// What the event stream of a run reports: its events, and when the connection to them drops and comes back.
public enum RunStreamUpdate: Sendable, Equatable {
    case event(SequencedEvent)
    /// The connection dropped; it's trying to get it back. Events resume from where they stopped.
    case reconnecting
    case connected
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

    /// Saves an API key for a hosted provider on the server. The key is never sent back.
    public func setProviderKey(_ key: String, for providerID: String) async throws {
        var req = request("PUT", "api/providers/\(providerID)/key")
        req.httpBody = try JSONEncoder.corvid.encode(SetProviderKeyRequest(apiKey: key))
        _ = try await send(req)
    }

    public func removeProviderKey(for providerID: String) async throws {
        _ = try await send(request("DELETE", "api/providers/\(providerID)/key"))
    }

    public func searchSettings() async throws -> SearchSettingsInfo {
        try await get("api/search")
    }

    /// Saves the user's key for a web search provider on the server. The key is never sent back.
    public func setSearchKey(_ key: String, for providerID: String) async throws -> SearchSettingsInfo {
        var req = request("PUT", "api/search/providers/\(providerID)/key")
        req.httpBody = try JSONEncoder.corvid.encode(SetProviderKeyRequest(apiKey: key))
        return try await decode(send(req))
    }

    public func removeSearchKey(for providerID: String) async throws -> SearchSettingsInfo {
        try await decode(send(request("DELETE", "api/search/providers/\(providerID)/key")))
    }

    /// Picks which provider `web_search` uses. It must already have a key.
    public func chooseSearchProvider(_ providerID: String) async throws -> SearchSettingsInfo {
        var req = request("PUT", "api/search/active")
        req.httpBody = try JSONEncoder.corvid.encode(ChooseSearchProviderRequest(providerID: providerID))
        return try await decode(send(req))
    }

    /// Connected apps, and the catalog of apps not added yet.
    public func connectors() async throws -> ConnectorList {
        try await get("api/connectors")
    }

    public func addConnector(_ body: AddConnectorRequest) async throws -> ConnectorInfo {
        var req = request("POST", "api/connectors")
        req.httpBody = try JSONEncoder.corvid.encode(body)
        return try await decode(send(req))
    }

    public func removeConnector(_ id: String) async throws {
        _ = try await send(request("DELETE", "api/connectors/\(id)"))
    }

    /// The page to sign in to an app on. It ends at `ConnectorSignIn.redirectURI`; pass that URL to `finishConnectorSignIn`.
    public func startConnectorSignIn(_ id: String, redirectURI: String = ConnectorSignIn.redirectURI) async throws -> URL {
        var req = request("POST", "api/connectors/\(id)/sign-in")
        req.httpBody = try JSONEncoder.corvid.encode(StartConnectorSignInRequest(redirectURI: redirectURI))
        let response: StartConnectorSignInResponse = try await decode(send(req))
        return response.authorizationURL
    }

    public func finishConnectorSignIn(callbackURL: URL) async throws -> ConnectorInfo {
        var req = request("POST", "api/connectors/sign-in/finish")
        req.httpBody = try JSONEncoder.corvid.encode(FinishConnectorSignInRequest(callbackURL: callbackURL))
        return try await decode(send(req))
    }

    public func listPersonas() async throws -> [Persona] {
        try await get("api/personas")
    }

    public func createPersona(_ body: CreatePersonaRequest) async throws -> Persona {
        var req = request("POST", "api/personas")
        req.httpBody = try JSONEncoder.corvid.encode(body)
        return try await decode(send(req))
    }

    public func persona(_ id: UUID) async throws -> PersonaDetail {
        try await get("api/personas/\(id.uuidString)")
    }

    public func updatePersona(_ id: UUID, _ changes: UpdatePersonaRequest) async throws -> Persona {
        var req = request("PATCH", "api/personas/\(id.uuidString)")
        req.httpBody = try JSONEncoder.corvid.encode(changes)
        return try await decode(send(req))
    }

    public func clearConversation(of id: UUID) async throws -> Persona {
        try await decode(send(request("DELETE", "api/personas/\(id.uuidString)/messages")))
    }

    public func deletePersona(_ id: UUID) async throws {
        _ = try await send(request("DELETE", "api/personas/\(id.uuidString)"))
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

    /// Reminders and scheduled tasks, for one persona or all of them.
    public func schedules(persona: UUID? = nil) async throws -> [ScheduledItem] {
        let query = persona.map { [URLQueryItem(name: "persona", value: $0.uuidString)] } ?? []
        return try await decode(send(request("GET", "api/schedules", query: query)))
    }

    public func updateSchedule(_ id: UUID, _ changes: UpdateScheduleRequest) async throws -> ScheduledItem {
        var req = request("PATCH", "api/schedules/\(id.uuidString)")
        req.httpBody = try JSONEncoder.corvid.encode(changes)
        return try await decode(send(req))
    }

    public func deleteSchedule(_ id: UUID) async throws {
        _ = try await send(request("DELETE", "api/schedules/\(id.uuidString)"))
    }

    /// Tells the server where to send push notifications for this device.
    public func registerDevice(_ body: RegisterDeviceRequest) async throws {
        var req = request("POST", "api/devices")
        req.httpBody = try JSONEncoder.corvid.encode(body)
        _ = try await send(req)
    }

    public func notificationStatus() async throws -> NotificationStatus {
        try await get("api/notifications")
    }

    /// Sends a test push to every registered device. Returns how many accepted it.
    public func sendTestNotification() async throws -> Int {
        struct Result: Decodable { let delivered: Int }
        let result: Result = try await decode(send(request("POST", "api/notifications/test")))
        return result.delivered
    }

    public func sendMessage(_ text: String, images: [ImageUpload] = [], to personaID: UUID) async throws -> UUID {
        var req = request("POST", "api/personas/\(personaID.uuidString)/messages")
        req.httpBody = try JSONEncoder.corvid.encode(SendMessageRequest(
            text: text, images: images.isEmpty ? nil : images, timeZone: TimeZone.current.identifier
        ))
        let response: StartRunResponse = try await decode(send(req))
        return response.runID
    }

    /// The bytes of an image attached to a message, by its `DisplayItem.images` ref.
    public func image(_ ref: String, of personaID: UUID) async throws -> Data {
        try await send(request("GET", "api/personas/\(personaID.uuidString)/images/\(ref)"))
    }

    public func respondToApproval(_ approvalID: UUID, in runID: UUID, approved: Bool) async throws {
        var req = request("POST", "api/runs/\(runID.uuidString)/approvals/\(approvalID.uuidString)")
        req.httpBody = try JSONEncoder.corvid.encode(ApprovalDecision(approved: approved))
        _ = try await send(req)
    }

    public func cancelRun(_ runID: UUID) async throws {
        _ = try await send(request("POST", "api/runs/\(runID.uuidString)/cancel"))
    }

    /// How long the event stream may go without a byte before it counts as dead. The server sends a heartbeat
    /// every 15 seconds, so this is a few missed ones.
    static let eventIdleTimeout: TimeInterval = 45

    /// A run's events, from after `after` to `.done`. Reconnects and picks up where it left off whenever the
    /// connection drops, for as long as the network is down, and says so with `.reconnecting`. It only stops
    /// early for errors a retry can't fix, like the run being gone or the token being rejected.
    public func events(runID: UUID, after: Int = 0) -> AsyncThrowingStream<RunStreamUpdate, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var lastSeq = after
                var failures = 0
                /// Failures a reconnect can't be expected to fix, such as a garbled event.
                var otherFailures = 0
                var reconnecting = false
                while !Task.isCancelled {
                    do {
                        var req = request("GET", "api/runs/\(runID.uuidString)/events", query: [URLQueryItem(name: "after", value: String(lastSeq))])
                        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                        req.timeoutInterval = Self.eventIdleTimeout
                        let (bytes, response) = try await session.bytes(for: req)
                        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                        if status == 404 { throw CorvidAPIError.runGone }
                        guard (200..<300).contains(status) else { throw CorvidAPIError.badStatus(status, "") }
                        failures = 0
                        if reconnecting {
                            reconnecting = false
                            continuation.yield(.connected)
                        }

                        for try await line in bytes.lines {
                            guard line.hasPrefix("data:") else { continue }
                            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                            let event = try JSONDecoder.corvid.decode(SequencedEvent.self, from: Data(payload.utf8))
                            guard event.seq > lastSeq else { continue }
                            lastSeq = event.seq
                            otherFailures = 0
                            continuation.yield(.event(event))
                            if event.event == .done {
                                continuation.finish()
                                return
                            }
                        }
                    } catch let error as CorvidAPIError {
                        continuation.finish(throwing: error)
                        return
                    } catch {
                        if Task.isCancelled || error.isURLCancellation { break }
                        if !(error is URLError) {
                            otherFailures += 1
                            if otherFailures > 8 {
                                continuation.finish(throwing: error)
                                return
                            }
                        }
                        failures += 1
                    }
                    // The stream ended or failed before `.done`, so the run is still going: reconnect.
                    if !reconnecting {
                        reconnecting = true
                        continuation.yield(.reconnecting)
                    }
                    try? await Task.sleep(for: .milliseconds(min(250 * (1 << min(failures, 5)), 5000)))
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

private extension Error {
    var isURLCancellation: Bool { (self as? URLError)?.code == .cancelled }
}
#endif
