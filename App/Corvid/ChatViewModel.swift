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

    private(set) var savedItems: [DisplayItem] = []
    private(set) var liveItems: [DisplayItem] = []
    private(set) var name = ""
    private(set) var avatar = AvatarStyle.standard
    private(set) var providerID = ""
    private(set) var modelName = ""
    private(set) var isRunning = false
    private(set) var runningToolID: String?
    private(set) var isTyping = false
    private(set) var isWaitingLong = false
    private(set) var insertedItemCount = 0
    var errorMessage: String?

    var allItems: [DisplayItem] { savedItems + liveItems }
    private(set) var pendingApproval: PendingApproval?
    var showsTypingIndicator: Bool { (isTyping || isWaitingLong) && pendingApproval == nil }

    private var runID: UUID?
    private var streamTask: Task<Void, Never>?
    private var pendingText = ""
    private var pendingReasoning = ""
    private var flushTask: Task<Void, Never>?
    private var quietTimer: Task<Void, Never>?
    private var liveCounter = 0
    private var loadTask: Task<Void, Never>?
    private var modelChangeTask: Task<Void, Never>?

    init(
        personaID: UUID,
        initialPersona: Persona? = nil,
        api: CorvidAPI,
        onPersonaChange: @escaping (Persona) -> Void
    ) {
        self.personaID = personaID
        self.api = api
        self.onPersonaChange = onPersonaChange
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
        do {
            let detail = try await api.persona(personaID)
            // A send may have started while we were fetching; don't clobber it.
            guard streamTask == nil, !isRunning else { return }
            errorMessage = nil
            apply(detail.persona)
            if let activeRun = detail.activeRunID {
                let lastUser = detail.items.lastIndex { $0.kind == .user } ?? (detail.items.count - 1)
                savedItems = Array(detail.items.prefix(lastUser + 1))
                liveItems = []
                follow(runID: activeRun)
            } else {
                savedItems = detail.items
            }
        } catch where !error.isCancellation {
            errorMessage = error.localizedDescription
        } catch {}
    }

    func send(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isRunning else { return }
        errorMessage = nil
        savedItems.append(DisplayItem(id: nextLiveID(), kind: .user, text: text))
        insertedItemCount += 1
        isRunning = true
        let pendingModelChange = modelChangeTask
        Task {
            // Let an in-flight model switch land first so the server doesn't see it mid-run.
            await pendingModelChange?.value
            do {
                let runID = try await api.sendMessage(text, to: personaID)
                follow(runID: runID)
            } catch {
                errorMessage = error.localizedDescription
                isRunning = false
            }
        }
    }

    func switchModel(providerID: String, model: String) {
        guard !isRunning, providerID != self.providerID || model != modelName else { return }
        let previous = (providerID: self.providerID, model: modelName)
        let previousTask = modelChangeTask
        // Optimistic, so the picker reflects the choice immediately.
        self.providerID = providerID
        modelName = model
        errorMessage = nil
        modelChangeTask = Task {
            await previousTask?.value
            do {
                let persona = try await api.updatePersona(personaID, UpdatePersonaRequest(providerID: providerID, model: model))
                apply(persona)
                onPersonaChange(persona)
            } catch {
                self.providerID = previous.providerID
                modelName = previous.model
                errorMessage = error.localizedDescription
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
        restartQuietTimer()
        streamTask = Task {
            do {
                for try await sequenced in api.events(runID: runID) {
                    handle(sequenced.event)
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
        case .toolStarted(let name, let summary):
            flush()
            deliverReply()
            let id = nextLiveID()
            runningToolID = id
            liveItems.append(DisplayItem(id: id, kind: .tool, text: summary, toolName: name))
            insertedItemCount += 1
        case .toolFinished(let name, let result, let isError):
            if let index = liveItems.lastIndex(where: { $0.kind == .tool && $0.toolName == name }) {
                liveItems[index].isError = isError
                if isError { liveItems[index].text = result }
            }
            runningToolID = nil
        case .approvalRequested(let id, let toolName, let summary):
            flush()
            deliverReply()
            pendingApproval = PendingApproval(id: id, toolName: toolName, summary: summary)
        case .approvalResolved(let id, _):
            if pendingApproval?.id == id { pendingApproval = nil }
            restartQuietTimer()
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
        let hasReply = isTyping
        appendLive(pendingText, as: .assistant)
        pendingText = ""
        isTyping = false
        if hasReply { restartQuietTimer() }
    }

    private func restartQuietTimer() {
        quietTimer?.cancel()
        isWaitingLong = false
        guard isRunning else { return }
        quietTimer = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, isRunning else { return }
            isWaitingLong = true
        }
    }

    private func appendLive(_ chunk: String, as kind: DisplayItem.Kind) {
        if let last = liveItems.indices.last, liveItems[last].kind == kind {
            liveItems[last].text += chunk
            return
        }
        let text = String(chunk.drop(while: \.isWhitespace))
        guard !text.isEmpty else { return }
        liveItems.append(DisplayItem(id: nextLiveID(), kind: kind, text: text))
        insertedItemCount += 1
    }

    private func finishRun() async {
        flush()
        deliverReply()
        if let detail = try? await api.persona(personaID) {
            savedItems = detail.items
            liveItems = []
            apply(detail.persona)
            onPersonaChange(detail.persona)
        } else {
            savedItems += liveItems
            liveItems = []
        }
        isRunning = false
        restartQuietTimer()
        runningToolID = nil
        pendingApproval = nil
        runID = nil
        streamTask = nil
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
        providerID = persona.providerID
        modelName = persona.model
    }

    private func nextLiveID() -> String {
        liveCounter += 1
        return "live-\(liveCounter)"
    }
}


extension Error {
    var isCancellation: Bool {
        if self is CancellationError { return true }
        if let urlError = self as? URLError, urlError.code == .cancelled { return true }
        return false
    }
}
