import Matrix
import SwiftUI

struct ActivityDots: View {
    var size: CGFloat = 20

    var body: some View {
        MatrixLoader(.fun(.tokenFall), size: size, color: .secondary)
    }
}
