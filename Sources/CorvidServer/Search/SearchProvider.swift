import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct SearchResult: Equatable {
    let title: String
    let url: String
    let snippet: String
}

/// A hosted web search API. Each one takes the user's own key; Corvid ships none.
///
/// To add a service: write a type that builds its request and parses its response, then list it in
/// `SearchProviders.all`. Settings, key storage and the `web_search` tool pick it up from there.
protocol SearchProvider: Sendable {
    /// Stable id used in routes and key file names, e.g. "brave".
    var id: String { get }
    var name: String { get }
    /// Where to get a key.
    var signupURL: URL { get }
    /// Environment variable that can supply the key at launch, e.g. "BRAVE_API_KEY".
    var environmentKey: String { get }

    func request(query: String, count: Int, key: String) throws -> URLRequest
    func results(from data: Data) throws -> [SearchResult]
}

extension SearchProvider {
    func search(_ query: String, count: Int, key: String) async throws -> [SearchResult] {
        let (data, response) = try await URLSession.shared.data(for: request(query: query, count: count, key: key))
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            switch http.statusCode {
            case 401, 403: throw SearchError.rejectedKey(provider: name, status: http.statusCode)
            case 402, 429: throw SearchError.quotaReached(provider: name)
            default: throw SearchError.httpStatus(provider: name, status: http.statusCode)
            }
        }
        var seen = Set<String>()
        return try results(from: data)
            .filter { $0.url.hasPrefix("http") && seen.insert($0.url).inserted }
            .prefix(count)
            .map { $0 }
    }
}

enum SearchError: LocalizedError, Equatable {
    case emptyQuery
    case notConfigured
    case rejectedKey(provider: String, status: Int)
    case quotaReached(provider: String)
    case httpStatus(provider: String, status: Int)

    var errorDescription: String? {
        switch self {
        case .emptyQuery:
            return "The search query was empty."
        case .notConfigured:
            return "Web search isn't set up. Ask the user to add a search provider's API key in Corvid's Settings, under Web Search."
        case .rejectedKey(let provider, let status):
            return "\(provider) rejected the API key (HTTP \(status)). The user can check it in Settings, under Web Search."
        case .quotaReached(let provider):
            return "\(provider)'s rate limit or plan quota was reached. Try again later."
        case .httpStatus(let provider, let status):
            return "\(provider) responded with HTTP \(status)."
        }
    }
}

enum SearchProviders {
    static let all: [any SearchProvider] = [
        BraveSearch(), TavilySearch(), ExaSearch(), SerperSearch(), KagiSearch(),
    ]

    static func provider(_ id: String) -> (any SearchProvider)? {
        all.first { $0.id == id }
    }
}

// MARK: - Helpers

private func jsonRequest(_ url: URL, body: [String: Any], headers: [String: String]) throws -> URLRequest {
    var request = URLRequest(url: url, timeoutInterval: 20)
    request.httpMethod = "POST"
    request.httpBody = try JSONSerialization.data(withJSONObject: body)
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
    return request
}

private func getRequest(_ base: URL, query: [String: String], headers: [String: String]) -> URLRequest {
    var components = URLComponents(url: base, resolvingAgainstBaseURL: false)!
    components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
    var request = URLRequest(url: components.url!, timeoutInterval: 20)
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
    return request
}

/// Titles and snippets from these APIs can carry `<strong>` marks, entities and long page text.
private func result(title: String?, url: String?, snippet: String?) -> SearchResult? {
    guard let url, !url.isEmpty else { return nil }
    let cleanTitle = FetchURLTool.readableText(fromHTML: title ?? "")
    var cleanSnippet = FetchURLTool.readableText(fromHTML: snippet ?? "")
        .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    if cleanSnippet.count > 400 { cleanSnippet = String(cleanSnippet.prefix(400)) + "…" }
    return SearchResult(title: cleanTitle.isEmpty ? url : cleanTitle, url: url, snippet: cleanSnippet)
}

// MARK: - Providers

/// https://api-dashboard.search.brave.com/app/documentation/web-search/get-started
struct BraveSearch: SearchProvider {
    let id = "brave"
    let name = "Brave Search"
    let signupURL = URL(string: "https://api-dashboard.search.brave.com/")!
    let environmentKey = "BRAVE_API_KEY"

