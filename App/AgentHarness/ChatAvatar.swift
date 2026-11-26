import SwiftUI

struct ChatAvatar: View {
    let chatID: UUID
    var size: CGFloat = 36

    private static let palette: [Color] = [.purple, .blue, .teal, .green, .orange, .pink, .indigo, .red]

    var body: some View {
        Circle()
            .fill(color.gradient)
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: "sparkle")
                    .font(.system(size: size * 0.42, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
            }
            .accessibilityHidden(true)
    }

    private var color: Color {
        let bytes = withUnsafeBytes(of: chatID.uuid) { Array($0) }
        let index = bytes.reduce(0) { ($0 &+ Int($1)) } % Self.palette.count
        return Self.palette[index]
    }
}

enum ChatTimestamp {
    static func text(for date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
        if calendar.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        if calendar.isDateInYesterday(date) {
            return String(localized: "Yesterday")
        }
        if let days = calendar.dateComponents([.day], from: date, to: now).day, days < 7 {
            return date.formatted(.dateTime.weekday(.wide))
        }
        return date.formatted(date: .numeric, time: .omitted)
    }
}
