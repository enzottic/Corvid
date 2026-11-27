import SwiftUI

enum MarkdownBlock: Equatable {
    case paragraph(String)
    case heading(String)
    case listItem(marker: String, text: String, depth: Int)
    case quote(String)
    case code(language: String?, text: String)

    static func parse(_ markdown: String) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []
        var quote: [String] = []
        var code: (language: String?, lines: [String])?

        func flushText() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))) }
            if !quote.isEmpty { blocks.append(.quote(quote.joined(separator: "\n"))) }
            paragraph = []
            quote = []
        }

        for line in markdown.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if let open = code {
                if trimmed.hasPrefix("```") {
                    blocks.append(.code(language: open.language, text: open.lines.joined(separator: "\n")))
                    code = nil
                } else {
                    code?.lines.append(line)
                }
                continue
            }

            if trimmed.hasPrefix("```") {
                flushText()
                let language = trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces)
                code = (language.isEmpty ? nil : language, [])
            } else if trimmed.isEmpty {
                flushText()
            } else if let heading = headingText(trimmed) {
                flushText()
                blocks.append(.heading(heading))
            } else if let item = listItem(line) {
                flushText()
                blocks.append(item)
            } else if trimmed.hasPrefix(">") {
                if !paragraph.isEmpty { flushText() }
                quote.append(trimmed.dropFirst().trimmingCharacters(in: .whitespaces))
            } else {
                if !quote.isEmpty { flushText() }
                paragraph.append(trimmed)
            }
        }

        flushText()
        if let open = code {
            blocks.append(.code(language: open.language, text: open.lines.joined(separator: "\n")))
        }
        return blocks
    }

    private static func headingText(_ line: String) -> String? {
        let hashes = line.prefix { $0 == "#" }
        guard (1...6).contains(hashes.count), line.dropFirst(hashes.count).first == " " else { return nil }
        return line.dropFirst(hashes.count).trimmingCharacters(in: .whitespaces)
    }

    private static func listItem(_ line: String) -> MarkdownBlock? {
        let indent = line.prefix { $0 == " " || $0 == "\t" }.count
        let body = line.dropFirst(indent)
        let depth = min(indent / 2, 3)
        if let first = body.first, "-*+".contains(first), body.dropFirst().first == " " {
            return .listItem(marker: "•", text: body.dropFirst(2).trimmingCharacters(in: .whitespaces), depth: depth)
        }
        let digits = body.prefix(while: \.isNumber)
        let rest = body.dropFirst(digits.count)
        if !digits.isEmpty, digits.count <= 3, let dot = rest.first, ".)".contains(dot), rest.dropFirst().first == " " {
            return .listItem(marker: "\(digits).", text: rest.dropFirst(2).trimmingCharacters(in: .whitespaces), depth: depth)
        }
        return nil
    }
}

struct MarkdownText: View {
    let blocks: [MarkdownBlock]

    init(_ markdown: String) {
        blocks = MarkdownBlock.parse(markdown)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                view(for: block)
            }
        }
    }

    @ViewBuilder
    private func view(for block: MarkdownBlock) -> some View {
        switch block {
        case .paragraph(let text):
            Text(Self.linked(text))
        case .heading(let text):
            Text(Self.linked(text)).font(.headline)
        case .listItem(let marker, let text, let depth):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(marker).monospacedDigit()
                Text(Self.linked(text))
            }
            .padding(.leading, CGFloat(depth) * 14)
        case .quote(let text):
            Text(Self.linked(text))
                .foregroundStyle(.secondary)
                .padding(.leading, 10)
                .overlay(alignment: .leading) {
                    Capsule().fill(.tertiary).frame(width: 3)
                }
        case .code(let language, let text):
            CodeBlock(language: language, code: text)
        }
    }

    /// Inline markdown with bare web addresses turned into links too.
    static func linked(_ text: String) -> AttributedString {
        Links.linkify(inline(text))
    }

    static func inline(_ text: String) -> AttributedString {
        (try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)
        )) ?? AttributedString(text)
    }
}

private struct CodeBlock: View {
    let language: String?
    let code: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language ?? "code")
                Spacer()
                Button(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc", action: copy)
                    .labelStyle(.titleAndIcon)
                    .buttonStyle(.borderless)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(.callout, design: .monospaced))
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
            }
        }
        .background(.background.opacity(0.6), in: .rect(cornerRadius: 10))
    }

    private func copy() {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        #else
        UIPasteboard.general.string = code
        #endif
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}
