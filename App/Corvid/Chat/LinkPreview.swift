import LinkPresentation
import SwiftUI
import UniformTypeIdentifiers

enum Links {
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// Adds a `.link` to every bare web address in `string` that doesn't already have one
    /// (markdown links keep theirs).
    static func linkify(_ string: AttributedString) -> AttributedString {
        guard let detector else { return string }
        var result = string
        let plain = String(string.characters)
        let matches = detector.matches(in: plain, range: NSRange(plain.startIndex..., in: plain))
        for match in matches {
            guard let url = match.url, isWeb(url),
                  let stringRange = Range(match.range, in: plain),
                  let range = attributedRange(stringRange, in: plain, of: result),
                  result[range].runs.allSatisfy({ $0.link == nil && $0.inlinePresentationIntent?.contains(.code) != true })
            else { continue }
            result[range].link = url
        }
        return result
    }

    /// Web links in a message, in order and without repeats, skipping code blocks.
    static func previewable(in markdown: String, limit: Int = 3) -> [URL] {
        var seen = Set<URL>()
        var urls: [URL] = []
        for block in MarkdownBlock.parse(markdown) {
            let text: String
            switch block {
            case .paragraph(let t), .heading(let t), .quote(let t): text = t
            case .listItem(_, let t, _): text = t
            case .code: continue
            }
            for run in linkify(MarkdownText.inline(text)).runs {
                guard let url = run.link, isWeb(url), seen.insert(url).inserted else { continue }
                urls.append(url)
                if urls.count == limit { return urls }
            }
        }
        return urls
    }

    private static func isWeb(_ url: URL) -> Bool {
        url.scheme == "http" || url.scheme == "https"
    }

    private static func attributedRange(
        _ range: Range<String.Index>, in plain: String, of attributed: AttributedString
    ) -> Range<AttributedString.Index>? {
        let lower = plain.distance(from: plain.startIndex, to: range.lowerBound)
        let length = plain.distance(from: range.lowerBound, to: range.upperBound)
        let chars = attributed.characters
        guard let start = chars.index(chars.startIndex, offsetBy: lower, limitedBy: chars.endIndex),
              let end = chars.index(start, offsetBy: length, limitedBy: chars.endIndex) else { return nil }
        return start..<end
    }
}

struct LinkPreview: Equatable {
    var title: String?
    var host: String
    var image: Image?
    var icon: Image?

    static func == (lhs: LinkPreview, rhs: LinkPreview) -> Bool {
        lhs.title == rhs.title && lhs.host == rhs.host
    }
}

/// Fetches and remembers link metadata so scrolling back up doesn't refetch.
@MainActor
final class LinkPreviewStore {
    static let shared = LinkPreviewStore()

    private var cache: [URL: LinkPreview?] = [:]
    private var inFlight: [URL: Task<LinkPreview?, Never>] = [:]

    func cached(_ url: URL) -> LinkPreview?? { cache[url] }

    func preview(for url: URL) async -> LinkPreview? {
        if let hit = cache[url] { return hit }
        if let task = inFlight[url] { return await task.value }
        let task = Task { @MainActor in await Self.fetch(url) }
        inFlight[url] = task
        let result = await task.value
        cache[url] = result
        inFlight[url] = nil
        return result
    }

    private static func fetch(_ url: URL) async -> LinkPreview? {
        let provider = LPMetadataProvider()
        provider.timeout = 10
        guard let metadata = try? await provider.startFetchingMetadata(for: url) else { return nil }
        let finalURL = metadata.url ?? url
        let host = (finalURL.host() ?? url.host() ?? url.absoluteString)
            .replacingOccurrences(of: "www.", with: "", options: .anchored)
        let image = await loadImage(metadata.imageProvider)
        let icon = image == nil ? await loadImage(metadata.iconProvider) : nil
        let title = metadata.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard title?.isEmpty == false || image != nil else { return nil }
        return LinkPreview(title: title, host: host, image: image, icon: icon)
    }

    private static func loadImage(_ provider: NSItemProvider?) async -> Image? {
        guard let provider, provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) else { return nil }
        let data: Data? = await withCheckedContinuation { continuation in
            _ = provider.loadDataRepresentation(for: .image) { data, _ in
                continuation.resume(returning: data)
            }
        }
        guard let data else { return nil }
        #if os(macOS)
        return NSImage(data: data).map(Image.init(nsImage:))
        #else
        return UIImage(data: data).map(Image.init(uiImage:))
        #endif
    }
}

/// A Discord/iMessage-style card for a link. Shows nothing until metadata arrives,
/// and stays hidden if the page has none.
struct LinkPreviewCard: View {
    let url: URL
    var width: CGFloat = 260
    @State private var preview: LinkPreview?
    /// Whether the metadata was already in memory when the card was made, so it just appears.
    @State private var wasCached: Bool
    @Environment(\.openURL) private var openURL

    init(url: URL, width: CGFloat = 260) {
        self.url = url
        self.width = width
        let cached = LinkPreviewStore.shared.cached(url) ?? nil
        _preview = State(initialValue: cached)
        _wasCached = State(initialValue: cached != nil)
    }

    var body: some View {
        // A real container (not Group) so `.task` runs even while there's nothing to show yet.
        VStack(spacing: 0) {
            if let preview {
                Button { openURL(url) } label: { card(preview) }
                    .buttonStyle(.plain)
                    .help(url.absoluteString)
                    .contextMenu {
                        Button("Open Link", systemImage: "safari") { openURL(url) }
                        Button("Copy Link", systemImage: "doc.on.doc") { copy() }
                    }
                    // Arrives at full size and fades in; growing the row with an animation
                    // would animate the feed's layout (see ArrivalEffect).
                    .arrival(isNew: !wasCached, offset: 0)
            }
        }
        .task(id: url) {
            if preview == nil { preview = await LinkPreviewStore.shared.preview(for: url) }
        }
    }

    private func card(_ preview: LinkPreview) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let image = preview.image {
                Color.clear
                    .aspectRatio(1.91, contentMode: .fit)
                    .overlay { image.resizable().scaledToFill() }
                    .clipped()
            }
            HStack(spacing: 10) {
                if let icon = preview.icon {
                    icon.resizable().scaledToFit()
                        .frame(width: 24, height: 24)
                        .clipShape(.rect(cornerRadius: 6))
                }
                VStack(alignment: .leading, spacing: 2) {
                    if let title = preview.title, !title.isEmpty {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .multilineTextAlignment(.leading)
                    }
                    Text(preview.host)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
        .frame(width: width, alignment: .leading)
        .background(.fill.secondary)
        .clipShape(.rect(cornerRadius: 14))
        .contentShape(.rect(cornerRadius: 14))
    }

    private func copy() {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        #else
        UIPasteboard.general.url = url
        #endif
    }
}

/// Link cards under a message: one card on its own, or a sideways-scrolling row for several.
struct LinkPreviewRow: View {
    let urls: [URL]
    /// Space before the first card, so a row under a narrow right-hand bubble starts where the bubble does.
    var leadingInset: CGFloat = 0

    var body: some View {
        if urls.count == 1, let url = urls.first {
            LinkPreviewCard(url: url)
        } else if !urls.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 8) {
                    ForEach(urls, id: \.self) { LinkPreviewCard(url: $0, width: 220) }
                }
                .scrollTargetLayout()
            }
            .contentMargins(.leading, leadingInset, for: .scrollContent)
            .scrollTargetBehavior(.viewAligned)
            .scrollClipDisabled()
        }
    }
}
