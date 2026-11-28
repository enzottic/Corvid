import Foundation
import SwiftAgentCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct SearchResult: Equatable {
    let title: String
    let url: String
    let snippet: String
}

enum WebSearchError: LocalizedError {
    case emptyQuery
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .emptyQuery: return "The search query was empty."
        case .httpStatus(let code): return "The search service responded with HTTP \(code)."
        }
    }
}

struct WebSearchTool: AgentTool {
    let name = "web_search"
    let description = "Search the web and return the top results with titles, URLs and snippets. Use fetch_url to read a result in full."
    let safetyLevel: ToolSafetyLevel = .safe
    let inputSchema: JSONObject = [
        "type": .string("object"),
        "properties": .object([
            "query": .object([
                "type": .string("string"),
                "description": .string("What to search for."),
            ])
        ]),
        "required": .array([.string("query")]),
    ]

    var maxResults = 6
    private static let endpoint = URL(string: "https://html.duckduckgo.com/html/")!

    func execute(input: JSONObject) async throws -> String {
        let query = (input["query"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { throw WebSearchError.emptyQuery }

        var form = URLComponents()
        form.queryItems = [URLQueryItem(name: "q", value: query)]
        var request = URLRequest(url: Self.endpoint, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.httpBody = Data((form.percentEncodedQuery ?? "").utf8)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 15_0) AppleWebKit/605.1.15 (KHTML, like Gecko)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw WebSearchError.httpStatus(http.statusCode)
        }

        let results = Self.results(fromHTML: String(decoding: data, as: UTF8.self)).prefix(maxResults)
        guard !results.isEmpty else { return "No results found for \"\(query)\"." }
        return Self.format(Array(results))
    }

    /// The text the model sees. `results(fromToolOutput:)` reads it back, so change both together.
    static func format(_ results: [SearchResult]) -> String {
        results.enumerated().map { index, result in
            "\(index + 1). \(result.title)\n\(result.url)\n\(result.snippet)"
        }.joined(separator: "\n\n")
    }

    /// Reads back what `format` wrote, e.g. from a saved tool result.
    static func results(fromToolOutput output: String) -> [SearchResult] {
        // Walk lines rather than splitting on blank lines: an empty snippet leaves extra newlines.
        let lines = output.components(separatedBy: "\n")
        var results: [SearchResult] = []
        var index = 0
        while index + 1 < lines.count {
            guard let numbered = lines[index].range(of: #"^\d+\. "#, options: .regularExpression),
                  lines[index + 1].hasPrefix("http")
            else {
                index += 1
                continue
            }
            var snippet: [String] = []
            var next = index + 2
            while next < lines.count, !lines[next].isEmpty {
                snippet.append(lines[next])
                next += 1
            }
            results.append(SearchResult(
                title: String(lines[index][numbered.upperBound...]),
                url: lines[index + 1],
                snippet: snippet.joined(separator: "\n")
            ))
            index = next
        }
        return results
    }

    func humanReadableSummary(for input: JSONObject) -> String {
        "Search the web for \(input["query"]?.stringValue ?? "something")"
    }

    static func results(fromHTML html: String) -> [SearchResult] {
        var results: [SearchResult] = []
        for chunk in html.components(separatedBy: "class=\"result__a\"").dropFirst() {
            guard let href = firstCapture(#"href="([^"]+)""#, in: chunk),
                  let url = destination(of: href),
                  !results.contains(where: { $0.url == url }),
                  let titleHTML = firstCapture(#"^[^>]*>(.*?)</a>"#, in: chunk)
            else { continue }
            let snippetHTML = firstCapture(#"class="result__snippet"[^>]*>(.*?)</a>"#, in: chunk) ?? ""
            results.append(SearchResult(
                title: FetchURLTool.readableText(fromHTML: titleHTML),
                url: url,
                snippet: FetchURLTool.readableText(fromHTML: snippetHTML)
            ))
        }
        return results
    }

    private static func destination(of href: String) -> String? {
        let href = href.replacingOccurrences(of: "&amp;", with: "&")
        if href.contains("duckduckgo.com/y.js") { return nil }
        if href.contains("uddg="), let components = URLComponents(string: href.hasPrefix("//") ? "https:" + href : href) {
            return components.queryItems?.first { $0.name == "uddg" }?.value
        }
        return href.hasPrefix("http") ? href : nil
    }

    private static func firstCapture(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[range])
    }
}
