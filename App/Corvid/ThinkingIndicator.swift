import Matrix
import SwiftUI

/// A live status line shown while the persona works on a reply: "Searching MagMod softbox",
/// "Reading through magnetmod.com". With no specific activity it cycles through a few
/// ways of saying "thinking". The text shimmers so it reads as in progress, and each new
/// step slides in over the last.
struct ThinkingIndicator: View {
    let activity: String?

    private static let thinkingWords = ["Thinking", "Pondering", "Mulling it over", "Working it out", "Considering"]

    var body: some View {
        if let activity {
            line(activity)
        } else {
            TimelineView(.periodic(from: .now, by: 3)) { context in
                line(Self.thinkingWord(at: context.date))
            }
        }
    }

    private static func thinkingWord(at date: Date) -> String {
        let step = Int(date.timeIntervalSinceReferenceDate / 3)
        return thinkingWords[step % thinkingWords.count]
    }

    private func line(_ text: String) -> some View {
        HStack(spacing: 8) {
            MatrixLoader(.fun(.tokenFall), size: 16, color: .secondary)
            Text(text)
                .lineLimit(1)
                .truncationMode(.middle)
                .shimmering()
                .id(text)
                .transition(.asymmetric(
                    insertion: .move(edge: .bottom).combined(with: .opacity),
                    removal: .move(edge: .top).combined(with: .opacity)
                ))
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .clipped()
        .animation(.snappy, value: text)
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }
}

private struct Shimmer: ViewModifier {
    @State private var phase: CGFloat = -0.6

    func body(content: Content) -> some View {
        content
            .overlay {
                // A soft highlight band sweeps across the text, masked to the glyphs.
                GeometryReader { proxy in
                    let width = max(proxy.size.width, 60)
                    LinearGradient(
                        colors: [.clear, .primary.opacity(0.85), .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: width * 0.5)
                    .offset(x: phase * width)
                }
                .mask(content)
                .allowsHitTesting(false)
            }
            .onAppear {
                withAnimation(.linear(duration: 1.5).repeatForever(autoreverses: false)) {
                    phase = 1.2
                }
            }
    }
}

private extension View {
    func shimmering() -> some View { modifier(Shimmer()) }
}
