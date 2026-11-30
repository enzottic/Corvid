import CorvidClient
import SwiftUI

struct PersonaAvatar: View {
    let style: AvatarStyle
    var size: CGFloat = 36

    var body: some View {
        Circle()
            .fill(AvatarPalette.color(named: style.color).gradient)
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: style.symbol)
                    .font(.system(size: size * 0.42, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
            }
            .accessibilityHidden(true)
    }
}

enum AvatarPalette {
    static let colors: [(name: String, color: Color)] = [
        ("purple", .purple), ("blue", .blue), ("teal", .teal), ("green", .green),
        ("orange", .orange), ("pink", .pink), ("indigo", .indigo), ("red", .red),
    ]

    static let symbols = [
        "sparkle", "brain.head.profile", "chevron.left.forwardslash.chevron.right", "book",
        "graduationcap", "pencil.and.scribble", "leaf", "fork.knife",
        "dumbbell", "globe.americas", "music.note", "paintpalette",
        "chart.line.uptrend.xyaxis", "heart", "airplane", "gamecontroller",
    ]

    static func color(named name: String) -> Color {
        colors.first { $0.name == name }?.color ?? .purple
    }
}
