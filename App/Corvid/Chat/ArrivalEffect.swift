import SwiftUI

/// Fades a new row in and lifts it into place, without animating layout.
///
/// The feed is a lazy stack pinned to the bottom of its scroll view. Animating its layout
/// (insertion transitions, `.animation(_:value:)` on the stack, a row growing) makes the
/// scroll view re-anchor and the lazy stack work out which rows are visible on every frame
/// of the animation, from heights it is still estimating. When those disagree the stack
/// draws nothing until the next scroll. So rows take their full size at once, and only
/// opacity and offset (which never affect layout) animate.
private struct ArrivalEffect: ViewModifier {
    let offset: CGFloat
    @State private var hasArrived: Bool

    init(isNew: Bool, offset: CGFloat) {
        self.offset = offset
        _hasArrived = State(initialValue: !isNew)
    }

    func body(content: Content) -> some View {
        content
            .opacity(hasArrived ? 1 : 0)
            .offset(y: hasArrived ? 0 : offset)
            .onAppear {
                guard !hasArrived else { return }
                withAnimation(.snappy) { hasArrived = true }
            }
    }
}

extension View {
    /// Animates this view in when `isNew`; otherwise it simply appears.
    func arrival(isNew: Bool = true, offset: CGFloat = 14) -> some View {
        modifier(ArrivalEffect(isNew: isNew, offset: offset))
    }
}
