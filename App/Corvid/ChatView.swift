import CorvidClient
import PhotosUI
import SwiftUI

struct ChatView: View {
    let model: ChatViewModel
    let edit: () -> Void
    @State private var draft = ""
    @State private var attachments: [ComposerImage] = []
    @State private var pickedPhotos: [PhotosPickerItem] = []
    @FocusState private var composerFocused: Bool
    @AppStorage(PreferenceKey.showsThinking) private var showsThinking = true
    @Environment(\.colorScheme) private var colorScheme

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
                        MessageRow(item: item, loadImage: model.image)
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
                if model.showsThinkingIndicator {
                    ThinkingIndicator(activity: model.activity)
                        .transition(.opacity)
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
            .animation(.snappy, value: model.showsThinkingIndicator)
            .animation(.snappy, value: model.pendingApproval)
        }
        // Rebuild the scroll view once history arrives. Otherwise it lays out empty, then the
        // whole history lands at once and the lazy rows stay undrawn until the user scrolls.
        .id(model.hasLoaded)
        .defaultScrollAnchor(.bottom)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom) { composer }
        .navigationTitle(model.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(removing: .title)
        #endif
        .softTopScrollEdge()
        .toolbar { header }
        .task { await model.load() }
    }

    /// The persona's avatar and name, sitting beside the back button as its own toolbar item.
    private var header: some ToolbarContent {
        #if os(iOS)
        ToolbarItem(placement: .topBarLeading) {
            // Not a Button: the toolbar renders buttons icon-only in a circle, which hides
            // the name. A plain view keeps both and the item sizes to fit them.
            HStack(spacing: 8) {
                PersonaAvatar(style: model.avatar, size: 24)
                Text(model.name)
                    .font(.headline)
                    .lineLimit(1)
            }
            .padding(.horizontal, 6)
            .fixedSize()
            .contentShape(.rect)
            .onTapGesture(perform: edit)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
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

    private var canSend: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    private var remainingImageSlots: Int { ImageUpload.maxPerMessage - attachments.count }

    /// A + button for photos beside a rounded field, with the send (or stop) button tucked
    /// inside the field's trailing edge. That button only appears once there's something to send.
    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            addPhotosButton

            VStack(alignment: .leading, spacing: 0) {
                if !attachments.isEmpty {
                    ComposerImageStrip(images: attachments) { image in
                        attachments.removeAll { $0.id == image.id }
                    }
                }
                HStack(alignment: .bottom, spacing: 0) {
                    TextField("Message \(model.name)", text: $draft, axis: .vertical)
                        .lineLimit(1...6)
                        .textFieldStyle(.plain)
                        .focused($composerFocused)
                        .onSubmit(send)
                        .padding(.leading, 16)
                        .padding(.trailing, 8)
                        .padding(.vertical, 11)
                        .frame(maxWidth: .infinity)

                    if model.isRunning {
                        composerButton("Stop", systemImage: "stop.fill", action: model.cancelRun)
                    } else if canSend {
                        composerButton("Send", systemImage: "arrow.up", action: send)
                            .keyboardShortcut(.return, modifiers: .command)
                    }
                }
            }
            .frame(minHeight: Self.fieldHeight)
            .composerSurface(cornerRadius: Self.fieldHeight / 2)
        }
        .animation(.snappy(duration: 0.2), value: canSend)
        .animation(.snappy(duration: 0.2), value: model.isRunning)
        .animation(.snappy(duration: 0.2), value: attachments)
        .padding(.horizontal)
        .padding(.vertical, 8)
        .onChange(of: pickedPhotos) { _, items in
            guard !items.isEmpty else { return }
            pickedPhotos = []
            Task { await attach(items) }
        }
    }

    private var addPhotosButton: some View {
        PhotosPicker(
            selection: $pickedPhotos,
            maxSelectionCount: max(remainingImageSlots, 1),
            selectionBehavior: .ordered,
            matching: .images
        ) {
            AddPhotosLabel(size: Self.fieldHeight)
        }
        .buttonStyle(.plain)
        .disabled(remainingImageSlots == 0)
        .accessibilityLabel("Add photos")
    }

    private func attach(_ items: [PhotosPickerItem]) async {
        for item in items.prefix(remainingImageSlots) {
            guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
            let prepared = await Task.detached { ImagePrep.prepare(data) }.value
            if let prepared, remainingImageSlots > 0 { attachments.append(prepared) }
        }
    }

    private static let fieldHeight: CGFloat = 44
    private static let buttonInset: CGFloat = 5

    private func composerButton(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            // Black in light mode; white in dark mode so it doesn't vanish into the field.
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(colorScheme == .dark ? Color.black : Color.white)
                .frame(width: Self.fieldHeight - Self.buttonInset * 2, height: Self.fieldHeight - Self.buttonInset * 2)
                .background(colorScheme == .dark ? Color.white : Color.black, in: .circle)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .padding(Self.buttonInset)
        .transition(.scale(scale: 0.5).combined(with: .opacity))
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
        guard canSend, !model.isRunning else { return }
        let text = draft
        let images = attachments
        draft = ""
        attachments = []
        model.send(text, images: images)
    }
}

