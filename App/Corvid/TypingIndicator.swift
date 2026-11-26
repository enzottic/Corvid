import SwiftUI

struct TypingIndicator: View {
    @State private var isAnimating = false

    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<3) { index in
                Circle()
                    .frame(width: 7, height: 7)
                    .opacity(isAnimating ? 1 : 0.35)
                    .offset(y: isAnimating ? -2 : 1)
                    .animation(
                        .easeInOut(duration: 0.45).repeatForever().delay(Double(index) * 0.15),
                        value: isAnimating
                    )
            }
        }
        .foregroundStyle(.secondary)
        .padding(.vertical, 5)
        .onAppear { isAnimating = true }
        .accessibilityLabel("Typing")
    }
}
