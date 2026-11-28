import Foundation
import SwiftAgentCore
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Where an MCP server's sign-in happens, from its OAuth metadata.
struct OAuthServerInfo: Codable, Sendable, Equatable {
    var issuer: String?
    var authorizationEndpoint: URL
    var tokenEndpoint: URL
    var registrationEndpoint: URL?
    /// The MCP server's resource identifier, sent with token requests (RFC 8707).
    var resource: String
    var scope: String?
}

/// Corvid's registration with a sign-in server.
struct OAuthClient: Codable, Sendable, Equatable {
    var clientID: String
    var clientSecret: String?
    var redirectURI: String
    /// Made by the user (in the app, or once for the whole server), not registered by Corvid itself: for sign-in
    /// servers like Google's that don't allow that. Sign-in then returns through the server's own page.
    var isUserProvided: Bool

    init(clientID: String, clientSecret: String?, redirectURI: String, isUserProvided: Bool = false) {
        self.clientID = clientID
        self.clientSecret = clientSecret
        self.redirectURI = redirectURI
        self.isUserProvided = isUserProvided
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        clientID = try container.decode(String.self, forKey: .clientID)
        clientSecret = try container.decodeIfPresent(String.self, forKey: .clientSecret)
        redirectURI = try container.decode(String.self, forKey: .redirectURI)
        // Saved before users could bring their own clients.
        isUserProvided = try container.decodeIfPresent(Bool.self, forKey: .isUserProvided) ?? false
    }
}

struct OAuthTokens: Codable, Sendable, Equatable {
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date?

    /// True a minute before it runs out, so a call doesn't start with a token that dies mid-flight.
    func isExpired(now: Date = Date()) -> Bool {
        guard let expiresAt else { return false }
        return expiresAt.timeIntervalSince(now) < 60
    }
}

enum OAuthError: LocalizedError {
    case noMetadata(URL)
    case noRegistration
    case tokenRequestFailed(Int, String)
    case badTokenResponse
    case mismatchedResource(String)

    var errorDescription: String? {
        switch self {
        case .noMetadata(let url): return "Couldn't find how to sign in to \(url.host() ?? url.absoluteString)."
        case .noRegistration: return "This app's sign-in server doesn't let Corvid register itself. Remove it and add it again with your own OAuth client ID and secret."
        case .tokenRequestFailed(_, let body): return "Sign-in failed: \(Self.oauthMessage(body) ?? "the server turned the request down.")"
        case .badTokenResponse: return "Sign-in failed: the server's reply had no access token."
        case .mismatchedResource(let resource): return "Sign-in stopped: the server's sign-in details are for a different server (\(resource))."
        }
    }

    private static func oauthMessage(_ body: String) -> String? {
        guard let object = try? JSONDecoder().decode(JSONValue.self, from: Data(body.utf8)).objectValue else { return nil }
        return object["error_description"]?.stringValue ?? object["error"]?.stringValue
    }
}

/// OAuth 2.1 as the MCP spec uses it: discovery from the server's metadata, dynamic client registration,
/// the authorization code flow with PKCE, and refresh tokens.
enum OAuth {
    /// The fields of a URL query, decoded the way browsers send them: `+` is a space, then percent-escapes.
    /// Malformed escapes are kept as they are rather than dropped.
    static func parseQuery(_ query: String) -> [URLQueryItem] {
        query.split(separator: "&").map { pair in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            func decode(_ raw: Substring) -> String {
                let spaced = raw.replacingOccurrences(of: "+", with: " ")
                return spaced.removingPercentEncoding ?? spaced
            }
            return URLQueryItem(name: decode(parts[0]), value: parts.count > 1 ? decode(parts[1]) : "")
        }
    }

