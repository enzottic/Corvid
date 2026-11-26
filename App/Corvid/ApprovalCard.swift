import SwiftUI

struct ApprovalCard: View {
    let approval: PendingApproval
    let respond: (_ approved: Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Corvid wants to \(approval.summary.lowercasedFirstLetter)", systemImage: "hand.raised")
                .font(.subheadline.weight(.medium))
            Text(approval.toolName)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
            HStack {
                Button("Deny", role: .cancel) { respond(false) }
                    .buttonStyle(.bordered)
                Button("Allow") { respond(true) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
        .frame(maxWidth: 320, alignment: .leading)
        .background(.fill.tertiary, in: .rect(cornerRadius: 16))
    }
}

private extension String {
    var lowercasedFirstLetter: String {
        prefix(1).lowercased() + dropFirst()
    }
}
