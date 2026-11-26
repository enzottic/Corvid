import CorvidShared
import SwiftAgentCore
import XCTest
@testable import CorvidServer

final class DisplayMappingTests: XCTestCase {
    func testToolCallsBecomeToolRowsAndErrorsReplaceTheirText() {
        let messages: [LLMMessage] = [
            .text(role: .user, "Fetch it"),
            LLMMessage(role: .assistant, contentBlocks: [
                .text("On it."),
                .toolUse(id: "call_1", name: "fetch_url", input: ["url": .string("https://example.com")]),
            ]),
            LLMMessage(role: .tool, contentBlocks: [.toolResult(toolUseId: "call_1", content: "HTTP 500", isError: true)]),
            .text(role: .assistant, "That failed."),
        ]

        let items = DisplayMapping.items(from: messages)

        XCTAssertEqual(items.map(\.kind), [.user, .assistant, .tool, .assistant])
        XCTAssertEqual(items[2].toolName, "fetch_url")
        XCTAssertTrue(items[2].isError)
        XCTAssertEqual(items[2].text, "HTTP 500")
    }

    func testIDsAreStableAcrossCalls() {
        let messages: [LLMMessage] = [.text(role: .user, "Hi"), .text(role: .assistant, "Hello")]
        XCTAssertEqual(DisplayMapping.items(from: messages).map(\.id), DisplayMapping.items(from: messages).map(\.id))
    }
}

final class RunTests: XCTestCase {
    func testSubscriberReplaysAfterSequenceThenReceivesLiveEvents() async {
        let run = Run(chatID: UUID())
        await run.publish(.textDelta(text: "a"))
        await run.publish(.textDelta(text: "b"))

        let stream = await run.subscribe(after: 1)
        await run.publish(.textDelta(text: "c"))
        await run.publish(.done)

        var received: [SequencedEvent] = []
        for await event in stream { received.append(event) }

        XCTAssertEqual(received.map(\.seq), [2, 3, 4])
        XCTAssertEqual(received.last?.event, .done)
    }

    func testSubscribingToFinishedRunReplaysAndEnds() async {
        let run = Run(chatID: UUID())
        await run.publish(.textDelta(text: "a"))
        await run.publish(.done)

        var count = 0
        for await _ in await run.subscribe(after: 0) { count += 1 }

        XCTAssertEqual(count, 2)
    }
}

final class ChatStoreTests: XCTestCase {
    func testTitleComesFromFirstLineAndIsTruncated() {
        XCTAssertEqual(ChatStore.title(from: "Plan my week\nwith details"), "Plan my week")
        XCTAssertEqual(ChatStore.title(from: String(repeating: "x", count: 60)).count, 49)
    }

    func testChatsPersistAcrossInstances() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let summary = await ChatStore(directory: directory).create(providerID: "omlx", model: "m")
        await ChatStore(directory: directory).append(.text(role: .user, "Hello"), to: summary.id)

        let reloaded = await ChatStore(directory: directory).get(summary.id)
        XCTAssertEqual(reloaded?.messages.count, 1)
        XCTAssertEqual(reloaded?.summary.title, "Hello")
        XCTAssertEqual(reloaded?.summary.preview, "Hello")
    }
}

final class ChangeModelTests: XCTestCase {
    func testChangingModelKeepsHistoryAndPersists() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ChatStore(directory: directory)
        let summary = await store.create(providerID: "omlx", model: "a")
        await store.append(.text(role: .user, "Hello"), to: summary.id)

        _ = await store.changeModel(of: summary.id, providerID: "ollama", model: "b")

        let reloaded = await ChatStore(directory: directory).get(summary.id)
        XCTAssertEqual(reloaded?.summary.providerID, "ollama")
        XCTAssertEqual(reloaded?.summary.model, "b")
        XCTAssertEqual(reloaded?.messages.count, 1)
    }
}

final class PreviewTests: XCTestCase {
    func testPreviewCollapsesWhitespaceAndSkipsToolMessages() {
        XCTAssertEqual(ChatStore.preview(of: .text(role: .assistant, "Done.\n\n  All good")), "Done. All good")
        XCTAssertNil(ChatStore.preview(of: LLMMessage(role: .assistant, contentBlocks: [.toolUse(id: "1", name: "x", input: [:])])))
        XCTAssertNil(ChatStore.preview(of: LLMMessage(role: .tool, contentBlocks: [.toolResult(toolUseId: "1", content: "r", isError: false)])))
    }
}