    func request(query: String, count: Int, key: String) throws -> URLRequest {
        getRequest(URL(string: "https://api.search.brave.com/res/v1/web/search")!,
                   query: ["q": query, "count": String(min(count, 20))],
                   headers: ["X-Subscription-Token": key])
    }

    private struct Response: Decodable {
        struct Web: Decodable { let results: [Item]? }
        struct Item: Decodable { let title: String?; let url: String?; let description: String? }
        let web: Web?
    }

    func results(from data: Data) throws -> [SearchResult] {
        try JSONDecoder().decode(Response.self, from: data).web?.results?
            .compactMap { result(title: $0.title, url: $0.url, snippet: $0.description) } ?? []
    }
}

/// https://docs.tavily.com/documentation/api-reference/endpoint/search
struct TavilySearch: SearchProvider {
    let id = "tavily"
    let name = "Tavily"
    let signupURL = URL(string: "https://app.tavily.com/")!
    let environmentKey = "TAVILY_API_KEY"

    func request(query: String, count: Int, key: String) throws -> URLRequest {
        try jsonRequest(URL(string: "https://api.tavily.com/search")!,
                        body: ["query": query, "max_results": count],
                        headers: ["Authorization": "Bearer \(key)"])
    }

    private struct Response: Decodable {
        struct Item: Decodable { let title: String?; let url: String?; let content: String? }
        let results: [Item]?
    }

    func results(from data: Data) throws -> [SearchResult] {
        try JSONDecoder().decode(Response.self, from: data).results?
            .compactMap { result(title: $0.title, url: $0.url, snippet: $0.content) } ?? []
    }
}

/// https://docs.exa.ai/reference/search
struct ExaSearch: SearchProvider {
    let id = "exa"
    let name = "Exa"
    let signupURL = URL(string: "https://dashboard.exa.ai/")!
    let environmentKey = "EXA_API_KEY"

    func request(query: String, count: Int, key: String) throws -> URLRequest {
        try jsonRequest(URL(string: "https://api.exa.ai/search")!,
                        body: ["query": query, "numResults": count, "contents": ["text": ["maxCharacters": 400]]],
                        headers: ["x-api-key": key])
    }

    private struct Response: Decodable {
        struct Item: Decodable { let title: String?; let url: String?; let text: String? }
        let results: [Item]?
    }

    func results(from data: Data) throws -> [SearchResult] {
        try JSONDecoder().decode(Response.self, from: data).results?
            .compactMap { result(title: $0.title, url: $0.url, snippet: $0.text) } ?? []
    }
}

/// Google results through https://serper.dev
struct SerperSearch: SearchProvider {
    let id = "serper"
    let name = "Serper (Google)"
    let signupURL = URL(string: "https://serper.dev/")!
    let environmentKey = "SERPER_API_KEY"

    func request(query: String, count: Int, key: String) throws -> URLRequest {
        try jsonRequest(URL(string: "https://google.serper.dev/search")!,
                        body: ["q": query, "num": count],
                        headers: ["X-API-KEY": key])
    }

    private struct Response: Decodable {
        struct Item: Decodable { let title: String?; let link: String?; let snippet: String? }
        let organic: [Item]?
    }

    func results(from data: Data) throws -> [SearchResult] {
        try JSONDecoder().decode(Response.self, from: data).organic?
            .compactMap { result(title: $0.title, url: $0.link, snippet: $0.snippet) } ?? []
    }
}

/// https://help.kagi.com/kagi/api/search.html
struct KagiSearch: SearchProvider {
    let id = "kagi"
    let name = "Kagi"
    let signupURL = URL(string: "https://kagi.com/settings?p=api")!
    let environmentKey = "KAGI_API_KEY"

    func request(query: String, count: Int, key: String) throws -> URLRequest {
        getRequest(URL(string: "https://kagi.com/api/v0/search")!,
                   query: ["q": query, "limit": String(count)],
                   headers: ["Authorization": "Bot \(key)"])
    }

    private struct Response: Decodable {
        // t == 0 is a search result; other types are related searches and the like.
        struct Item: Decodable { let t: Int; let title: String?; let url: String?; let snippet: String? }
        let data: [Item]?
    }

    func results(from data: Data) throws -> [SearchResult] {
        try JSONDecoder().decode(Response.self, from: data).data?
            .filter { $0.t == 0 }
            .compactMap { result(title: $0.title, url: $0.url, snippet: $0.snippet) } ?? []
    }
}
