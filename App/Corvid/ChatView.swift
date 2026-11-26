import CorvidClient
import SwiftUI

struct ChatView: View {
    let model: ChatViewModel
    let edit: () -> Void
    @State private var draft = ""
    @FocusState private var composerFocused: Bool
    @AppStorage(PreferenceKey.showsThinking) private var showsThinking = true

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                if model.allItems.isEmpty, !model.isRunning, model.errorMessage == nil {
                    greeting
                }
                let segments = TranscriptSegment.group(model.allItems)
                ForEach(segments) { segment in
                    switch segment {
                    case .message(let item):
                        MessageRow(item: item)
                            .transition(.slideUp)
                    case .activity(let steps) where showsThinking:
                        ActivityGroupRow(
                            steps: steps,
                            runningStepID: model.runningToolID,
                            isActive: model.isRunning && !model.isTyping && segment.id == segments.last?.id
                        )
                        .transition(.slideUp)
                    case .activity:
                        EmptyView()
                    }
                }
                if let approval = model.pendingApproval {
                    ApprovalCard(approval: approval, respond: model.respondToApproval)
                        .transition(.slideUp)
                }
                if model.showsTypingIndicator {
                    TypingIndicator()
                        .bubble(foreground: AnyShapeStyle(.secondary), background: AnyShapeStyle(.fill.tertiary))
                        .transition(.scale(scale: 0.6, anchor: .bottomLeading).combined(with: .opacity))
                }
                if let error = model.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            }
            .padding()
            .animation(.snappy, value: model.insertedItemCount)
            .animation(.snappy, value: model.showsTypingIndicator)
            .animation(.snappy, value: model.pendingApproval)
        }
        .defaultScrollAnchor(.bottom)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom) { composer }
        .navigationTitle(model.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar { header }
        .task { await model.load() }
    }

    @ToolbarContentBuilder
    private var header: some ToolbarContent {
        if #available(iOS 26, macOS 26, *) {
            headerItem.sharedBackgroundVisibility(.hidden)
        } else {
            headerItem
        }
    }

    private var headerItem: some ToolbarContent {
        #if os(iOS)
        ToolbarItem(placement: .principal) {
            Button(action: edit) {
                HStack(spacing: 8) {
                    PersonaAvatar(style: model.avatar, size: 24)
                    Text(model.name)
                        .font(.headline)
                        .lineLimit(1)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Edit \(model.name)")
        }
        #else
        ToolbarItem(placement: .navigation) {
            Button(action: edit) {
                PersonaAvatar(style: model.avatar, size: 22)
            }
            .buttonStyle(.plain)
            .help("Edit \(model.name)")
        }
        #endif
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Message \(model.name)", text: $draft, axis: .vertical)
                    .lineLimit(1...6)
                    .textFieldStyle(.plain)
                    .focused($composerFocused)
                    .onSubmit(send)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(minHeight: 44)
                    .background(.background.secondary, in: .rect(cornerRadius: 22))
                sendOrStopButton
            }

            ModelMenu(
                currentProviderID: model.providerID,
                currentModel: model.modelName,
                select: model.switchModel
            )
            .disabled(model.isRunning)
            .padding(.leading, 14)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var sendOrStopButton: some View {
        Group {
            if model.isRunning {
                Button("Stop", systemImage: "stop.circle.fill", action: model.cancelRun)
            } else {
                Button("Send", systemImage: "arrow.up.circle.fill", action: send)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .labelStyle(.iconOnly)
        .font(.system(size: 38))
        .frame(width: 44, height: 44)
        .contentShape(.circle)
        .buttonStyle(.plain)
        .foregroundStyle(.tint)
    }

    private var greeting: some View {
        VStack(spacing: 10) {
            PersonaAvatar(style: model.avatar, size: 64)
            Text(model.name)
                .font(.title2.weight(.semibold))
            Text("Say hi to start your conversation.")
                .foregroundStyle(.secondary)
            Button("Edit Persona", systemImage: "slider.horizontal.3", action: edit)
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }

    private func send() {
        let text = draft
        draft = ""
        model.send(text)
    }
}

struct ModelMenu: View {
    @Environment(ModelCatalog.self) private var catalog
    let currentProviderID: String
    let currentModel: String
    var placeholder = "Model"
    let select: (_ providerID: String, _ model: String) -> Void

    var body: some View {
        Menu {
            ForEach(catalog.reachableProviders) { provider in
                Section(provider.name) {
                    ForEach(provider.models, id: \.self) { name in
                        Button {
                            select(provider.id, name)
                        } label: {
                            if provider.id == currentProviderID, name == currentModel {
                                Label(name, systemImage: "checkmark")
                            } else {
                                Text(name)
                            }
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(currentModel.isEmpty ? placeholder : currentModel)
                Image(systemName: "chevron.up.chevron.down")
                    .imageScale(.small)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .fixedSize()
    }
}

private extension View {
    func bubble(foreground: AnyShapeStyle, background: AnyShapeStyle) -> some View {
        textSelection(.enabled)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .foregroundStyle(foreground)
            .background(background, in: .rect(cornerRadius: 16))
    }
}

struct MessageRow: View {
    let item: DisplayItem

    var body: some View {
        switch item.kind {
        case .user:
            HStack {
                Spacer(minLength: 60)
                Text(item.text)
                    .bubble(foreground: AnyShapeStyle(.background), background: AnyShapeStyle(.primary))
            }
        case .assistant:
            HStack {
                MarkdownText(item.text.trimmingCharacters(in: .whitespacesAndNewlines))
                    .bubble(foreground: AnyShapeStyle(.primary), background: AnyShapeStyle(.fill.tertiary))
                Spacer(minLength: 60)
            }
        case .tool:
            ToolStepRow(step: item, isRunning: false)
        case .reasoning:
            ReasoningText(text: item.text)
        }
    }
}

private extension AnyTransition {
    static var slideUp: AnyTransition {
        .asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity), removal: .identity)
    }
}
