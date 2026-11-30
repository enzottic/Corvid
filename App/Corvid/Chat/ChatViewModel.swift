import CoreGraphics
import Foundation
import CorvidClient
import Observation

struct PendingApproval: Equatable {
    let id: UUID
    let toolName: String
    let summary: String
}

@Observable
@MainActor
final class ChatViewModel {
    let personaID: UUID
    private let api: CorvidAPI
    private let onPersonaChange: (Persona) -> Void
    private let onScheduled: () -> Void

    private(set) var savedItems: [DisplayItem] = []
    private(set) var liveItems: [DisplayItem] = []
    private(set) var name = ""
    private(set) var avatar = AvatarStyle.standard
    private(set) var isRunning = false
    private(set) var runningToolID: String?
    private(set) var isTyping = false
    /// What the persona is doing between replies, e.g. "Searching MagMod softbox".
    /// `nil` means it's just thinking.
    private(set) var activity: String?
    /// Flips once the first fetch of the conversation finishes (successfully or not).
    private(set) var hasLoaded = false
    /// The connection to a running reply dropped and is coming back. The reply carries on on the server.
    private(set) var isReconnecting = false
    var errorMessage: String?

    var allItems: [DisplayItem] { savedItems + liveItems }
    private(set) var pendingApproval: PendingApproval?
    /// Dots only while reply text is actually streaming in.
    var showsTypingIndicator: Bool { isTyping && !isReconnecting && pendingApproval == nil }
    /// Everything else in a run (thinking, tools, a dropped connection) shows what it's doing instead.
    var showsThinkingIndicator: Bool { isRunning && (isReconnecting || !isTyping) && pendingApproval == nil }
    /// The line the thinking indicator shows.
    var indicatorActivity: String? { isReconnecting ? "Reconnecting" : activity }

    private var runID: UUID?
    private var streamTask: Task<Void, Never>?
    private var pendingText = ""
    private var pendingReasoning = ""
    private var flushTask: Task<Void, Never>?
    private var liveCounter = 0
    private var loadTask: Task<Void, Never>?
    /// Decoded message images by ref. Images just sent are stored under local refs.
    private var imageCache: [String: CGImage] = [:]
    /// When each row that arrived while the chat was open was added, so only those animate in.
    @ObservationIgnored private var arrivals: [String: Date] = [:]

    init(
        personaID: UUID,
        initialPersona: Persona? = nil,
        api: CorvidAPI,
        onPersonaChange: @escaping (Persona) -> Void,
        onScheduled: @escaping () -> Void = {}
    ) {
        self.personaID = personaID
        self.api = api
        self.onPersonaChange = onPersonaChange
        self.onScheduled = onScheduled
        if let initialPersona { apply(initialPersona) }
    }

    /// Loads the conversation. The fetch runs in its own task so a view `.task` being
    /// cancelled (e.g. during a navigation push) doesn't abort it.
    func load() async {
        if let loadTask { return await loadTask.value }
        let task = Task { await performLoad() }
        loadTask = task
        await task.value
        loadTask = nil
    }

    private func performLoad() async {
        guard streamTask == nil, !isRunning else { return }
        defer { hasLoaded = true }
        do {
            let detail = try await api.persona(personaID)
            // A send may have started while we were fetching; don't clobber it.
            guard streamTask == nil, !isRunning else { return }
            errorMessage = nil
            apply(detail.persona)
            if let activeRun = detail.activeRunID {
                let lastUser = detail.items.lastIndex { $0.kind == .user } ?? (detail.items.count - 1)
                replaceSavedItems(with: Array(detail.items.prefix(lastUser + 1)))
                liveItems = []
                follow(runID: activeRun)
            } else {
                replaceSavedItems(with: detail.items)
            }
        } catch where !error.isCancellation {
            errorMessage = error.localizedDescription
        } catch {}
    }

