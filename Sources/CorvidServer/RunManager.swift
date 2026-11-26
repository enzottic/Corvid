import Foundation
import CorvidShared
import SwiftAgentCore

actor Run {
    let id: UUID
    let chatID: UUID
    let startedAt = Date()
    private(set) var log: [SequencedEvent] = []
    private(set) var isFinished = false
    private var subscribers: [UUID: AsyncStream<SequencedEvent>.Continuation] = [:]
    private var pendingApprovals: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var task: Task<Void, Never>?
    static let approvalTimeout: Duration = .seconds(600)

    init(id: UUID = UUID(), chatID: UUID) {
        self.id = id
        self.chatID = chatID
    }

    func attach(_ task: Task<Void, Never>) {
        self.task = task
    }

    func cancel() {
        for id in pendingApprovals.keys {
            resolveApproval(id, approved: false)
        }
        task?.cancel()
    }

    func requestApproval(toolName: String, summary: String) async -> Bool {
        let id = UUID()
        publish(.approvalRequested(id: id, toolName: toolName, summary: summary))
        Task { [weak self] in
            try? await Task.sleep(for: Self.approvalTimeout)
            await self?.resolveApproval(id, approved: false)
        }
        return await withCheckedContinuation { continuation in
            pendingApprovals[id] = continuation
        }
    }

    @discardableResult
    func resolveApproval(_ id: UUID, approved: Bool) -> Bool {
        guard let continuation = pendingApprovals.removeValue(forKey: id) else { return false }
        publish(.approvalResolved(id: id, approved: approved))
        continuation.resume(returning: approved)
        return true
    }

    func publish(_ event: RunEvent) {
        guard !isFinished else { return }
        let sequenced = SequencedEvent(seq: log.count + 1, event: event)
        log.append(sequenced)
        for continuation in subscribers.values {
            continuation.yield(sequenced)
        }
        if event == .done {
            isFinished = true
            for continuation in subscribers.values {
                continuation.finish()
            }
            subscribers.removeAll()
        }
    }

    func subscribe(after: Int) -> AsyncStream<SequencedEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: SequencedEvent.self, bufferingPolicy: .unbounded)
        for event in log where event.seq > after {
            continuation.yield(event)
        }
        if isFinished {
            continuation.finish()
            return stream
        }
        let key = UUID()
        subscribers[key] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(key) }
        }
        return stream
    }

    private func removeSubscriber(_ key: UUID) {
        subscribers[key] = nil
    }
}

enum RunError: Error {
    case chatNotFound
    case alreadyRunning(UUID)
    case unknownProvider(String)
}

