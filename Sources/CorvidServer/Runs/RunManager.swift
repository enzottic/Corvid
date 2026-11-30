import Foundation
import CorvidShared
import SwiftAgentCore

actor Run {
    let id: UUID
    let personaID: UUID
    let startedAt = Date()
    private(set) var log: [SequencedEvent] = []
    private(set) var isFinished = false
    private var subscribers: [UUID: AsyncStream<SequencedEvent>.Continuation] = [:]
    private var pendingApprovals: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var task: Task<Void, Never>?
    static let approvalTimeout: Duration = .seconds(600)

    init(id: UUID = UUID(), personaID: UUID) {
        self.id = id
        self.personaID = personaID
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
    case personaNotFound
    case alreadyRunning(UUID)
    case busy
    case unknownProvider(String)
}

actor RunManager {
    private let store: PersonaStore
    private let config: ServerConfig
    private let keys: ProviderKeys
    private let tools: [AgentTool]
    private let memory: MemoryStore
    private let schedules: ScheduleStore
    private let connectors: ConnectorStore?
    private let timeZone: UserTimeZone
    private let notifier: Notifier?
    private var runs: [UUID: Run] = [:]
    private var activeRunByPersona: [UUID: UUID] = [:]
    private var summarizing: Set<UUID> = []
    /// Personas whose conversation is being written outside a run.
    private var heldPersonas: Set<UUID> = []

    init(store: PersonaStore, config: ServerConfig, keys: ProviderKeys, tools: [AgentTool], memory: MemoryStore,
         schedules: ScheduleStore, connectors: ConnectorStore? = nil, timeZone: UserTimeZone = UserTimeZone(directory: nil),
         notifier: Notifier? = nil) {
        self.store = store
        self.config = config
        self.keys = keys
        self.tools = tools
        self.memory = memory
        self.schedules = schedules
        self.connectors = connectors
        self.timeZone = timeZone
        self.notifier = notifier
    }

    static let connectingNoticeDelay: Duration = .milliseconds(400)

    func run(_ id: UUID) -> Run? {
        runs[id]
    }

    func activeRunID(forPersona personaID: UUID) -> UUID? {
        activeRunByPersona[personaID]
    }

    func start(personaID: UUID, text: String, images: [ImageUpload] = []) async throws -> UUID {
        guard let stored = await store.get(personaID) else { throw RunError.personaNotFound }
        let persona = stored.persona
        guard let endpoint = await keys.endpoint(persona.providerID) else { throw RunError.unknownProvider(persona.providerID) }
        if let existing = activeRunByPersona[personaID] { throw RunError.alreadyRunning(existing) }
        if heldPersonas.contains(personaID) { throw RunError.busy }

        pruneFinishedRuns()

        let run = Run(personaID: personaID)
        runs[run.id] = run
        activeRunByPersona[personaID] = run.id

        let userMessage = LLMMessage(
            role: .user,
            contentBlocks: images.map { .image(mediaType: $0.mediaType, data: $0.data) } + (text.isEmpty ? [] : [.text(text)])
        )
        // Older turns live on in the summary; the window is a safety net if summarizing fell behind.
        // Earlier turns' tool results are cut short: every call of every later run would resend them.
        let history = HistoryWindow.clippingToolResults(Array(stored.messages[stored.historyStart...]))
        let window = HistoryWindow.fit(history, tokenBudget: config.historyTokenBudget(for: endpoint))
        let zone = timeZone.current
        // The time rides on the new message rather than the system prompt, so the prompt and history stay cacheable.
        let stampedMessage = PersonaPrompt.stampingTime(userMessage, timeZone: zone)
        let initialMessages = HistoryWindow.closingUnansweredTurns(window + [stampedMessage])
        let summary = stored.summary
        let provider = ProviderFactory.make(
            endpoint, model: persona.model, useToolFallback: config.useToolFallback,
            effort: config.anthropicEffort, reasoningEffort: config.reasoningEffort
        )
        let baseTools = PersonaPrompt.tools(
            tools + ScheduleTools.make(schedules: schedules, personaID: personaID, calendar: timeZone.calendar), for: persona
        )
        let connectors = self.connectors
        let memory = self.memory
        let notifier = self.notifier

        let store = self.store
        let task = Task {
            // Connected apps can be slow to answer, so their tools load here, after the run has started.
            // Connected apps are shared by every persona.
            var apps: (tools: [AgentTool], connected: [String], unavailable: [String]) = ([], [], [])
            if let connectors, await !connectors.list().connectors.isEmpty {
                // Usually the apps' tools are cached and this is instant, so it only says so when it isn't.
                let notice = Task {
                    try? await Task.sleep(for: Self.connectingNoticeDelay)
                    guard !Task.isCancelled else { return false }
                    await run.publish(.status("Connecting to your apps"))
                    return true
                }
                apps = await connectors.tools()
                notice.cancel()
                // An empty status puts the indicator back to plain thinking.
                if await notice.value { await run.publish(.status("")) }
            }
            // Built once per run: a memory saved mid-run would otherwise change the prompt and void the cache.
            // The model already knows what it just saved.
            let systemPrompt = PersonaPrompt.build(
                persona: persona, memories: await memory.all(), summary: summary,
                connectedApps: apps.connected, unavailableApps: apps.unavailable, timeZone: zone
            )
            let loopConfig = AgentLoopConfig(
                provider: provider,
                tools: baseTools + apps.tools,
                buildSystemPrompt: { systemPrompt },
                confirmationHandler: { [run] toolName, summary in
                    // An approval left waiting is denied after a while, so it reaches the user's phone too.
                    // Sent alongside rather than awaited, so the card shows up in an open chat right away.
                    if let notifier {
                        Task {
                            await notifier.send(PushMessage(
                                title: persona.name, subtitle: "Waiting for your OK", body: summary,
                                personaID: personaID, kind: .approval
                            ))
                        }
                    }
                    return await run.requestApproval(toolName: toolName, summary: summary)
                },
                llmCallTimeout: 300
            )

            // The loop re-emits messageAppended for the history passed in; only the new user message is unsaved.
            var alreadyStored = initialMessages.count - 1
            var pendingReasoning = ""
            // The model sees the time-stamped copy; the conversation keeps what the user sent.
            var unsavedUserMessage: LLMMessage? = userMessage
            var usage = UsageTally()
            let events = runAgentLoop(
                config: loopConfig,
                initialMessages: initialMessages,
                onEvent: { _ in }
            )
            for await event in events {
                switch event {
                case .messageAppended(let message):
                    if alreadyStored > 0 {
                        alreadyStored -= 1
                    } else if message.role == .user, let original = unsavedUserMessage {
                        await store.append(original, to: personaID)
                        unsavedUserMessage = nil
                    } else if message.role == .assistant, message.contentBlocks.isEmpty, pendingReasoning.isEmpty {
                        // A cut-off or empty response; saving it would make the turn look answered-but-blank.
                        continue
                    } else if message.role == .assistant {
                        await store.append(message, reasoning: pendingReasoning, to: personaID)
                        pendingReasoning = ""
                    } else {
                        await store.append(message, to: personaID)
                    }
                case .messageTextDelta(let delta):
                    await run.publish(.textDelta(text: delta))
                case .messageReasoningDelta(let delta):
                    pendingReasoning += delta
                    await run.publish(.reasoningDelta(text: delta))
                case .toolExecutionStart(let name, let input):
                    await run.publish(.status(DisplayMapping.activity(toolName: name, input: input)))
                    await run.publish(.toolStarted(name: name, summary: DisplayMapping.argumentSummary(input)))
                case .toolExecutionEnd(let name, let result, let isError):
                    await run.publish(.toolFinished(name: name, result: String(result.prefix(500)), isError: isError))
                    // Between steps the model is just thinking, so the status line goes back to saying that.
                    await run.publish(.status(""))
                case .usageUpdated(let callUsage):
                    usage.add(callUsage)
                    print("[usage] \(persona.name) · \(persona.model) · call \(usage.calls): \(UsageTally.describe(callUsage))")
                case .error(let error):
                    await run.publish(.error(Self.message(for: error, provider: endpoint)))
                default:
                    break
                }
            }
            if usage.calls > 1 {
                print("[usage] \(persona.name) · \(persona.model) · run total, \(usage.calls) calls: \(UsageTally.describe(usage.total))")
            }
            await run.publish(.done)
            await self.finished(run)
            await self.summarizeIfNeeded(personaID)
        }
        await run.attach(task)
        return run.id
    }

    /// Adds a note and a fixed reply to the conversation without calling the model, as one turn.
    /// Holds the persona like a run does, so a message the user sends meanwhile can't land in between.
    func deliverNote(personaID: UUID, note: String, reply: String) async throws {
        if let existing = activeRunByPersona[personaID] { throw RunError.alreadyRunning(existing) }
        guard heldPersonas.insert(personaID).inserted else { throw RunError.busy }
        defer { heldPersonas.remove(personaID) }
        guard await store.get(personaID) != nil else { throw RunError.personaNotFound }
        await store.append(.text(role: .user, note), to: personaID)
        await store.append(.text(role: .assistant, reply), to: personaID)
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
        if activeRunByPersona[run.personaID] == run.id {
            activeRunByPersona[run.personaID] = nil
        }
    }

    /// Folds turns that no longer fit the history budget into the persona's running summary.
    func summarizeIfNeeded(_ personaID: UUID) async {
        guard !summarizing.contains(personaID),
              let stored = await store.get(personaID),
              let endpoint = await keys.endpoint(stored.persona.providerID)
        else { return }
        let start = stored.historyStart
        // Measured as runs send it, with earlier tool results cut short.
        guard let cut = HistoryWindow.compactionCut(
            HistoryWindow.clippingToolResults(stored.messages), from: start, tokenBudget: config.historyTokenBudget(for: endpoint)
        ) else { return }

        summarizing.insert(personaID)
        defer { summarizing.remove(personaID) }
        let provider = ProviderFactory.make(
            endpoint, model: stored.persona.model, useToolFallback: false,
            effort: config.anthropicEffort, reasoningEffort: config.reasoningEffort
        )
        do {
            guard let summary = try await ConversationSummarizer.summarize(
                provider: provider,
                personaName: stored.persona.name,
                previous: stored.summary,
                messages: Array(stored.messages[start..<cut])
            ) else { return }
            await store.applySummary(summary, through: cut, replacing: start, to: personaID)
        } catch {
            print("WARNING: couldn't summarize older messages for \(stored.persona.name): \(error.localizedDescription)")
        }
    }

    private func pruneFinishedRuns() {
        let cutoff = Date().addingTimeInterval(-600)
        for (id, run) in runs where run.startedAt < cutoff && !activeRunByPersona.values.contains(id) {
            runs[id] = nil
        }
    }
}
