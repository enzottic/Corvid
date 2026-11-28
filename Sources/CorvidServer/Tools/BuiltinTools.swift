import Foundation
import SwiftAgentCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct CurrentTimeTool: AgentTool {
    let name = "current_time"
    let description = "Get the current date and time, optionally in a given IANA time zone (e.g. \"America/New_York\")."
    let safetyLevel: ToolSafetyLevel = .safe
    let inputSchema: JSONObject = [
        "type": .string("object"),
        "properties": .object([
            "time_zone": .object([
                "type": .string("string"),
                "description": .string("IANA time zone identifier. Defaults to the server's zone."),
            ])
        ]),
    ]

    func execute(input: JSONObject) async throws -> String {
        let zone = input["time_zone"]?.stringValue.flatMap(TimeZone.init(identifier:)) ?? .current
        let formatter = DateFormatter()
        formatter.timeZone = zone
        formatter.dateFormat = "EEEE, MMMM d, yyyy 'at' h:mm a zzz"
        return formatter.string(from: Date())
    }

    func humanReadableSummary(for input: JSONObject) -> String {
        "Check the current time"
    }
}

enum FetchURLError: LocalizedError {
    case invalidURL(String)
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .invalidURL(let url): return "Not a valid http(s) URL: \(url)"
        case .httpStatus(let code): return "The server responded with HTTP \(code)."
        }
    }
}

struct FetchURLTool: AgentTool {
    let name = "fetch_url"
    let description = "Fetch a web page over HTTP(S) and return its readable text content."
    let safetyLevel: ToolSafetyLevel = .safe
    let inputSchema: JSONObject = [
        "type": .string("object"),
        "properties": .object([
            "url": .object([
                "type": .string("string"),
                "description": .string("The full http(s) URL to fetch."),
            ])
        ]),
        "required": .array([.string("url")]),
    ]

    var maxCharacters = 12_000

    func execute(input: JSONObject) async throws -> String {
        let raw = input["url"]?.stringValue ?? ""
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else {
            throw FetchURLError.invalidURL(raw)
        }

        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Corvid/0.1", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw FetchURLError.httpStatus(http.statusCode)
        }

        let body = String(decoding: data, as: UTF8.self)
        let isHTML = (response.mimeType ?? "").contains("html") || body.contains("<html")
        let text = isHTML ? Self.readableText(fromHTML: body) : body
        if text.count > maxCharacters {
            return String(text.prefix(maxCharacters)) + "\n\n[Truncated: page is \(text.count) characters]"
        }
        return text
    }

    func humanReadableSummary(for input: JSONObject) -> String {
        "Fetch \(input["url"]?.stringValue ?? "a web page")"
    }

    static func readableText(fromHTML html: String) -> String {
        var text = html
        let patterns = [
            "(?is)<(script|style|noscript|svg|head)[^>]*>.*?</\\1>",
            "(?is)<!--.*?-->",
        ]
        for pattern in patterns {
            text = text.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        text = text.replacingOccurrences(of: "(?i)<(br|/p|/div|/li|/h[1-6]|/tr)[^>]*>", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        let entities = ["&nbsp;": " ", "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&apos;": "'"]
        for (entity, value) in entities {
            text = text.replacingOccurrences(of: entity, with: value)
        }
        text = text.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: "\\s*\\n\\s*", with: "\n", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