final class ReasoningTests: XCTestCase {
    func testReasoningIsStoredBesideItsMessageAndShownBeforeIt() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ChatStore(directory: directory)
        let summary = await store.create(providerID: "omlx", model: "m")
        await store.append(.text(role: .user, "2+2?"), to: summary.id)
        await store.append(.text(role: .assistant, "4"), reasoning: "\nAdd them.\n", to: summary.id)

        let chat = await ChatStore(directory: directory).get(summary.id)
        XCTAssertEqual(chat?.messages.count, 2)
        XCTAssertEqual(chat?.messages[1].textContent, "4")

        let items = DisplayMapping.items(from: chat!.messages, reasoningByMessageIndex: chat!.reasoningByMessageIndex ?? [:])
        XCTAssertEqual(items.map(\.kind), [.user, .reasoning, .assistant])
        XCTAssertEqual(items[1].text, "Add them.")
    }

    func testBlankReasoningIsNotStored() async {
        let store = ChatStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let summary = await store.create(providerID: "omlx", model: "m")
        await store.append(.text(role: .assistant, "Hi"), reasoning: "  \n", to: summary.id)
        let chat = await store.get(summary.id)
        XCTAssertNil(chat?.reasoningByMessageIndex)
    }
}

final class WebSearchParsingTests: XCTestCase {
    func testParsesResultsSkipsAdsAndDecodesRedirects() {
        let html = """
        <a rel="nofollow" class="result__a" href="https://duckduckgo.com/y.js?ad=1">Ad</a>
        <a rel="nofollow" class="result__a" href="https://www.swift.org/">Swift &amp; <b>You</b></a>
        <a class="result__snippet" href="https://www.swift.org/"><b>Swift</b> is a language.</a>
        <a rel="nofollow" class="result__a" href="https://www.swift.org/">Duplicate</a>
        <a rel="nofollow" class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.com%2Fa&amp;rut=x">Example</a>
        """
        let results = WebSearchTool.results(fromHTML: html)
        XCTAssertEqual(results, [
            SearchResult(title: "Swift & You", url: "https://www.swift.org/", snippet: "Swift is a language."),
            SearchResult(title: "Example", url: "https://example.com/a", snippet: ""),
        ])
    }
}

final class MemoryStoreTests: XCTestCase {
    func testRemembersPersistsDedupesAndForgets() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let memory = MemoryStore(directory: directory)
        await memory.remember("Is a Steelers fan")
        await memory.remember("is a steelers fan")
        await memory.remember("Has a crow named Bandit")

        let reloaded = MemoryStore(directory: directory)
        let facts = await reloaded.all()
        XCTAssertEqual(facts.map(\.text), ["Is a Steelers fan", "Has a crow named Bandit"])

        let removed = await reloaded.forget(matching: "crow")
        XCTAssertEqual(removed.map(\.text), ["Has a crow named Bandit"])
        let removedByID = await reloaded.forget(id: facts[0].id)
        XCTAssertTrue(removedByID)
        let remaining = await reloaded.all()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testForgetAllClearsSavedFacts() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let memory = MemoryStore(directory: directory)
        await memory.remember("Likes tea")
        await memory.forgetAll()
        let remaining = await MemoryStore(directory: directory).all()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testPromptListsKnownFacts() {
        let prompt = RunManager.systemPrompt(memories: [MemoryFact(id: UUID(), text: "Has a crow", createdAt: Date())])
        XCTAssertTrue(prompt.contains("- Has a crow"))
        XCTAssertFalse(RunManager.systemPrompt(memories: []).contains("What you know about the user"))
    }
}

final class HistoryWindowTests: XCTestCase {
    private let longText = String(repeating: "word ", count: 400)

    func testKeepsEverythingUnderBudget() {
        let messages: [LLMMessage] = [.text(role: .user, "hi"), .text(role: .assistant, "hey")]
        XCTAssertEqual(HistoryWindow.fit(messages, tokenBudget: 10_000), messages)
    }

