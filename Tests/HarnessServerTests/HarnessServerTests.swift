import HarnessShared
import SwiftAgentCore
import XCTest
@testable import HarnessServer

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