    /// The `resource_metadata` and `scope` parameters of a `WWW-Authenticate: Bearer …` header.
    static func parseChallenge(_ header: String?) -> (resourceMetadata: URL?, scope: String?) {
        guard let header else { return (nil, nil) }
        func parameter(_ name: String) -> String? {
            guard let range = header.range(of: "\(name)=\"([^\"]*)\"", options: .regularExpression) else { return nil }
            return String(header[range].dropFirst(name.count + 2).dropLast())
        }
        return (parameter("resource_metadata").flatMap(URL.init(string:)), parameter("scope"))
    }

    /// Well-known URLs to try in order, for a path-aware `suffix` such as `oauth-protected-resource`.
    static func wellKnownURLs(_ suffix: String, for url: URL) -> [URL] {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return [] }
        let path = components.path == "/" ? "" : components.path
        components.query = nil
        components.fragment = nil
        var urls: [URL] = []
        for candidate in [path.isEmpty ? nil : "/.well-known/\(suffix)\(path)", "/.well-known/\(suffix)"].compactMap({ $0 }) {
            components.path = candidate
            if let url = components.url { urls.append(url) }
        }
        return urls
    }

    /// Finds the sign-in server for the MCP server at `mcpURL`. `challenge` is what its 401 said, if anything.
    static func discover(mcpURL: URL, challenge: (resourceMetadata: URL?, scope: String?) = (nil, nil),
                         session: URLSession = .shared) async throws -> OAuthServerInfo {
        var resource = mcpURL.absoluteString
        var authServer = origin(of: mcpURL)
        var scope = challenge.scope
        let resourceCandidates = (challenge.resourceMetadata.map { [$0] } ?? []) + wellKnownURLs("oauth-protected-resource", for: mcpURL)
        for url in resourceCandidates {
            guard let metadata = try? await fetchJSON(url, session: session) else { continue }
            if let value = metadata["resource"]?.stringValue {
                // Tokens are asked for this resource, so it has to be the MCP server itself.
                guard isResource(value, for: mcpURL) else { throw OAuthError.mismatchedResource(value) }
                resource = value
            }
            if let first = metadata["authorization_servers"]?.arrayValue?.first?.stringValue, let url = URL(string: first) {
                authServer = url
            }
            break
        }

        let serverCandidates = wellKnownURLs("oauth-authorization-server", for: authServer) + wellKnownURLs("openid-configuration", for: authServer)
        for url in serverCandidates {
            guard let metadata = try? await fetchJSON(url, session: session),
                  let authorize = metadata["authorization_endpoint"]?.stringValue.flatMap(URL.init(string:)),
                  let token = metadata["token_endpoint"]?.stringValue.flatMap(URL.init(string:)) else { continue }
            return OAuthServerInfo(
                issuer: metadata["issuer"]?.stringValue,
                authorizationEndpoint: authorize,
                tokenEndpoint: token,
                registrationEndpoint: metadata["registration_endpoint"]?.stringValue.flatMap(URL.init(string:)),
                resource: resource,
                scope: scope
            )
        }
        throw OAuthError.noMetadata(mcpURL)
    }

    /// Registers Corvid as a public client (PKCE, no secret) that returns to `redirectURI`.
    static func register(with server: OAuthServerInfo, redirectURI: String, session: URLSession = .shared) async throws -> OAuthClient {
        guard let endpoint = server.registrationEndpoint else { throw OAuthError.noRegistration }
        var request = URLRequest(url: endpoint, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var body: JSONObject = [
            "client_name": .string("Corvid"),
            "redirect_uris": .array([.string(redirectURI)]),
            "grant_types": .array([.string("authorization_code"), .string("refresh_token")]),
            "response_types": .array([.string("code")]),
            "token_endpoint_auth_method": .string("none"),
        ]
        if let scope = server.scope { body["scope"] = .string(scope) }
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw OAuthError.tokenRequestFailed(status, String(decoding: data, as: UTF8.self))
        }
        guard let object = try? JSONDecoder().decode(JSONValue.self, from: data).objectValue,
              let clientID = object["client_id"]?.stringValue else { throw OAuthError.noRegistration }
        return OAuthClient(clientID: clientID, clientSecret: object["client_secret"]?.stringValue, redirectURI: redirectURI)
    }

    /// A PKCE verifier and its S256 challenge.
    static func makePKCE() -> (verifier: String, challenge: String) {
        let verifier = randomURLSafe(bytes: 32)
        return (verifier, challenge(for: verifier))
    }

    static func challenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    static func randomURLSafe(bytes count: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        return base64URL(Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) }))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func authorizationURL(server: OAuthServerInfo, client: OAuthClient, state: String, challenge: String,
                                 extraParameters: [String: String] = [:]) -> URL {
        var components = URLComponents(url: server.authorizationEndpoint, resolvingAgainstBaseURL: false)!
        var items = components.queryItems ?? []
        items += [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: client.clientID),
            URLQueryItem(name: "redirect_uri", value: client.redirectURI),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "resource", value: server.resource),
        ]
        if let scope = server.scope { items.append(URLQueryItem(name: "scope", value: scope)) }
        items += extraParameters.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        components.queryItems = items
        return components.url!
    }

    static func exchange(code: String, verifier: String, server: OAuthServerInfo, client: OAuthClient,
                         session: URLSession = .shared) async throws -> OAuthTokens {
        try await tokenRequest(server: server, client: client, session: session, fields: [
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": client.redirectURI,
            "code_verifier": verifier,
        ], previousRefreshToken: nil)
    }

    static func refresh(_ refreshToken: String, server: OAuthServerInfo, client: OAuthClient,
                        session: URLSession = .shared) async throws -> OAuthTokens {
        try await tokenRequest(server: server, client: client, session: session, fields: [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
        ], previousRefreshToken: refreshToken)
    }

    private static func tokenRequest(server: OAuthServerInfo, client: OAuthClient, session: URLSession,
                                     fields: [String: String], previousRefreshToken: String?) async throws -> OAuthTokens {
        var fields = fields
        fields["client_id"] = client.clientID
        fields["resource"] = server.resource
        if let secret = client.clientSecret { fields["client_secret"] = secret }

        var request = URLRequest(url: server.tokenEndpoint, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Data(formEncode(fields).utf8)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw OAuthError.tokenRequestFailed(status, String(decoding: data.prefix(2_000), as: UTF8.self))
        }
        guard let object = try? JSONDecoder().decode(JSONValue.self, from: data).objectValue,
              let access = object["access_token"]?.stringValue else { throw OAuthError.badTokenResponse }
        return OAuthTokens(
            accessToken: access,
            // A refresh may not hand out a new refresh token; the old one stays good then.
            refreshToken: object["refresh_token"]?.stringValue ?? previousRefreshToken,
            expiresAt: object["expires_in"]?.doubleValue.map { Date().addingTimeInterval($0) }
        )
    }

    static func formEncode(_ fields: [String: String]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return fields.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.value)" }
            .joined(separator: "&")
    }

    /// Whether `resource` names the MCP server at `mcpURL`: the same origin, and a path that `mcpURL`'s starts with.
    static func isResource(_ resource: String, for mcpURL: URL) -> Bool {
        guard let url = URL(string: resource),
              url.scheme?.lowercased() == mcpURL.scheme?.lowercased(),
              url.host()?.lowercased() == mcpURL.host()?.lowercased(),
              url.port == mcpURL.port else { return false }
        let path = url.path.hasSuffix("/") ? String(url.path.dropLast()) : url.path
        return path.isEmpty || mcpURL.path == path || mcpURL.path.hasPrefix(path + "/")
    }

    private static func origin(of url: URL) -> URL {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        components.path = ""
        components.query = nil
        components.fragment = nil
        return components.url!
    }

    private static func fetchJSON(_ url: URL, session: URLSession) async throws -> JSONObject? {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
        return try JSONDecoder().decode(JSONValue.self, from: data).objectValue
    }
}