    func send(_ text: String, images: [ComposerImage] = []) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !images.isEmpty, !isRunning else { return }
        errorMessage = nil
        let refs = images.map { image in
            let ref = "local-\(image.id.uuidString)"
            imageCache[ref] = image.preview
            return ref
        }
        savedItems.append(DisplayItem(id: nextLiveID(), kind: .user, text: text, images: refs.isEmpty ? nil : refs))
        isRunning = true
        Task {
            do {
                let runID = try await api.sendMessage(text, images: images.map(\.upload), to: personaID)
                follow(runID: runID)
            } catch {
                errorMessage = error.localizedDescription
                isRunning = false
            }
        }
    }

    func cancelRun() {
        guard let runID else { return }
        Task { try? await api.cancelRun(runID) }
    }

    private func follow(runID: UUID) {
        self.runID = runID
        isRunning = true
        activity = nil
        streamTask = Task {
            do {
                for try await update in api.events(runID: runID) {
                    switch update {
                    case .event(let sequenced): handle(sequenced.event)
                    case .reconnecting: isReconnecting = true
                    case .connected: isReconnecting = false
                    }
                }
            } catch where !error.isCancellation {
                errorMessage = error.localizedDescription
            } catch {}
            await finishRun()
        }
    }

    func respondToApproval(approved: Bool) {
        guard let runID, let approval = pendingApproval else { return }
        pendingApproval = nil
        Task {
            do {
                try await api.respondToApproval(approval.id, in: runID, approved: approved)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func handle(_ event: RunEvent) {
        switch event {
        case .textDelta(let text):
            pendingText += text
            isTyping = !pendingText.allSatisfy(\.isWhitespace)
        case .reasoningDelta(let text):
            pendingReasoning += text
            scheduleFlush()
        case .status(let text):
            // An empty status means it's back to thinking.
            activity = text.isEmpty ? nil : text
        case .toolStarted(let name, let summary):
            flush()
            deliverReply()
            let id = nextLiveID()
            runningToolID = id
            liveItems.append(DisplayItem(id: id, kind: .tool, text: summary, toolName: name))
        case .toolFinished(let name, let result, let isError):
            if let index = liveItems.lastIndex(where: { $0.kind == .tool && $0.toolName == name }) {
                liveItems[index].isError = isError
                if isError { liveItems[index].text = result }
            }
            runningToolID = nil
            if isError { activity = nil }
            if !isError, name == "set_reminder" || name == "schedule_task" { onScheduled() }
        case .approvalRequested(let id, let toolName, let summary):
            flush()
            deliverReply()
            pendingApproval = PendingApproval(id: id, toolName: toolName, summary: summary)
        case .approvalResolved(let id, _):
            if pendingApproval?.id == id { pendingApproval = nil }
        case .error(let message):
            flush()
            deliverReply()
            errorMessage = message
        case .done:
            flush()
            deliverReply()
        }
    }

    private func scheduleFlush() {
        guard flushTask == nil else { return }
        flushTask = Task {
            try? await Task.sleep(for: .milliseconds(33))
            flush()
        }
    }

    private func flush() {
        flushTask?.cancel()
        flushTask = nil
        appendLive(pendingReasoning, as: .reasoning)
        pendingReasoning = ""
    }

    private func deliverReply() {
        if isTyping { activity = nil }
        appendLive(pendingText, as: .assistant)
        pendingText = ""
        isTyping = false
    }

    private func appendLive(_ chunk: String, as kind: DisplayItem.Kind) {
        if let last = liveItems.indices.last, liveItems[last].kind == kind {
            liveItems[last].text += chunk
            return
        }
        let text = String(chunk.drop(while: \.isWhitespace))
        guard !text.isEmpty else { return }
        liveItems.append(DisplayItem(id: nextLiveID(), kind: kind, text: text))
    }

    private func finishRun() async {
        flush()
        deliverReply()
        if let detail = try? await api.persona(personaID) {
            replaceSavedItems(with: detail.items)
            liveItems = []
            apply(detail.persona)
            onPersonaChange(detail.persona)
        } else {
            savedItems += liveItems
            liveItems = []
        }
        isRunning = false
        isReconnecting = false
        activity = nil
        runningToolID = nil
        pendingApproval = nil
        runID = nil
        streamTask = nil
    }

    /// The image behind a ref if it's already in memory, such as one just sent from this device.
    func cachedImage(_ ref: String) -> CGImage? { imageCache[ref] }

    /// The image behind a `DisplayItem.images` ref, fetched once and then kept.
    func image(_ ref: String) async -> CGImage? {
        if let cached = imageCache[ref] { return cached }
        guard !ref.hasPrefix("local-"), let data = try? await api.image(ref, of: personaID),
              let image = ImagePrep.decode(data) else { return nil }
        imageCache[ref] = image
        return image
    }

    func stopListening() {
        streamTask?.cancel()
    }

    func update(with persona: Persona) {
        apply(persona)
    }

    func conversationCleared(_ persona: Persona) {
        guard !isRunning else { return }
        savedItems = []
        liveItems = []
        errorMessage = nil
        apply(persona)
    }

    private func apply(_ persona: Persona) {
        name = persona.name
        avatar = persona.avatar
    }

    /// Whether a row was added moments ago, while the chat was open, and should animate in.
    /// Rows from history, or scrolled back into view later, just appear.
    func isArriving(_ id: String) -> Bool {
        guard let date = arrivals[id] else { return false }
        return Date.now.timeIntervalSince(date) < 1
    }

    /// Takes the server's copy of the conversation without disturbing rows already on screen.
    /// Every changed row ID makes SwiftUI tear that row down and build a new one, and a lot of
    /// that at once can leave the lazy stack blank until the next scroll, so a fetch that
    /// matches what's shown changes nothing.
    private func replaceSavedItems(with fetched: [DisplayItem]) {
        let items = keepingOnScreenIDs(fetched)
        if hasLoaded {
            // Anything genuinely new, like a scheduled task's reply, animates in.
            let shown = Set(allItems.map(\.id))
            for item in items where !shown.contains(item.id) { arrivals[item.id] = .now }
        }
        if items != savedItems { savedItems = items }
    }

    /// Server IDs are stable between fetches, but rows shown live during a run (and messages
    /// sent from here) carry local `live-` IDs. Match each fetched row to the on-screen row
    /// it stands for and keep that row's ID, so it isn't rebuilt.
    private func keepingOnScreenIDs(_ fetched: [DisplayItem]) -> [DisplayItem] {
        let onScreen = allItems
        let position = Dictionary(onScreen.indices.map { (onScreen[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
        var result = fetched
        var cursor = 0
        for index in result.indices {
            if let shownAt = position[result[index].id] {
                cursor = max(cursor, shownAt + 1)
                continue
            }
            // The next live row of the same kind. Skipping ahead rather than stopping at the
            // first mismatch means one row the server shows differently (say, reasoning it
            // didn't keep) doesn't cost every row after it its ID.
            guard cursor < onScreen.count,
                  let match = onScreen[cursor...].firstIndex(where: { $0.id.hasPrefix(Self.liveIDPrefix) && $0.kind == result[index].kind })
            else { continue }
            result[index].id = onScreen[match].id
            // Keep showing images already decoded on screen instead of fetching them again.
            if let shown = onScreen[match].images, shown.count == result[index].images?.count {
                result[index].images = shown
            }
            cursor = match + 1
        }
        // Mixing old and new IDs must not produce duplicates; if it would, take the server's.
        return Set(result.map(\.id)).count == result.count ? result : fetched
    }

    private static let liveIDPrefix = "live-"

    /// An ID for a row added on this device, which therefore animates in.
    private func nextLiveID() -> String {
        liveCounter += 1
        let id = "\(Self.liveIDPrefix)\(liveCounter)"
        arrivals[id] = .now
        return id
    }
}


extension Error {
    var isCancellation: Bool {
        if self is CancellationError { return true }
        if let urlError = self as? URLError, urlError.code == .cancelled { return true }
        return false
    }
}
