import Foundation
import HarnessClient
import Observation

@Observable
@MainActor
final class ChatViewModel {
    let chatID: UUID
    private let api: HarnessAPI
    private let onSummaryChange: (ChatSummary) -> Void

    private(set) var savedItems: [DisplayItem] = []
    private(set) var liveItems: [DisplayItem] = []
    private(set) var title = ""
    private(set) var providerID = ""
    private(set) var modelName = ""
    private(set) var isRunning = false
    private(set) var runningToolID: String?
    var errorMessage: String?

    var allItems: [DisplayItem] { savedItems + liveItems }

    private var runID: UUID?
    private var streamTask: Task<Void, Never>?
    private var pendingText = ""
    private var pendingReasoning = ""
    private var flushTask: Task<Void, Never>?
    private var liveCounter = 0

    init(chatID: UUID, api: HarnessAPI, onSummaryChange: @escaping (ChatSummary) -> Void) {
        self.chatID = chatID
        self.api = api
        self.onSummaryChange = onSummaryChange
    }

    func load() async {
        guard streamTask == nil else { return }
        do {
            let detail = try await api.chat(chatID)
            apply(detail.summary)
            if let activeRun = detail.activeRunID {
                let lastUser = detail.items.lastIndex { $0.kind == .user } ?? (detail.items.count - 1)
                savedItems = Array(detail.items.prefix(lastUser + 1))
                liveItems = []
                follow(runID: activeRun)
            } else {
                savedItems = detail.items
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func send(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isRunning else { return }
        errorMessage = nil
        savedItems.append(DisplayItem(id: nextLiveID(), kind: .user, text: text))
        isRunning = true
        Task {
            do {
                let runID = try await api.sendMessage(text, to: chatID)
                follow(runID: runID)
            } catch {
                errorMessage = error.localizedDescription
                isRunning = false
            }
        }
    }

    func switchModel(providerID: String, model: String) {
        guard !isRunning, providerID != self.providerID || model != modelName else { return }
        Task {
            do {
                apply(try await api.changeModel(of: chatID, providerID: providerID, model: model))
            } catch {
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
        streamTask = Task {
            do {
                for try await sequenced in api.events(runID: runID) {
                    handle(sequenced.event)
                }
            } catch {
                errorMessage = error.localizedDescription
            }
            await finishRun()
        }
    }

    private func handle(_ event: RunEvent) {
        switch event {
        case .textDelta(let text):
            pendingText += text
            scheduleFlush()
        case .reasoningDelta(let text):
            pendingReasoning += text
            scheduleFlush()
        case .toolStarted(let name, let summary):
            flush()
            let id = nextLiveID()
            runningToolID = id
            liveItems.append(DisplayItem(id: id, kind: .tool, text: summary, toolName: name))
        case .toolFinished(let name, let result, let isError):
            if let index = liveItems.lastIndex(where: { $0.kind == .tool && $0.toolName == name }) {
                liveItems[index].isError = isError
                if isError { liveItems[index].text = result }
            }
            runningToolID = nil
        case .error(let message):
            flush()
            errorMessage = message
        case .done:
            flush()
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
        appendLive(pendingText, as: .assistant)
        pendingReasoning = ""
        pendingText = ""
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
        if let detail = try? await api.chat(chatID) {
            savedItems = detail.items
            liveItems = []
            apply(detail.summary)
            onSummaryChange(detail.summary)
        } else {
            savedItems += liveItems
            liveItems = []
        }
        isRunning = false
        runningToolID = nil
        runID = nil
        streamTask = nil
    }

    func stopListening() {
        streamTask?.cancel()
    }

    private func apply(_ summary: ChatSummary) {
        title = summary.title
        providerID = summary.providerID
        modelName = summary.model
    }

    private func nextLiveID() -> String {
        liveCounter += 1
        return "live-\(liveCounter)"
    }
}

