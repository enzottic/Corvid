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
    @State private var composerWidth: CGFloat = 0
    @State private var draftLineWidth: CGFloat = 0
    @State private var draftHeight: CGFloat = 0
    @AppStorage(PreferenceKey.showsThinking) private var showsThinking = true
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            // An empty chat has nothing to scroll, and a scroll view pinned to the bottom for new messages
            // would drag a lone greeting down to the composer, so it gets a plain empty view instead.
            if showsGreeting {
                greeting
            } else {
                transcript
            }
        }
        .safeAreaInset(edge: .bottom) { composer }
        .navigationTitle(model.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(removing: .title)
        #endif
        .toolbar { header }
        .task { await model.load() }
    }

    private var transcript: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                let segments = TranscriptSegment.group(model.allItems)
                let lastSegmentID = segments.last?.id
                // Hidden activity is left out rather than drawn as EmptyView, which still
                // makes a zero-height row the lazy stack has to place.
                ForEach(showsThinking ? segments : segments.filter(\.isMessage)) { segment in
                    switch segment {
                    case .message(let item):
                        MessageRow(item: item, cachedImage: model.cachedImage, loadImage: model.image)
                            .arrival(isNew: model.isArriving(item.id))
                    case .activity(let steps):
                        ActivityGroupRow(
                            steps: steps,
                            runningStepID: model.runningToolID,
                            isActive: model.isRunning && !model.isTyping && segment.id == lastSegmentID
                        )
                        .arrival(isNew: model.isArriving(steps[0].id))
                    }
                }
                // Each of these only ever shows up at the live end of the chat, so it always
                // animates in, and is simply gone when it's done. Nothing in the feed animates
                // its layout; see ArrivalEffect for why.
                if let approval = model.pendingApproval {
                    ApprovalCard(approval: approval, respond: model.respondToApproval)
                        .arrival()
                        .id(approval.id)
                }
                if model.showsThinkingIndicator {
                    ThinkingIndicator(activity: model.indicatorActivity)
                        .arrival(offset: 0)
                }
                if model.showsTypingIndicator {
                    TypingIndicator()
                        .bubble(foreground: AnyShapeStyle(.secondary), background: AnyShapeStyle(.fill.tertiary))
                        .arrival(offset: 6)
                }
                if let error = model.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            }
            .padding()
        }
        // Rebuild the scroll view once history arrives. Otherwise it lays out empty, then the
        // whole history lands at once and the lazy rows stay undrawn until the user scrolls.
        .id(model.hasLoaded)
        .defaultScrollAnchor(.bottom)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .scrollDismissesKeyboard(.interactively)
        .softTopScrollEdge()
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
        // The name beside it is the window title, which has no glass, so glass behind just the avatar looks off.
        .withoutSharedBackground()
        #endif
    }

    private var canSend: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    private var remainingImageSlots: Int { ImageUpload.maxPerMessage - attachments.count }

    /// Whether the draft needs more than one line in the compact layout, or has photos.
    /// Measured against the compact width so expanding (which widens the field) can't flip it back.
    private var isExpanded: Bool {
        if !attachments.isEmpty { return true }
        if draft.contains("\n") { return true }
        let compactTextWidth = composerWidth - (Self.fieldHeight + Self.gap) - Self.textLeading - Self.compactTextTrailing
        return composerWidth > 0 && draftLineWidth > compactTextWidth - 2
    }

    /// The draft as Text would lay it out like the field: a trailing newline still opens a line.
    private var draftForMeasuring: String {
        draft.isEmpty || draft.hasSuffix("\n") ? draft + " " : draft
    }

    /// Compact, it's a + button beside a pill with the send (or stop) button tucked inside its
    /// trailing edge. Once the draft wraps or has photos, the pill grows into a card: the text
    /// spans its width and both buttons sit in a row beneath it. The buttons are the same views
    /// in both layouts, so they glide to their new spots instead of popping.
    private var composer: some View {
        ZStack(alignment: .bottomLeading) {
            VStack(alignment: .leading, spacing: 0) {
                if !attachments.isEmpty {
                    ComposerImageStrip(images: attachments) { image in
                        attachments.removeAll { $0.id == image.id }
                    }
                    .transition(.opacity)
                }
                TextField("Message \(model.name)", text: $draft, axis: .vertical)
                    .lineLimit(1...6)
                    .textFieldStyle(.plain)
                    .focused($composerFocused)
                    .onSubmit(send)
                    // A vertical TextField keeps the height it measured at its old width, so
                    // widening it when the card expands would leave a blank line. Take the
                    // height from a hidden copy of the draft wrapped at the field's current width.
                    .frame(height: draftHeight > 0 ? draftHeight : nil, alignment: .top)
                    .background(alignment: .top) {
                        Text(draftForMeasuring)
                            .lineLimit(6)
                            .fixedSize(horizontal: false, vertical: true)
                            .hidden()
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { draftHeight = $0 }
                    }
                    .padding(.leading, Self.textLeading)
                    .padding(.trailing, isExpanded ? Self.textLeading : Self.compactTextTrailing)
                    .padding(.top, 11)
                    // Expanded, leave room for the row of buttons under the text.
                    .padding(.bottom, isExpanded ? Self.fieldHeight + 2 : 11)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: Self.fieldHeight)
            .overlay(alignment: .bottomTrailing) { actionButton }
            .composerSurface(cornerRadius: Self.fieldHeight / 2)
            .padding(.leading, isExpanded ? 0 : Self.fieldHeight + Self.gap)

            addPhotosButton
        }
        .background {
            // The draft's natural one-line width, to tell when it would wrap in the compact field.
            Text(draft.isEmpty ? " " : draft)
                .lineLimit(1)
                .fixedSize()
                .hidden()
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { draftLineWidth = $0 }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { composerWidth = $0 }
        .animation(.snappy(duration: 0.3), value: isExpanded)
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

    @ViewBuilder
    private var actionButton: some View {
        if model.isRunning {
            composerButton("Stop", systemImage: "stop.fill", action: model.cancelRun)
        } else if canSend {
            composerButton("Send", systemImage: "arrow.up", action: send)
                .keyboardShortcut(.return, modifiers: .command)
        }
    }

    private var addPhotosButton: some View {
        PhotosPicker(
            selection: $pickedPhotos,
            maxSelectionCount: max(remainingImageSlots, 1),
            selectionBehavior: .ordered,
            matching: .images
        ) {
            AddPhotosLabel(isInset: isExpanded, size: Self.fieldHeight, insetSize: Self.fieldHeight - Self.buttonInset * 2)
        }
        .padding(isExpanded ? Self.buttonInset : 0)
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
    private static let gap: CGFloat = 8
    private static let textLeading: CGFloat = 16
    /// Room for the send button inside the compact pill: the text's own padding plus the button.
    private static let compactTextTrailing: CGFloat = 8 + fieldHeight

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

    /// Only once the conversation has loaded, so a chat with history doesn't flash the greeting first.
    private var showsGreeting: Bool {
        model.hasLoaded && model.allItems.isEmpty && !model.isRunning && model.errorMessage == nil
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
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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

#if os(macOS)
private extension ToolbarContent {
    /// Drops the glass capsule macOS 26 draws behind toolbar items.
    @ToolbarContentBuilder
    func withoutSharedBackground() -> some ToolbarContent {
        if #available(macOS 26, *) {
            sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
    }
}
#endif

private extension View {
    /// Liquid Glass where the OS has it, a plain filled field elsewhere.
    @ViewBuilder
    func composerSurface(cornerRadius: CGFloat, isHidden: Bool = false) -> some View {
        if #available(iOS 26, macOS 26, *) {
            // Glass sits behind the field so it doesn't tint the text or the send button.
            background {
                Color.clear
                    .glassEffect(.regular.interactive(), in: .rect(cornerRadius: cornerRadius))
                    .opacity(isHidden ? 0 : 1)
            }
        } else {
            background(.background.secondary.opacity(isHidden ? 0 : 1), in: .rect(cornerRadius: cornerRadius))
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
/// A glass circle beside the field, or a smaller filled one once it moves inside the expanded card.
private struct AddPhotosLabel: View {
    let isInset: Bool
    let size: CGFloat
    let insetSize: CGFloat

    var body: some View {
        let side = isInset ? insetSize : size
        Image(systemName: "plus")
            .font(.system(size: isInset ? 16 : 18, weight: .semibold))
            .foregroundStyle(.primary)
            .frame(width: side, height: side)
            .background {
                Circle().fill(.fill.tertiary).opacity(isInset ? 1 : 0)
            }
            .composerSurface(cornerRadius: side / 2, isHidden: isInset)
            .contentShape(.circle)
    }
}

struct MessageRow: View {
    let item: DisplayItem
    var cachedImage: (String) -> CGImage? = { _ in nil }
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
                        MessageImages(refs: images, cached: cachedImage, load: loadImage)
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
            // One layer, so the photos and the bubble fade in together.
            .compositingGroup()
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
