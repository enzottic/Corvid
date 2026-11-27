import Foundation
import CorvidShared

/// Gathers what one turn found on the web and picks the pages worth listing under the reply.
struct SourceCollector {
    static let maxSources = 8
    /// Shown when the reply doesn't point at any page in particular.
    static let fallbackCount = 3

    private var searchResults: [SearchResult] = []
    private var readURLs: [String] = []

    var isEmpty: Bool { searchResults.isEmpty && readURLs.isEmpty }

    mutating func add(toolName: String, url: String?, output: String) {
        switch toolName {
        case "web_search":
            searchResults += WebSearchTool.results(fromToolOutput: output)
        case "fetch_url":
            if let url, !Self.isSearchPage(url), !readURLs.contains(url) { readURLs.append(url) }
        default:
            break
        }
    }

    /// Pages the agent opened, then search results the reply names by link or site,
    /// else the top few results of its searches.
    func sources(forReply reply: String) -> [WebSource] {
        var picked: [WebSource] = []
        var seen = Set<String>()
        func add(_ source: WebSource) {
            guard picked.count < Self.maxSources, seen.insert(Self.key(source.url)).inserted else { return }
            picked.append(source)
        }

        for url in readURLs {
            let match = searchResults.first { Self.key($0.url) == Self.key(url) }
            add(WebSource(url: url, title: match?.title ?? Self.host(of: url) ?? url, snippet: match?.snippet ?? "", wasRead: true))
        }
        let lowered = reply.lowercased()
        for result in searchResults where Self.isMentioned(result.url, in: lowered) {
            add(WebSource(url: result.url, title: result.title, snippet: result.snippet))
        }
        if picked.isEmpty {
            for result in searchResults.prefix(Self.fallbackCount) {
                add(WebSource(url: result.url, title: result.title, snippet: result.snippet))
            }
        }
        return picked
    }

    /// A results page the agent opened to hunt for links (Bing, DuckDuckGo, a store's search) isn't a source.
    static func isSearchPage(_ url: String) -> Bool {
        guard let components = URLComponents(string: url), let host = host(of: url) else { return false }
        let searchEngines = ["bing.com", "duckduckgo.com", "html.duckduckgo.com", "google.com", "search.yahoo.com", "search.brave.com"]
        if searchEngines.contains(host) { return true }
        let path = components.path.lowercased()
        let queryNames = Set(components.queryItems?.map { $0.name.lowercased() } ?? [])
        return (path == "/s" || path.hasPrefix("/search")) && !queryNames.isDisjoint(with: ["q", "k", "query"])
    }

    private static func isMentioned(_ url: String, in loweredReply: String) -> Bool {
        if loweredReply.contains(key(url)) { return true }
        guard let host = host(of: url) else { return false }
        return loweredReply.contains(host)
    }

    /// The URL without scheme, `www.` or trailing slash, so near-duplicates compare equal.
    static func key(_ url: String) -> String {
        var key = url.lowercased()
        for prefix in ["https://", "http://", "www."] where key.hasPrefix(prefix) {
            key.removeFirst(prefix.count)
        }
        while key.hasSuffix("/") { key.removeLast() }
        return key
    }

    static func host(of url: String) -> String? {
        guard let host = URL(string: url)?.host()?.lowercased() else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}
