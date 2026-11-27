import CorvidClient
import SwiftUI

extension WebSource {
    var link: URL? { URL(string: url) }

    var host: String {
        let host = link?.host() ?? url
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}

/// A site's icon, or its first letter while the icon loads or if it has none.
struct SiteIcon: View {
    let source: WebSource
    var size: CGFloat = 18

    var body: some View {
        AsyncImage(url: source.link.flatMap { URL(string: "/favicon.ico", relativeTo: $0) }) { phase in
            if let image = phase.image {
                image.resizable().scaledToFit()
            } else {
                Text(source.host.prefix(1).uppercased())
                    .font(.system(size: size * 0.55, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .background(.background, in: .circle)
        .clipShape(.circle)
    }
}

/// The "4 sources" pill under a reply. Tapping it lists the pages.
struct SourcesButton: View {
    let sources: [WebSource]
    @State private var isShowingList = false

    var body: some View {
        Button { isShowingList = true } label: {
            HStack(spacing: 6) {
                HStack(spacing: -6) {
                    ForEach(sources.prefix(3)) { source in
                        SiteIcon(source: source)
                            .overlay { Circle().strokeBorder(.background, lineWidth: 1.5) }
                    }
                }
                Text(sources.count == 1 ? "1 source" : "\(sources.count) sources")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.leading, 5)
            .padding(.trailing, 10)
            .padding(.vertical, 4)
            .background(.fill.tertiary, in: .capsule)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Show \(sources.count) sources")
        .sheet(isPresented: $isShowingList) {
            NavigationStack { SourcesList(sources: sources) }
                .presentationDetents([.medium, .large])
        }
    }
}

struct SourcesList: View {
    let sources: [WebSource]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List(sources) { source in
            SourceRow(source: source)
        }
        .navigationTitle("Sources")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #else
        .frame(minWidth: 380, minHeight: 320)
        #endif
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
    }
}

private struct SourceRow: View {
    let source: WebSource
    /// A page the agent opened without finding it in search has only its site as a title; fetch the real one.
    @State private var fetchedTitle: String?
    @Environment(\.openURL) private var openURL

    private var title: String { fetchedTitle ?? source.title }

    var body: some View {
        Button {
            if let link = source.link { openURL(link) }
        } label: {
            HStack(alignment: .top, spacing: 12) {
                SiteIcon(source: source, size: 24)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                    if !source.snippet.isEmpty {
                        Text(source.snippet)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    HStack(spacing: 4) {
                        Text(source.host)
                        if source.wasRead {
                            Text("· Read")
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 0)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(source.url)
        .contextMenu {
            if let link = source.link {
                Button("Open Link", systemImage: "safari") { openURL(link) }
                ShareLink(item: link)
            }
        }
        .task(id: source.url) {
            guard source.title == source.host, let link = source.link,
                  let fetched = await LinkPreviewStore.shared.preview(for: link)?.title, !fetched.isEmpty
            else { return }
            fetchedTitle = fetched
        }
    }
}
