import Foundation
import SwiftAgentCore

/// Searches with whichever provider is active in `SearchSettings`, using the user's own key.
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

    let settings: SearchSettings
    var maxResults = 6

    func execute(input: JSONObject) async throws -> String {
        let query = (input["query"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { throw SearchError.emptyQuery }
        guard let (provider, key) = await settings.activeProvider() else { throw SearchError.notConfigured }

        let results = try await provider.search(query, count: maxResults, key: key)
        guard !results.isEmpty else { return "No results found for \"\(query)\"." }
        return Self.format(results)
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
}
