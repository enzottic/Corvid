import CorvidClient
import SwiftUI

enum TranscriptSegment: Identifiable {
    case message(DisplayItem)
    case activity([DisplayItem])

    var isMessage: Bool {
        if case .message = self { true } else { false }
    }

    var id: String {
        switch self {
        case .message(let item): item.id
        case .activity(let steps): "activity-\(steps[0].id)"
        }
    }

    static func group(_ items: [DisplayItem]) -> [TranscriptSegment] {
        var segments: [TranscriptSegment] = []
        for item in items {
            guard item.kind == .tool || item.kind == .reasoning else {
                segments.append(.message(item))
                continue
            }
            if case .activity(let steps) = segments.last {
                segments[segments.count - 1] = .activity(steps + [item])
            } else {
                segments.append(.activity([item]))
            }
        }
        return segments
    }
}

struct ActivityGroupRow: View {
    let steps: [DisplayItem]
    let runningStepID: String?
    let isActive: Bool
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // The steps open and close at full size (an animated height change inside the feed
            // can blank it; see ArrivalEffect). The chevron turns and the steps fade in instead.
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    statusIcon.frame(width: 16)
                    Text(summary)
                    Image(systemName: "chevron.right")
                        .imageScale(.small)
                        .rotationEffect(isExpanded ? .degrees(90) : .zero)
                        .animation(.snappy, value: isExpanded)
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(steps) { step in
                        if step.kind == .reasoning {
                            ReasoningText(text: step.text)
                        } else {
                            ToolStepRow(step: step, isRunning: step.id == runningStepID)
                        }
                    }
                }
                .padding(.leading, 22)
                .arrival(offset: -4)
            }
        }
    }

    @ViewBuilder
    private var statusIcon: some View {
        if isActive {
            Image(systemName: "circle.dotted")
        } else if failedCount > 0 {
            Image(systemName: "exclamationmark.circle")
        } else {
            Image(systemName: "checkmark.circle")
        }
    }

    private var tools: [DisplayItem] {
        steps.filter { $0.kind == .tool }
    }

    private var failedCount: Int {
        tools.filter(\.isError).count
    }

    private var summary: String {
        var parts: [String] = []
        if steps.contains(where: { $0.kind == .reasoning }) { parts.append("Thought") }
        if !tools.isEmpty {
            parts.append(tools.count == 1 ? "used 1 tool" : "used \(tools.count) tools")
        }
        if failedCount > 0 { parts.append("\(failedCount) failed") }
        let text = parts.joined(separator: " · ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }
}

struct ToolStepRow: View {
    let step: DisplayItem
    let isRunning: Bool

    var body: some View {
        HStack(spacing: 6) {
            Group {
                if isRunning {
                    ProgressView().controlSize(.mini)
                } else if step.isError {
                    Image(systemName: "xmark.circle")
                } else {
                    Image(systemName: "wrench.and.screwdriver")
                }
            }
            .frame(width: 16)
            Text(step.toolName ?? "tool").fontWeight(.medium)
            if !step.text.isEmpty {
                Text(step.text).lineLimit(1).truncationMode(.middle)
            }
        }
        .font(.caption)
        .foregroundStyle(step.isError ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
    }
}

struct ReasoningText: View {
    let text: String

    var body: some View {
        Text(text.trimmingCharacters(in: .whitespacesAndNewlines))
            .font(.footnote)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .padding(.leading, 10)
            .overlay(alignment: .leading) {
                Rectangle().fill(.quaternary).frame(width: 2)
            }
    }
}