private extension View {
    /// Liquid Glass where the OS has it, a plain filled field elsewhere.
    @ViewBuilder
    func composerSurface(cornerRadius: CGFloat) -> some View {
        if #available(iOS 26, macOS 26, *) {
            // Glass sits behind the field so it doesn't tint the text or the send button.
            background {
                Color.clear.glassEffect(.regular.interactive(), in: .rect(cornerRadius: cornerRadius))
            }
        } else {
            background(.background.secondary, in: .rect(cornerRadius: cornerRadius))
        }
    }

    func bubble(foreground: AnyShapeStyle, background: AnyShapeStyle) -> some View {
        textSelection(.enabled)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .foregroundStyle(foreground)
            .background(background, in: .rect(cornerRadius: 16))
    }
}

/// Its own view because PhotosPicker builds its label outside the main actor.
private struct AddPhotosLabel: View {
    let size: CGFloat

    var body: some View {
        Image(systemName: "plus")
            .font(.system(size: 18, weight: .semibold))
            .foregroundStyle(.primary)
            .frame(width: size, height: size)
            .composerSurface(cornerRadius: size / 2)
            .contentShape(.circle)
    }
}

struct MessageRow: View {
    let item: DisplayItem
    var loadImage: (String) async -> CGImage? = { _ in nil }
    @State private var bubbleWidth: CGFloat = 0
    @State private var columnWidth: CGFloat = 0

    var body: some View {
        switch item.kind {
        case .user:
            HStack {
                Spacer(minLength: 60)
                VStack(alignment: .trailing, spacing: 6) {
                    if let images = item.images, !images.isEmpty {
                        MessageImages(refs: images, load: loadImage)
                    }
                    if !item.text.isEmpty {
                        Text(Links.linkify(AttributedString(item.text)))
                            .bubble(foreground: AnyShapeStyle(.background), background: AnyShapeStyle(.primary))
                            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { bubbleWidth = $0 }
                    }
                    // The row spans the whole column; start its first card under the bubble's left edge.
                    LinkPreviewRow(urls: Links.previewable(in: item.text), leadingInset: max(0, columnWidth - bubbleWidth))
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { columnWidth = $0 }
            }
        case .assistant:
            let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            HStack {
                VStack(alignment: .leading, spacing: 6) {
                    MarkdownText(text)
                        .bubble(foreground: AnyShapeStyle(.primary), background: AnyShapeStyle(.fill.tertiary))
                    let sources = item.sources ?? []
                    // Pages already listed as sources don't also get a preview card.
                    let sourceURLs = Set(sources.compactMap(\.link))
                    LinkPreviewRow(urls: Links.previewable(in: text).filter { !sourceURLs.contains($0) })
                    if !sources.isEmpty {
                        SourcesButton(sources: sources)
                    }
                }
                Spacer(minLength: 60)
            }
        case .tool:
            ToolStepRow(step: item, isRunning: false)
        case .reasoning:
            ReasoningText(text: item.text)
        case .scheduled:
            Label(item.text, systemImage: "clock")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
        }
    }
}

private extension AnyTransition {
    static var slideUp: AnyTransition {
        .asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity), removal: .identity)
    }
}

private extension View {
    /// Keeps the blur behind the toolbar but fades it out gradually instead of ending in a hard edge.
    @ViewBuilder
    func softTopScrollEdge() -> some View {
        if #available(iOS 26, macOS 26, *) {
            scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self
        }
    }
}