    func testDropsOldTurnsAndNeverSplitsAToolCall() {
        let messages: [LLMMessage] = [
            .text(role: .user, longText),
            .text(role: .assistant, longText),
            .text(role: .user, "what time is it?"),
            LLMMessage(role: .assistant, contentBlocks: [.toolUse(id: "t1", name: "current_time", input: [:])]),
            LLMMessage(role: .user, contentBlocks: [.toolResult(toolUseId: "t1", content: longText, isError: false)]),
            .text(role: .assistant, "It's noon."),
            .text(role: .user, "thanks"),
            .text(role: .assistant, "Anytime."),
        ]
        let budget = HistoryWindow.estimatedTokens(messages[4]) + 60
        let kept = HistoryWindow.fit(messages, tokenBudget: budget)
        XCTAssertEqual(kept.first, .text(role: .user, "thanks"))
        XCTAssertEqual(kept.count, 2)
    }

    func testKeepsTheLatestTurnEvenWhenItIsOverBudget() {
        let messages: [LLMMessage] = [.text(role: .user, "old"), .text(role: .user, longText), .text(role: .assistant, longText)]
        let kept = HistoryWindow.fit(messages, tokenBudget: 10)
        XCTAssertEqual(kept.first, .text(role: .user, longText))
    }
}

final class ApprovalTests: XCTestCase {
    func testApprovalWaitsForADecision() async throws {
        let run = Run(chatID: UUID())
        let decision = Task { await run.requestApproval(toolName: "shell", summary: "Run ls") }
        let requestID = try await waitForApprovalRequest(in: run)

        let resolved = await run.resolveApproval(requestID, approved: true)
        XCTAssertTrue(resolved)
        let approved = await decision.value
        XCTAssertTrue(approved)
        let log = await run.log.map(\.event)
        XCTAssertEqual(log.last, .approvalResolved(id: requestID, approved: true))
        let resolvedAgain = await run.resolveApproval(requestID, approved: false)
        XCTAssertFalse(resolvedAgain)
    }

    func testCancellingARunDeniesPendingApprovals() async throws {
        let run = Run(chatID: UUID())
        let decision = Task { await run.requestApproval(toolName: "shell", summary: "Run ls") }
        _ = try await waitForApprovalRequest(in: run)
        await run.cancel()
        let approved = await decision.value
        XCTAssertFalse(approved)
    }

    private func waitForApprovalRequest(in run: Run) async throws -> UUID {
        for _ in 0..<100 {
            for event in await run.log.map(\.event) {
                if case .approvalRequested(let id, _, _) = event { return id }
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("No approval request was published.")
        throw CancellationError()
    }
}

final class ErrorMessageTests: XCTestCase {
    private let provider = ProviderEndpoint(id: "omlx", name: "oMLX", baseURL: URL(string: "http://127.0.0.1:8000/v1")!)

    func testUnreachableProviderNamesItsAddress() {
        let message = RunManager.message(for: URLError(.cannotConnectToHost), provider: provider)
        XCTAssertEqual(message, "Couldn't reach oMLX at http://127.0.0.1:8000/v1. Is it running?")
    }

    func testUnreadableMemoryIsMovedAsideInsteadOfOverwritten() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: directory.appendingPathComponent("memory.json"))

        let memory = MemoryStore(directory: directory)
        await memory.remember("Likes tea")

        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertTrue(names.contains { $0.hasPrefix("memory.unreadable-") })
    }
}

final class ChatManagementTests: XCTestCase {
    func testRenamingAndPinningPersistAndPinnedChatsComeFirst() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ChatStore(directory: directory)
        let older = await store.create(providerID: "omlx", model: "m")
        _ = await store.create(providerID: "omlx", model: "m")

        _ = await store.update(older.id, with: UpdateChatRequest(title: "  Trip plans ", isPinned: true))
        await store.append(.text(role: .user, "Hello"), to: older.id)

        let list = await ChatStore(directory: directory).list()
        XCTAssertEqual(list.first?.id, older.id)
        XCTAssertEqual(list.first?.title, "Trip plans")
        XCTAssertEqual(list.first?.isPinned, true)
    }

    func testChatsSavedBeforePinningExistedStillLoad() throws {
        let json = #"{"id":"6A2F825C-6B8D-406F-8C94-867845D5FBA5","title":"Hi","providerID":"omlx","model":"m","updatedAt":"2026-01-01T00:00:00Z"}"#
        let summary = try JSONDecoder.corvid.decode(ChatSummary.self, from: Data(json.utf8))
        XCTAssertFalse(summary.isPinned)
    }
}