actor RunManager {
    private let store: ChatStore
    private let config: ServerConfig
    private let tools: [AgentTool]
    private let memory: MemoryStore
    private var runs: [UUID: Run] = [:]
    private var activeRunByChat: [UUID: UUID] = [:]

    init(store: ChatStore, config: ServerConfig, tools: [AgentTool], memory: MemoryStore) {
        self.store = store
        self.config = config
        self.tools = tools
        self.memory = memory
    }

    func run(_ id: UUID) -> Run? {
        runs[id]
    }

    func activeRunID(forChat chatID: UUID) -> UUID? {
        activeRunByChat[chatID]
    }

    func start(chatID: UUID, text: String) async throws -> UUID {
        guard let chat = await store.get(chatID) else { throw RunError.chatNotFound }
        guard let endpoint = config.provider(chat.summary.providerID) else { throw RunError.unknownProvider(chat.summary.providerID) }
        if let existing = activeRunByChat[chatID] { throw RunError.alreadyRunning(existing) }

        pruneFinishedRuns()

        let run = Run(chatID: chatID)
        runs[run.id] = run
        activeRunByChat[chatID] = run.id

        let history = HistoryWindow.fit(chat.messages, tokenBudget: config.historyTokenBudget)
        let loopConfig = AgentLoopConfig(
            provider: ProviderFactory.make(endpoint, model: chat.summary.model, useToolFallback: config.useToolFallback),
            tools: tools,
            buildSystemPrompt: { [memory] in Self.systemPrompt(memories: await memory.all()) },
            confirmationHandler: { [run] toolName, summary in
                await run.requestApproval(toolName: toolName, summary: summary)
            },
            llmCallTimeout: 300
        )

        let store = self.store
        let task = Task {
            // The loop re-emits messageAppended for the history passed in.
            var alreadyStored = history.count
            var pendingReasoning = ""
            let events = runAgentLoop(
                config: loopConfig,
                initialMessages: history + [.text(role: .user, text)],
                onEvent: { _ in }
            )
            for await event in events {
                switch event {
                case .messageAppended(let message):
                    if alreadyStored > 0 {
                        alreadyStored -= 1
                    } else if message.role == .assistant {
                        await store.append(message, reasoning: pendingReasoning, to: chatID)
                        pendingReasoning = ""
                    } else {
                        await store.append(message, to: chatID)
                    }
                case .messageTextDelta(let delta):
                    await run.publish(.textDelta(text: delta))
                case .messageReasoningDelta(let delta):
                    pendingReasoning += delta
                    await run.publish(.reasoningDelta(text: delta))
                case .toolExecutionStart(let name, let input):
                    await run.publish(.toolStarted(name: name, summary: DisplayMapping.argumentSummary(input)))
                case .toolExecutionEnd(let name, let result, let isError):
                    await run.publish(.toolFinished(name: name, result: String(result.prefix(500)), isError: isError))
                case .error(let error):
                    await run.publish(.error(Self.message(for: error, provider: endpoint)))
                default:
                    break
                }
            }
            await run.publish(.done)
            await self.finished(run)
        }
        await run.attach(task)
        return run.id
    }

    static func message(for error: Error, provider: ProviderEndpoint) -> String {
        let offlineCodes: Set<URLError.Code> = [.cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .notConnectedToInternet, .dnsLookupFailed]
        if let urlError = error as? URLError {
            if offlineCodes.contains(urlError.code) {
                return "Couldn't reach \(provider.name) at \(provider.baseURL.absoluteString). Is it running?"
            }
            if urlError.code == .timedOut {
                return "\(provider.name) took too long to respond."
            }
        }
        if case .requestFailed(let status, _, _) = error as? OpenAICompatibleProviderError, status == 404 {
            return "\(provider.name) doesn't have that model loaded. Pick another one or load it first."
        }
        return error.localizedDescription
    }

    func cancel(runID: UUID) async {
        await runs[runID]?.cancel()
    }

    private func finished(_ run: Run) {
        if activeRunByChat[run.chatID] == run.id {
            activeRunByChat[run.chatID] = nil
        }
    }

    private func pruneFinishedRuns() {
        let cutoff = Date().addingTimeInterval(-600)
        for (id, run) in runs where run.startedAt < cutoff && !activeRunByChat.values.contains(id) {
            runs[id] = nil
        }
    }

    static func systemPrompt(memories: [MemoryFact]) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .full
        formatter.timeStyle = .short
        let knownFacts = memories.isEmpty
            ? ""
            : "\nWhat you know about the user:\n" + memories.map { "- \($0.text)" }.joined(separator: "\n") + "\n"
        return """
        You are Corvid, an always-on agent meant to help the user with a variety of tasks.
        Keep replies short: usually one to three sentences. Do not use markdown unless the user asks.
        Sound natural and casual, skip filler and preambles, and ask a quick follow-up if something's unclear.
        Use the available tools when they help you answer accurately; never invent tool results.
        Before you search the web or fetch a page, start your reply with a short casual heads-up like "One sec, checking." so the user knows you're on it.
        Use web_search for anything current or that you're unsure of, then fetch_url if the snippets aren't enough.
        When the user shares something lasting about themselves (preferences, people, pets, plans), save it with remember without making a fuss about it. Use forget when they ask you to drop something.
        \(knownFacts)
        Current date and time: \(formatter.string(from: Date())).
        """
    }
}
