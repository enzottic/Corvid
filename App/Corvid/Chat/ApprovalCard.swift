import SwiftUI

struct ApprovalCard: View {
    let approval: PendingApproval
    let respond: (_ approved: Bool) -> Void

    /// The first line says what's being asked; anything after it is the exact command or change.
    private var request: String {
        String(approval.summary.prefix { $0 != "\n" })
    }

    private var details: String? {
        guard let newline = approval.summary.firstIndex(of: "\n") else { return nil }
        let rest = approval.summary[approval.summary.index(after: newline)...]
        return rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : String(rest)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Corvid wants to \(request.lowercasedFirstLetter)", systemImage: "hand.raised")
                .font(.subheadline.weight(.medium))
            if let details {
                ScrollView([.vertical, .horizontal]) {
                    Text(details)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .fixedSize()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(maxHeight: 220)
                .fixedSize(horizontal: false, vertical: true)
                .background(.background.secondary, in: .rect(cornerRadius: 8))
            }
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
        .frame(maxWidth: details == nil ? 320 : 480, alignment: .leading)
        .background(.fill.tertiary, in: .rect(cornerRadius: 16))
    }
}

private extension String {
    var lowercasedFirstLetter: String {
        prefix(1).lowercased() + dropFirst()
    }
}
