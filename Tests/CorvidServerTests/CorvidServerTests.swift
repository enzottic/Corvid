import CorvidShared
import SwiftAgentCore
import XCTest
@testable import CorvidServer
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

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

    private static let searchOutput = WebSearchTool.format([
        SearchResult(title: "Swift", url: "https://www.swift.org/", snippet: "A language."),
        SearchResult(title: "Docs", url: "https://docs.example.com/a", snippet: "Reference."),
        SearchResult(title: "Blog", url: "https://blog.example.net/post", snippet: ""),
        SearchResult(title: "Forum", url: "https://forum.example.org/t/1", snippet: ""),
    ])

    private func searchTurn(_ reply: String, fetched: String? = nil) -> [LLMMessage] {
        var messages: [LLMMessage] = [
            .text(role: .user, "Look it up"),
            LLMMessage(role: .assistant, contentBlocks: [.toolUse(id: "s", name: "web_search", input: ["query": .string("swift")])]),
            LLMMessage(role: .tool, contentBlocks: [.toolResult(toolUseId: "s", content: Self.searchOutput, isError: false)]),
        ]
        if let fetched {
            messages += [
                LLMMessage(role: .assistant, contentBlocks: [.toolUse(id: "f", name: "fetch_url", input: ["url": .string(fetched)])]),
                LLMMessage(role: .tool, contentBlocks: [.toolResult(toolUseId: "f", content: "page text", isError: false)]),
            ]
        }
        messages.append(.text(role: .assistant, reply))
        return messages
    }

    func testSearchOutputReadsBackAsResults() {
        XCTAssertEqual(WebSearchTool.results(fromToolOutput: Self.searchOutput).map(\.url), [
            "https://www.swift.org/", "https://docs.example.com/a", "https://blog.example.net/post", "https://forum.example.org/t/1",
        ])
        XCTAssertEqual(WebSearchTool.results(fromToolOutput: "No results found for \"x\"."), [])
    }

    func testReadPagesAndMentionedSitesBecomeSourcesOnTheReply() throws {
        let items = DisplayMapping.items(from: searchTurn("Per swift.org and the forum.example.org thread…", fetched: "https://docs.example.com/a"))
        let sources = try XCTUnwrap(items.last?.sources)
        XCTAssertEqual(sources.map(\.url), ["https://docs.example.com/a", "https://www.swift.org/", "https://forum.example.org/t/1"])
        XCTAssertEqual(sources.first?.title, "Docs")
        XCTAssertEqual(sources.map(\.wasRead), [true, false, false])
    }

    func testUnmentionedResultsFallBackToTheTopFew() throws {
        let sources = try XCTUnwrap(DisplayMapping.items(from: searchTurn("Here's what I found.")).last?.sources)
        XCTAssertEqual(sources.count, SourceCollector.fallbackCount)
    }

    func testSourcesStayWithTheirTurn() {
        let items = DisplayMapping.items(from: searchTurn("Found it.") + [.text(role: .user, "Thanks"), .text(role: .assistant, "Anytime.")])
        XCTAssertNotNil(items.first { $0.text == "Found it." }?.sources)
        XCTAssertNil(items.last?.sources)
    }

    func testSearchResultPagesAreNotSources() {
        XCTAssertTrue(SourceCollector.isSearchPage("https://www.bing.com/search?q=sonos"))
        XCTAssertTrue(SourceCollector.isSearchPage("https://duckduckgo.com/html/?q=sonos"))
        XCTAssertTrue(SourceCollector.isSearchPage("https://www.amazon.com/s?k=Sonos+Beam"))
        XCTAssertFalse(SourceCollector.isSearchPage("https://www.rtings.com/soundbar/reviews/sonos/beam-gen-2"))
        XCTAssertFalse(SourceCollector.isSearchPage("https://www.amazon.com/dp/B0ABC"))
    }

    func testFailedToolCallsAddNoSources() {
        let messages: [LLMMessage] = [
            .text(role: .user, "Look it up"),
            LLMMessage(role: .assistant, contentBlocks: [.toolUse(id: "f", name: "fetch_url", input: ["url": .string("https://example.com")])]),
            LLMMessage(role: .tool, contentBlocks: [.toolResult(toolUseId: "f", content: "HTTP 500", isError: true)]),
            .text(role: .assistant, "That failed."),
        ]
        XCTAssertNil(DisplayMapping.items(from: messages).last?.sources)
    }

    func testIDsAreStableAcrossCalls() {
        let messages: [LLMMessage] = [.text(role: .user, "Hi"), .text(role: .assistant, "Hello")]
        XCTAssertEqual(DisplayMapping.items(from: messages).map(\.id), DisplayMapping.items(from: messages).map(\.id))
    }
}

final class RunTests: XCTestCase {
    func testSubscriberReplaysAfterSequenceThenReceivesLiveEvents() async {
        let run = Run(personaID: UUID())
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
        let run = Run(personaID: UUID())
        await run.publish(.textDelta(text: "a"))
        await run.publish(.done)

        var count = 0
        for await _ in await run.subscribe(after: 0) { count += 1 }

        XCTAssertEqual(count, 2)
    }
}

final class PublicAddressTests: XCTestCase {
    func testPrivateAndLocalAddressesAreRefused() {
        for host in ["127.0.0.1", "localhost", "0.0.0.0", "10.1.2.3", "172.20.0.1", "192.168.1.10", "169.254.169.254",
                     "100.100.100.100", "::1", "[::1]", "fd12:3456::1", "fe80::1", "::ffff:127.0.0.1", "::ffff:10.0.0.1", ""] {
            XCTAssertFalse(PublicAddress.isPublic(host: host), host)
        }
    }

    func testPublicAddressesAreAllowed() {
        for host in ["1.1.1.1", "8.8.8.8", "172.32.0.1", "100.63.255.255", "2606:4700:4700::1111", "::ffff:1.1.1.1"] {
            XCTAssertTrue(PublicAddress.isPublic(host: host), host)
        }
    }

    func testRedirectsOnlyGoToPublicWebAddresses() {
        XCTAssertTrue(PublicRedirectsOnly.allows(URLRequest(url: URL(string: "https://1.1.1.1/next")!)))
        XCTAssertFalse(PublicRedirectsOnly.allows(URLRequest(url: URL(string: "http://169.254.169.254/latest/meta-data")!)))
        XCTAssertFalse(PublicRedirectsOnly.allows(URLRequest(url: URL(string: "file:///etc/passwd")!)))
    }

    func testApprovalPushesSayWhatTheyAreAbout() throws {
        let persona = UUID()
        let payload = Notifier.payload(for: PushMessage(
            title: "Ada", subtitle: "Waiting for your OK", body: "Run ls", personaID: persona, kind: .approval
        ))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        XCTAssertEqual(root["kind"] as? String, "approval")
        XCTAssertEqual(root["personaID"] as? String, persona.uuidString)
        let plain = try XCTUnwrap(JSONSerialization.jsonObject(with: Notifier.payload(for: PushMessage(title: "A", body: "B"))) as? [String: Any])
        XCTAssertNil(plain["kind"])
    }

    func testFetchURLRefusesLocalAddressesWithoutConnecting() async {
        do {
            _ = try await FetchURLTool().execute(input: ["url": .string("http://127.0.0.1:9/secret")])
            XCTFail("Expected a refusal")
        } catch {
            XCTAssertEqual(error.localizedDescription, FetchURLError.privateAddress("127.0.0.1").localizedDescription)
        }
    }
}

final class UserTimeZoneTests: XCTestCase {
    func testStartsInTheServerZoneThenKeepsTheOneTheAppSends() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let zone = UserTimeZone(directory: directory)
        XCTAssertEqual(zone.current, .current)

        let other = TimeZone.current.identifier == "Pacific/Auckland" ? "America/Chicago" : "Pacific/Auckland"
        XCTAssertEqual(zone.update(other)?.identifier, other)
        XCTAssertNil(zone.update(other), "same zone again isn't a change")
        XCTAssertNil(zone.update("Not/A_Zone"))
        XCTAssertEqual(zone.calendar.timeZone.identifier, other)
        XCTAssertEqual(UserTimeZone(directory: directory).current.identifier, other, "saved across restarts")
    }

    func testPromptAndClockUseTheUsersZone() async throws {
        let zone = TimeZone(identifier: "Pacific/Auckland")!
        let persona = Persona(id: UUID(), name: "A", providerID: "p", model: "m", updatedAt: Date())
        let prompt = PersonaPrompt.build(persona: persona, memories: [], timeZone: zone)
        XCTAssertTrue(prompt.contains("Pacific/Auckland"))
        // Midnight UTC on 1 January 1970 was noon in Auckland.
        let stamped = PersonaPrompt.stampingTime(.text(role: .user, "Hi"), timeZone: zone, now: Date(timeIntervalSince1970: 0))
        XCTAssertTrue(stamped.textContent.hasPrefix("Hi"))
        XCTAssertTrue(stamped.textContent.contains("12:00"), stamped.textContent)

        let clock = CurrentTimeTool(timeZone: UserTimeZone(fixed: zone))
        let answer = try await clock.execute(input: [:])
        XCTAssertTrue(answer.contains("GMT+1") || answer.contains("NZ"), answer)
    }
}

final class EventStreamTests: XCTestCase {
    func testSendsHeartbeatsWhileRunIsQuietThenEndsWithRun() async {
        let run = Run(personaID: UUID())
        await run.publish(.textDelta(text: "a"))
        let body = EventStream.body(await run.subscribe(after: 0), heartbeat: .milliseconds(20))
        Task {
            try? await Task.sleep(for: .milliseconds(120))
            await run.publish(.done)
        }

        var chunks: [String] = []
        for await buffer in body { chunks.append(String(buffer: buffer)) }

        XCTAssertTrue(chunks.first?.hasPrefix("id: 1\ndata: ") ?? false)
        XCTAssertTrue(chunks.last?.hasPrefix("id: 2\ndata: ") ?? false)
        XCTAssertGreaterThanOrEqual(chunks.filter { $0 == EventStream.heartbeatLine }.count, 2)
    }
}

final class PersonaStoreTests: XCTestCase {
    private func makeStore() -> (PersonaStore, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return (PersonaStore(directory: directory), directory)
    }

    func testPersonasPersistAcrossInstancesAndKeepTheirName() async throws {
        let (store, directory) = makeStore()
        let persona = try await store.create(
            CreatePersonaRequest(name: "  Ada ", instructions: " A programmer. \n", disabledCapabilities: [.web]),
            providerID: "omlx", model: "m"
        )
        await PersonaStore(directory: directory).append(.text(role: .user, "Hello"), to: persona.id)

        let reloaded = await PersonaStore(directory: directory).get(persona.id)
        XCTAssertEqual(reloaded?.messages.count, 1)
        XCTAssertEqual(reloaded?.persona.name, "Ada")
        XCTAssertEqual(reloaded?.persona.instructions, "A programmer.")
        XCTAssertEqual(reloaded?.persona.disabledCapabilities, [.web])
        XCTAssertEqual(reloaded?.persona.preview, "Hello")
    }

    func testImportsJSONPersonasOnceAndMovesThemAside() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = directory.appendingPathComponent("personas", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let persona = Persona(id: UUID(), name: "Ada", instructions: "", avatar: .standard, providerID: "omlx", model: "m",
                              disabledCapabilities: [], enabledCapabilities: [], updatedAt: Date())
        let old = StoredPersona(
            persona: persona,
            messages: [.text(role: .user, "2+2?"), .text(role: .assistant, "4"), .text(role: .user, "Thanks")],
            reasoningByMessageIndex: [1: "Add them."], summary: "Did maths.", summarizedThrough: 2
        )
        try JSONEncoder.corvid.encode(old).write(to: folder.appendingPathComponent("\(persona.id.uuidString).json"))
        try Data("not json".utf8).write(to: folder.appendingPathComponent("broken.json"))

        let store = PersonaStore(directory: directory)
        let imported = await store.get(persona.id)
        XCTAssertEqual(imported?.messages, old.messages)
        XCTAssertEqual(imported?.reasoningByMessageIndex, [1: "Add them."])
        XCTAssertEqual(imported?.summary, "Did maths.")
        XCTAssertEqual(imported?.historyStart, 2)
        // The imported file is moved aside; one that couldn't be read stays put.
        let moved = directory.appendingPathComponent("personas-imported/\(persona.id.uuidString).json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["broken.json"])

        // Later changes survive a restart, and the moved file isn't imported over them.
        await store.append(.text(role: .assistant, "Any time."), to: persona.id)
        try FileManager.default.copyItem(at: moved, to: folder.appendingPathComponent("\(persona.id.uuidString).json"))
        let reloaded = await PersonaStore(directory: directory).get(persona.id)
        XCTAssertEqual(reloaded?.messages.count, 4)
    }

    func testDeletingAPersonaRemovesItsMessagesForGood() async throws {
        let (store, directory) = makeStore()
        let ada = try await store.create(CreatePersonaRequest(name: "Ada"), providerID: "omlx", model: "m")
        let bob = try await store.create(CreatePersonaRequest(name: "Bob"), providerID: "omlx", model: "m")
        await store.append(.text(role: .user, "Hi Ada"), to: ada.id)
        await store.append(.text(role: .user, "Hi Bob"), to: bob.id)
        await store.delete(ada.id)

        let reloaded = PersonaStore(directory: directory)
        let adaAfter = await reloaded.get(ada.id)
        let bobAfter = await reloaded.get(bob.id)
        XCTAssertNil(adaAfter)
        XCTAssertEqual(bobAfter?.messages, [.text(role: .user, "Hi Bob")])
        var orphans = 0
        try SQLiteDatabase(path: directory.appendingPathComponent(PersonaStore.databaseName).path)
            .query("SELECT COUNT(*) FROM messages WHERE persona_id = ?", [.text(ada.id.uuidString)]) { orphans = $0.int(0) ?? -1 }
        XCTAssertEqual(orphans, 0)
    }

    func testDatabaseAndItsLogAreOnlyReadableByTheirOwner() async throws {
        let (store, directory) = makeStore()
        let persona = try await store.create(CreatePersonaRequest(name: "Ada"), providerID: "omlx", model: "m")
        await store.append(.text(role: .user, "A secret"), to: persona.id)
        let path = directory.appendingPathComponent(PersonaStore.databaseName).path
        for file in [path, path + "-wal", path + "-shm"] {
            let permissions = try FileManager.default.attributesOfItem(atPath: file)[.posixPermissions] as? Int
            XCTAssertEqual(permissions, 0o600, file)
        }
    }

    func testBlankNamesAreRejected() async {
        let (store, _) = makeStore()
        do {
            _ = try await store.create(CreatePersonaRequest(name: "   "), providerID: "omlx", model: "m")
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error as? PersonaStoreError, .emptyName)
        }
    }

    func testUpdatingKeepsHistoryAndIgnoresBlankName() async throws {
        let (store, directory) = makeStore()
        let persona = try await store.create(CreatePersonaRequest(name: "Ada"), providerID: "omlx", model: "a")
        await store.append(.text(role: .user, "Hello"), to: persona.id)

        _ = await store.update(persona.id, with: UpdatePersonaRequest(
            name: " ", instructions: "Terse.", avatar: AvatarStyle(symbol: "book", color: "green"),
            providerID: "ollama", model: "b"
        ))

        let reloaded = await PersonaStore(directory: directory).get(persona.id)
        XCTAssertEqual(reloaded?.persona.name, "Ada")
        XCTAssertEqual(reloaded?.persona.instructions, "Terse.")
        XCTAssertEqual(reloaded?.persona.avatar.symbol, "book")
        XCTAssertEqual(reloaded?.persona.providerID, "ollama")
        XCTAssertEqual(reloaded?.persona.model, "b")
        XCTAssertEqual(reloaded?.messages.count, 1)
    }

    func testClearingWipesMessagesButKeepsThePersona() async throws {
        let (store, directory) = makeStore()
        let persona = try await store.create(CreatePersonaRequest(name: "Ada"), providerID: "omlx", model: "m")
        await store.append(.text(role: .user, "Hi"), to: persona.id)
        await store.append(.text(role: .assistant, "Hey"), reasoning: "Greet.", to: persona.id)

        _ = await store.clearMessages(of: persona.id)

        let reloaded = await PersonaStore(directory: directory).get(persona.id)
        XCTAssertEqual(reloaded?.persona.name, "Ada")
        XCTAssertEqual(reloaded?.messages.count, 0)
        XCTAssertNil(reloaded?.reasoningByMessageIndex)
        XCTAssertNil(reloaded?.persona.preview)
    }

    func testPinnedPersonasComeFirst() async throws {
        let (store, _) = makeStore()
        let older = try await store.create(CreatePersonaRequest(name: "Old"), providerID: "omlx", model: "m")
        _ = try await store.create(CreatePersonaRequest(name: "New"), providerID: "omlx", model: "m")
        _ = await store.update(older.id, with: UpdatePersonaRequest(isPinned: true))

        let list = await store.list()
        XCTAssertEqual(list.map(\.name), ["Old", "New"])
    }
}

final class PreviewTests: XCTestCase {
    func testPreviewCollapsesWhitespaceAndSkipsToolMessages() {
        XCTAssertEqual(PersonaStore.preview(of: .text(role: .assistant, "Done.\n\n  All good")), "Done. All good")
        XCTAssertEqual(
            PersonaStore.preview(of: .text(role: .assistant, "## Fix\n- Use **`let`** here:\n```swift\nlet x = 1\n```")),
            "Fix Use let here: let x = 1"
        )
        XCTAssertNil(PersonaStore.preview(of: LLMMessage(role: .assistant, contentBlocks: [.toolUse(id: "1", name: "x", input: [:])])))
        XCTAssertNil(PersonaStore.preview(of: LLMMessage(role: .tool, contentBlocks: [.toolResult(toolUseId: "1", content: "r", isError: false)])))
    }
}

final class ReasoningTests: XCTestCase {
    private func makePersona(in store: PersonaStore) async throws -> Persona {
        try await store.create(CreatePersonaRequest(name: "Ada"), providerID: "omlx", model: "m")
    }

    func testReasoningIsStoredBesideItsMessageAndShownBeforeIt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = PersonaStore(directory: directory)
        let persona = try await makePersona(in: store)
        await store.append(.text(role: .user, "2+2?"), to: persona.id)
        await store.append(.text(role: .assistant, "4"), reasoning: "\nAdd them.\n", to: persona.id)

        let stored = await PersonaStore(directory: directory).get(persona.id)
        XCTAssertEqual(stored?.messages.count, 2)
        XCTAssertEqual(stored?.messages[1].textContent, "4")

        let items = DisplayMapping.items(from: stored!.messages, reasoningByMessageIndex: stored!.reasoningByMessageIndex ?? [:])
        XCTAssertEqual(items.map(\.kind), [.user, .reasoning, .assistant])
        XCTAssertEqual(items[1].text, "Add them.")
    }

    func testBlankReasoningIsNotStored() async throws {
        let store = PersonaStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let persona = try await makePersona(in: store)
        await store.append(.text(role: .assistant, "Hi"), reasoning: "  \n", to: persona.id)
        let stored = await store.get(persona.id)
        XCTAssertNil(stored?.reasoningByMessageIndex)
    }
}

final class SearchProviderTests: XCTestCase {
    private func parse(_ provider: any SearchProvider, _ json: String) throws -> [SearchResult] {
        try provider.results(from: Data(json.utf8))
    }

    func testBraveCleansMarkupAndEntities() throws {
        let results = try parse(BraveSearch(), """
        {"web": {"results": [
          {"title": "Swift &amp; You", "url": "https://www.swift.org/", "description": "<strong>Swift</strong> is a language."}
        ]}}
        """)
        XCTAssertEqual(results, [SearchResult(title: "Swift & You", url: "https://www.swift.org/", snippet: "Swift is a language.")])
    }

    func testEachProviderReadsItsOwnShape() throws {
        let expected = [SearchResult(title: "Swift", url: "https://www.swift.org/", snippet: "A language.")]
        XCTAssertEqual(try parse(TavilySearch(), #"{"results": [{"title": "Swift", "url": "https://www.swift.org/", "content": "A language."}]}"#), expected)
        XCTAssertEqual(try parse(ExaSearch(), #"{"results": [{"title": "Swift", "url": "https://www.swift.org/", "text": "A\n  language."}]}"#), expected)
        XCTAssertEqual(try parse(SerperSearch(), #"{"organic": [{"title": "Swift", "link": "https://www.swift.org/", "snippet": "A language."}]}"#), expected)
        XCTAssertEqual(try parse(KagiSearch(), """
        {"data": [
          {"t": 0, "title": "Swift", "url": "https://www.swift.org/", "snippet": "A language."},
          {"t": 1, "list": ["swift tutorial"]}
        ]}
        """), expected)
    }

    func testMissingSectionsMeanNoResults() throws {
        for provider in SearchProviders.all {
            XCTAssertEqual(try parse(provider, "{}"), [], provider.id)
        }
    }

    func testRequestsCarryTheKey() throws {
        let brave = try BraveSearch().request(query: "swift", count: 6, key: "k1")
        XCTAssertEqual(brave.value(forHTTPHeaderField: "X-Subscription-Token"), "k1")
        XCTAssertEqual(brave.url?.query, "count=6&q=swift")
        XCTAssertEqual(try TavilySearch().request(query: "q", count: 6, key: "k2").value(forHTTPHeaderField: "Authorization"), "Bearer k2")
        XCTAssertEqual(try ExaSearch().request(query: "q", count: 6, key: "k3").value(forHTTPHeaderField: "x-api-key"), "k3")
        XCTAssertEqual(try SerperSearch().request(query: "q", count: 6, key: "k4").value(forHTTPHeaderField: "X-API-KEY"), "k4")
        XCTAssertEqual(try KagiSearch().request(query: "q", count: 6, key: "k5").value(forHTTPHeaderField: "Authorization"), "Bot k5")
    }

    func testProviderIDsAreUnique() {
        XCTAssertEqual(Set(SearchProviders.all.map(\.id)).count, SearchProviders.all.count)
    }
}

final class SearchSettingsTests: XCTestCase {
    private func directory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    func testNothingIsActiveUntilAKeyIsSaved() async throws {
        let dir = directory()
        let settings = SearchSettings(directory: dir, environment: [:])
        let before = await settings.activeID
        XCTAssertNil(before)

        try await settings.setKey("  tvly-1 \n", for: "tavily")
        let active = await settings.activeProvider()
        XCTAssertEqual(active?.0.id, "tavily")
        XCTAssertEqual(active?.1, "tvly-1")

        let file = SearchSettings.keyFile(for: "tavily", in: dir)
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o600)
    }

    func testChoiceSurvivesRestartAndFallsBackWhenItsKeyGoes() async throws {
        let dir = directory()
        let settings = SearchSettings(directory: dir, environment: [:])
        try await settings.setKey("b", for: "brave")
        try await settings.setKey("s", for: "serper")
        try await settings.choose("serper")

        let reloaded = SearchSettings(directory: dir, environment: [:])
        let chosen = await reloaded.activeID
        XCTAssertEqual(chosen, "serper")

        try await reloaded.setKey(nil, for: "serper")
        let fallback = await reloaded.activeID
        XCTAssertEqual(fallback, "brave")
    }

    func testRemovedKeyStaysRemovedOverLaunchEnvironment() async throws {
        let dir = directory()
        let env = ["BRAVE_API_KEY": "from-env"]
        let settings = SearchSettings(directory: dir, environment: env)
        let initial = await settings.activeProvider()?.1
        XCTAssertEqual(initial, "from-env")

        try await settings.setKey(nil, for: "brave")
        let reloaded = await SearchSettings(directory: dir, environment: env).activeProvider()
        XCTAssertNil(reloaded)
    }

    func testCantChooseAProviderWithoutAKey() async {
        let settings = SearchSettings(directory: directory(), environment: [:])
        do {
            try await settings.choose("exa")
            XCTFail("Choosing a provider with no key should fail")
        } catch SearchSettings.SettingsError.noKey {
        } catch { XCTFail("\(error)") }
        do {
            try await settings.setKey("x", for: "nope")
            XCTFail("Unknown provider shouldn't accept a key")
        } catch SearchSettings.SettingsError.unknownProvider {
        } catch { XCTFail("\(error)") }
    }

    func testToolExplainsHowToSetUpSearch() async {
        let tool = WebSearchTool(settings: SearchSettings(directory: directory(), environment: [:]))
        do {
            _ = try await tool.execute(input: ["query": .string("swift")])
            XCTFail("Searching with no provider should fail")
        } catch {
            XCTAssertEqual(error as? SearchError, .notConfigured)
        }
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
}

final class UnansweredTurnTests: XCTestCase {
    func testEmptyRepliesAndBackToBackMessagesGetANote() {
        let messages: [LLMMessage] = [
            .text(role: .user, "Hi there"),
            .text(role: .user, "Hello?"),
            .text(role: .assistant, "Hey."),
            .text(role: .user, "Reply with a link"),
            LLMMessage(role: .assistant, contentBlocks: []),
            .text(role: .user, "What's a TourBox?"),
        ]
        let repaired = HistoryWindow.closingUnansweredTurns(messages)
        XCTAssertEqual(repaired.map(\.textContent), [
            "Hi there", HistoryWindow.unansweredNote, "Hello?", "Hey.",
            "Reply with a link", HistoryWindow.unansweredNote, "What's a TourBox?",
        ])
        XCTAssertEqual(repaired.last?.role, .user)
    }

    func testAnsweredTurnsAndToolResultsAreLeftAlone() {
        let messages: [LLMMessage] = [
            .text(role: .user, "Look it up"),
            LLMMessage(role: .assistant, contentBlocks: [.toolUse(id: "s", name: "web_search", input: [:])]),
            LLMMessage(role: .tool, contentBlocks: [.toolResult(toolUseId: "s", content: "1. A\nhttps://a.com\n", isError: false)]),
            .text(role: .assistant, "Found it."),
            .text(role: .user, "Thanks"),
        ]
        XCTAssertEqual(HistoryWindow.closingUnansweredTurns(messages).count, messages.count)
    }
}

final class PersonaPromptTests: XCTestCase {
    private struct NamedTool: AgentTool {
        let name: String
        let description = ""
        let inputSchema: JSONObject = [:]
        let safetyLevel: ToolSafetyLevel = .safe
        func execute(input: JSONObject) async throws -> String { "" }
        func humanReadableSummary(for input: JSONObject) -> String { name }
    }

    private func persona(instructions: String = "", disabled: Set<PersonaCapability> = []) -> Persona {
        Persona(id: UUID(), name: "Ada", instructions: instructions, providerID: "omlx", model: "m",
                disabledCapabilities: disabled, updatedAt: Date())
    }

    private let fact = MemoryFact(id: UUID(), text: "Has a crow", createdAt: Date())

    func testInstructionsComeFirstAndHarnessRulesFollow() {
        let prompt = PersonaPrompt.build(persona: persona(instructions: "A Rust expert."), memories: [fact])
        XCTAssertTrue(prompt.hasPrefix("You are Ada"))
        XCTAssertTrue(prompt.contains("A Rust expert."))
        XCTAssertTrue(prompt.contains("never invent tool results"))
        XCTAssertTrue(prompt.contains("web_search"))
        XCTAssertTrue(prompt.contains("- Has a crow"))
        XCTAssertFalse(prompt.contains("Current date and time"), "the time is on the latest message, so the prompt caches")
    }

    func testPromptIsTheSameFromMinuteToMinute() {
        let p = persona(instructions: "A Rust expert.")
        XCTAssertEqual(PersonaPrompt.build(persona: p, memories: [fact]), PersonaPrompt.build(persona: p, memories: [fact]))
    }

    func testBlankInstructionsFallBackToTheDefault() {
        XCTAssertTrue(PersonaPrompt.build(persona: persona(), memories: []).contains(PersonaPrompt.defaultInstructions))
        XCTAssertFalse(PersonaPrompt.build(persona: persona(), memories: []).contains("What you know about the user"))
    }

    func testDisabledCapabilitiesLeaveThePromptAndToolList() {
        let restricted = persona(disabled: [.web, .memory])
        let prompt = PersonaPrompt.build(persona: restricted, memories: [fact])
        XCTAssertFalse(prompt.contains("web_search"))
        XCTAssertFalse(prompt.contains("Has a crow"))

        let tools = ["current_time", "web_search", "fetch_url", "remember", "forget", "other"].map { NamedTool(name: $0) }
        XCTAssertEqual(PersonaPrompt.tools(tools, for: restricted).map(\.name), ["current_time", "other"])
        XCTAssertEqual(PersonaPrompt.tools(tools, for: persona()).count, tools.count)
    }

    func testComputerIsOffUntilTurnedOn() {
        let tools = ["current_time", "read_file", "run_command"].map { NamedTool(name: $0) }
        XCTAssertEqual(PersonaPrompt.tools(tools, for: persona()).map(\.name), ["current_time"])
        XCTAssertFalse(PersonaPrompt.build(persona: persona(), memories: []).contains("run_command"))

        var trusted = persona()
        trusted.enabledCapabilities = [.computer]
        XCTAssertEqual(PersonaPrompt.tools(tools, for: trusted).count, 3)
        XCTAssertTrue(PersonaPrompt.build(persona: trusted, memories: []).contains("approves every edit"))
    }

    func testPersonasSavedBeforeOptInCapabilitiesStillLoad() throws {
        let saved = Data(#"{"id":"\#(UUID().uuidString)","name":"Ada","instructions":"","avatar":{"symbol":"sparkle","color":"purple"},"providerID":"omlx","model":"m","disabledCapabilities":["web"],"updatedAt":"2026-01-01T00:00:00Z","isPinned":false}"#.utf8)
        let decoded = try JSONDecoder.corvid.decode(Persona.self, from: saved)
        XCTAssertEqual(decoded.enabledCapabilities, [])
        XCTAssertFalse(decoded.allows(.computer))
        XCTAssertFalse(decoded.allows(.web))
        XCTAssertTrue(decoded.allows(.clock))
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

    func testEarlierToolResultsAreCutShort() {
        let long = String(repeating: "x", count: HistoryWindow.maxOldToolResultCharacters * 3)
        let messages: [LLMMessage] = [
            .text(role: .user, longText),
            LLMMessage(role: .tool, contentBlocks: [
                .toolResult(toolUseId: "a", content: long, isError: false),
                .toolResult(toolUseId: "b", content: "short", isError: true),
            ]),
        ]
        let clipped = HistoryWindow.clippingToolResults(messages)
        XCTAssertEqual(clipped[0], messages[0], "only tool results are cut")
        guard case .toolResult(let id, let content, let isError) = clipped[1].contentBlocks[0] else { return XCTFail() }
        XCTAssertEqual(id, "a")
        XCTAssertFalse(isError)
        XCTAssertTrue(content.hasPrefix(String(long.prefix(HistoryWindow.maxOldToolResultCharacters))))
        XCTAssertLessThan(content.count, HistoryWindow.maxOldToolResultCharacters + 200)
        XCTAssertEqual(clipped[1].contentBlocks[1], messages[1].contentBlocks[1])
        XCTAssertEqual(HistoryWindow.clippingToolResults(messages), clipped, "the same history always clips the same way")
    }
}

final class TokenCostTests: XCTestCase {
    func testHostedProvidersGetATighterHistoryBudget() {
        let config = ServerConfig.fromEnvironment([:])
        let openRouter = config.providers.first { $0.id == "openrouter" }!
        let ollama = config.providers.first { $0.id == "ollama" }!
        XCTAssertEqual(config.historyTokenBudget(for: openRouter), ServerConfig.hostedHistoryTokenBudget)
        XCTAssertEqual(config.historyTokenBudget(for: ollama), ServerConfig.localHistoryTokenBudget)

        let overridden = ServerConfig.fromEnvironment(["CORVID_HISTORY_TOKENS": "5000"])
        XCTAssertEqual(overridden.historyTokenBudget(for: openRouter), 5000)
        XCTAssertEqual(overridden.historyTokenBudget(for: ollama), 5000)
    }

    func testOpenRouterAsksForUsageAndLowThinking() {
        let config = ServerConfig.fromEnvironment([:])
        XCTAssertEqual(config.reasoningEffort, "low")
        XCTAssertNil(ServerConfig.fromEnvironment(["CORVID_REASONING_EFFORT": "default"]).reasoningEffort)

        let openRouter = config.providers.first { $0.id == "openrouter" }!
        let body = ProviderFactory.extraBody(for: openRouter, reasoningEffort: "low")
        XCTAssertEqual(body["usage"], .object(["include": .bool(true)]))
        XCTAssertEqual(body["reasoning"], .object(["effort": .string("low")]))
        XCTAssertNil(ProviderFactory.extraBody(for: openRouter, reasoningEffort: nil)["reasoning"])

        let ollama = config.providers.first { $0.id == "ollama" }!
        XCTAssertEqual(ProviderFactory.extraBody(for: ollama, reasoningEffort: "low"), [:], "local servers get the plain request")
    }

    func testUsageTallyAddsUpCalls() {
        var tally = UsageTally()
        tally.add(LLMUsage(inputTokens: 40_000, outputTokens: 300, cachedInputTokens: 38_000, reasoningTokens: 200, cost: 0.01))
        tally.add(LLMUsage(inputTokens: 1_230, outputTokens: 12, cost: 0.002))
        XCTAssertEqual(tally.calls, 2)
        XCTAssertEqual(tally.total.inputTokens, 41_230)
        XCTAssertEqual(tally.total.cachedInputTokens, 38_000)
        XCTAssertEqual(UsageTally.describe(tally.total), "in 41,230 (38,000 cached) · out 312 (200 thinking) · $0.0120")
    }
}

final class ApprovalTests: XCTestCase {
    func testApprovalWaitsForADecision() async throws {
        let run = Run(personaID: UUID())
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
        let run = Run(personaID: UUID())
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

final class SummaryTests: XCTestCase {
    private let longText = String(repeating: "word ", count: 400)

    private func conversation(turns: Int) -> [LLMMessage] {
        (0..<turns).flatMap { index -> [LLMMessage] in
            [.text(role: .user, "Question \(index) \(longText)"), .text(role: .assistant, "Answer \(index)")]
        }
    }

    func testNoCutWhileTheWindowFits() {
        let messages = conversation(turns: 2)
        XCTAssertNil(HistoryWindow.compactionCut(messages, from: 0, tokenBudget: 100_000))
    }

    func testCutLandsOnATurnStartAndLeavesRoomToGrow() throws {
        let messages = conversation(turns: 8)
        let perTurn = HistoryWindow.estimatedTokens(messages[0]) + HistoryWindow.estimatedTokens(messages[1])
        let budget = perTurn * 6
        let cut = try XCTUnwrap(HistoryWindow.compactionCut(messages, from: 0, tokenBudget: budget))
        XCTAssertEqual(messages[cut].role, .user)
        let remaining = messages[cut...].reduce(0) { $0 + HistoryWindow.estimatedTokens($1) }
        XCTAssertLessThanOrEqual(remaining, Int(Double(budget) * 0.75))
        XCTAssertNil(HistoryWindow.compactionCut(messages, from: cut, tokenBudget: budget))
    }

    func testSummaryIsSavedOnlyIfTheConversationDidNotChange() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = PersonaStore(directory: directory)
        let persona = try await store.create(CreatePersonaRequest(name: "Ada"), providerID: "omlx", model: "m")
        for message in conversation(turns: 3) { await store.append(message, to: persona.id) }

        let applied = await store.applySummary("Talked about questions 0-1.", through: 4, replacing: 0, to: persona.id)
        XCTAssertTrue(applied)
        let stale = await store.applySummary("Stale.", through: 6, replacing: 0, to: persona.id)
        XCTAssertFalse(stale)

        let reloaded = await PersonaStore(directory: directory).get(persona.id)
        XCTAssertEqual(reloaded?.summary, "Talked about questions 0-1.")
        XCTAssertEqual(reloaded?.historyStart, 4)

        _ = await store.clearMessages(of: persona.id)
        let cleared = await store.get(persona.id)
        XCTAssertNil(cleared?.summary)
        XCTAssertEqual(cleared?.historyStart, 0)
        let afterClear = await store.applySummary("Late.", through: 4, replacing: 4, to: persona.id)
        XCTAssertFalse(afterClear)
    }

    func testTranscriptNamesSpeakersAndClipsToolResults() {
        let messages: [LLMMessage] = [
            .text(role: .user, "What's new?"),
            LLMMessage(role: .assistant, contentBlocks: [.text("One sec."), .toolUse(id: "1", name: "web_search", input: [:])]),
            LLMMessage(role: .tool, contentBlocks: [.toolResult(toolUseId: "1", content: String(repeating: "x", count: 500), isError: false)]),
        ]
        let lines = ConversationSummarizer.transcript(messages, personaName: "Ada").split(separator: "\n")
        XCTAssertEqual(lines[0], "User: What's new?")
        XCTAssertEqual(lines[1], "Ada: One sec.")
        XCTAssertEqual(lines[2], "[Ada used web_search]")
        XCTAssertTrue(lines[3].hasSuffix("…]"))
        XCTAssertLessThan(lines[3].count, 330)
    }

    func testPromptIncludesTheSummary() {
        let persona = Persona(id: UUID(), name: "Ada", providerID: "omlx", model: "m", updatedAt: Date())
        let prompt = PersonaPrompt.build(persona: persona, memories: [], summary: "- The user is learning Rust.")
        XCTAssertTrue(prompt.contains("Summary of earlier parts of this conversation"))
        XCTAssertTrue(prompt.contains("- The user is learning Rust."))
        XCTAssertFalse(PersonaPrompt.build(persona: persona, memories: []).contains("Summary of earlier"))
    }
}

final class ComputerToolTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("corvid-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func path(_ name: String) -> String { folder.appendingPathComponent(name).path }

    func testWriteReadAndEdit() async throws {
        let file = path("notes/todo.txt")
        _ = try await WriteFileTool().execute(input: ["path": .string(file), "content": .string("one\ntwo\nthree")])
        let read = try await ReadFileTool().execute(input: ["path": .string(file)])
        XCTAssertEqual(read, "1\tone\n2\ttwo\n3\tthree\n")

        _ = try await EditFileTool().execute(input: ["path": .string(file), "old_string": .string("two"), "new_string": .string("2")])
        XCTAssertEqual(try String(contentsOfFile: file, encoding: .utf8), "one\n2\nthree")

        let section = try await ReadFileTool().execute(input: ["path": .string(file), "offset": .number(2), "limit": .number(1)])
        XCTAssertTrue(section.hasPrefix("2\t2\n"))
        XCTAssertTrue(section.contains("Use offset 3"))
    }

    func testEditRefusesMissingAndAmbiguousMatches() async throws {
        let file = path("a.txt")
        try "x x".write(toFile: file, atomically: true, encoding: .utf8)
        let edit = EditFileTool()
        do {
            _ = try await edit.execute(input: ["path": .string(file), "old_string": .string("x"), "new_string": .string("y")])
            XCTFail("Expected an ambiguous match")
        } catch ComputerToolError.ambiguousMatch(_, let count) {
            XCTAssertEqual(count, 2)
        }
        do {
            _ = try await edit.execute(input: ["path": .string(file), "old_string": .string("z"), "new_string": .string("y")])
            XCTFail("Expected no match")
        } catch ComputerToolError.matchNotFound {}
        _ = try await edit.execute(input: ["path": .string(file), "old_string": .string("x"), "new_string": .string("y"), "replace_all": .bool(true)])
        XCTAssertEqual(try String(contentsOfFile: file, encoding: .utf8), "y y")
    }

    func testSecretsAndBinariesAreNotReadDirectly() async throws {
        try "TOKEN=1".write(toFile: path(".env"), atomically: true, encoding: .utf8)
        try Data([0, 1, 2]).write(to: URL(fileURLWithPath: path("blob.bin")))
        do {
            _ = try await ReadFileTool().execute(input: ["path": .string(path(".env"))])
            XCTFail("Expected a refusal")
        } catch ComputerToolError.sensitive {}
        do {
            _ = try await ReadFileTool().execute(input: ["path": .string(path("blob.bin"))])
            XCTFail("Expected a refusal")
        } catch ComputerToolError.binary {}
        XCTAssertTrue(ComputerAccess.isSensitive(try ComputerAccess.resolve("~/.ssh/config")))
        XCTAssertFalse(ComputerAccess.isSensitive(try ComputerAccess.resolve("~/Projects/readme.md")))
    }

    func testSymlinksAreResolvedBeforeTheSecretCheck() async throws {
        try "TOKEN=1".write(toFile: path(".env"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: path("innocent.txt"), withDestinationPath: path(".env"))
        do {
            _ = try await ReadFileTool().execute(input: ["path": .string(path("innocent.txt"))])
            XCTFail("Expected a refusal")
        } catch ComputerToolError.sensitive {}
    }

    func testListingShowsFoldersAndSkipsHiddenFiles() async throws {
        try FileManager.default.createDirectory(atPath: path("sub"), withIntermediateDirectories: true)
        try "hi".write(toFile: path("b.txt"), atomically: true, encoding: .utf8)
        try "hi".write(toFile: path(".hidden"), atomically: true, encoding: .utf8)
        let listing = try await ListDirectoryTool().execute(input: ["path": .string(folder.path)])
        XCTAssertTrue(listing.contains("sub/"))
        XCTAssertTrue(listing.contains("b.txt"))
        XCTAssertFalse(listing.contains(".hidden"))
    }

    func testCommandsReportOutputExitCodeAndFolder() async throws {
        let result = try await RunCommandTool().execute(input: [
            "command": .string("pwd; echo oops >&2; exit 3"),
            "working_directory": .string(folder.path),
        ])
        XCTAssertTrue(result.contains(folder.resolvingSymlinksInPath().path))
        XCTAssertTrue(result.contains("oops"))
        XCTAssertTrue(result.hasSuffix("Exit code 3."))
    }

    func testCommandsStopAtTheirTimeout() async throws {
        let started = Date()
        let result = try await RunCommandTool().execute(input: ["command": .string("sleep 30"), "timeout_seconds": .number(1)])
        XCTAssertTrue(result.contains("timed out"))
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    func testApprovalSummariesShowTheExactChange() {
        let command = RunCommandTool().humanReadableSummary(for: ["command": .string("git status"), "working_directory": .string("~/Projects")])
        XCTAssertEqual(command, "Run a command in ~/Projects\ngit status")
        let edit = EditFileTool().humanReadableSummary(for: ["path": .string("~/a.txt"), "old_string": .string("old"), "new_string": .string("new")])
        XCTAssertEqual(edit, "Edit ~/a.txt\n- old\n+ new")
    }
}

// MARK: - Anthropic provider

/// Serves canned SSE streams in order and records each request body.
final class MockAnthropicProtocol: URLProtocol {
    nonisolated(unsafe) static var streams: [String] = []
    nonisolated(unsafe) static var requests: [[String: Any]] = []
    nonisolated(unsafe) static var headers: [[String: String]] = []

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "anthropic.mock" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(buffer, count: count)
            }
            stream.close()
        }
        Self.requests.append((try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:])
        // Lowercased: header names reach a URLProtocol in different case on Linux.
        Self.headers.append(Dictionary((request.allHTTPHeaderFields ?? [:]).map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { $1 }))
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(Self.streams.removeFirst().utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func sse(_ events: [[String: Any]]) -> String {
        events.map { event in
            let data = try! JSONSerialization.data(withJSONObject: event)
            return "event: \(event["type"]!)\ndata: \(String(data: data, encoding: .utf8)!)\n\n"
        }.joined()
    }
}

final class AnthropicProviderTests: XCTestCase {
    override func setUp() {
        URLProtocol.registerClass(MockAnthropicProtocol.self)
        MockAnthropicProtocol.streams = []
        MockAnthropicProtocol.requests = []
        MockAnthropicProtocol.headers = []
    }

    override func tearDown() {
        URLProtocol.unregisterClass(MockAnthropicProtocol.self)
    }

    private func provider(model: String = "claude-opus-5-5") -> AnthropicProvider {
        AnthropicProvider(displayName: "Anthropic", baseURL: URL(string: "https://anthropic.mock")!, apiKey: "test-key", model: model, effort: "high")
    }

    private let toolTurn = MockAnthropicProtocol.sse([
        ["type": "message_start", "message": ["usage": ["input_tokens": 10, "cache_read_input_tokens": 90]]],
        ["type": "content_block_start", "index": 0, "content_block": ["type": "thinking", "thinking": "", "signature": ""]],
        ["type": "content_block_delta", "index": 0, "delta": ["type": "thinking_delta", "thinking": "Check the time."]],
        ["type": "content_block_delta", "index": 0, "delta": ["type": "signature_delta", "signature": "sig-1"]],
        ["type": "content_block_stop", "index": 0],
        ["type": "content_block_start", "index": 1, "content_block": ["type": "text", "text": ""]],
        ["type": "content_block_delta", "index": 1, "delta": ["type": "text_delta", "text": "Let me look."]],
        ["type": "content_block_stop", "index": 1],
        ["type": "content_block_start", "index": 2, "content_block": ["type": "tool_use", "id": "toolu_1", "name": "current_time", "input": [:]]],
        ["type": "content_block_delta", "index": 2, "delta": ["type": "input_json_delta", "partial_json": "{\"zone\":"]],
        ["type": "content_block_delta", "index": 2, "delta": ["type": "input_json_delta", "partial_json": "\"UTC\"}"]],
        ["type": "content_block_stop", "index": 2],
        ["type": "message_delta", "delta": ["stop_reason": "tool_use"], "usage": ["output_tokens": 42]],
        ["type": "message_stop"],
    ])

    private let textTurn = MockAnthropicProtocol.sse([
        ["type": "message_start", "message": ["usage": ["input_tokens": 5]]],
        ["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]],
        ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "It's noon."]],
        ["type": "content_block_stop", "index": 0],
        ["type": "message_delta", "delta": ["stop_reason": "end_turn"], "usage": ["output_tokens": 3]],
    ])

    func testStreamsTextReasoningAndToolCalls() async throws {
        MockAnthropicProtocol.streams = [toolTurn]
        var text = "", reasoning = ""
        let response = try await provider().sendMessage(
            system: "Be brief.", messages: [.text(role: .user, "What time is it?")], tools: [],
            onTextDelta: { text += $0 }, onReasoningDelta: { reasoning += $0 }
        )

        XCTAssertEqual(text, "Let me look.")
        XCTAssertEqual(reasoning, "Check the time.")
        XCTAssertEqual(response.stopReason, .toolUse)
        XCTAssertEqual(response.contentBlocks, [
            .text("Let me look."),
            .toolUse(id: "toolu_1", name: "current_time", input: ["zone": .string("UTC")]),
        ])
        XCTAssertEqual(response.usage?.inputTokens, 100)
        XCTAssertEqual(response.usage?.outputTokens, 42)

        let body = try XCTUnwrap(MockAnthropicProtocol.requests.first)
        XCTAssertEqual(body["model"] as? String, "claude-opus-5-5")
        XCTAssertEqual(body["stream"] as? Bool, true)
        XCTAssertEqual(body["system"] as? String, "Be brief.")
        XCTAssertEqual(body["fallbacks"] as? String, "default")
        XCTAssertEqual((body["thinking"] as? [String: Any])?["type"] as? String, "adaptive")
        XCTAssertEqual((body["output_config"] as? [String: Any])?["effort"] as? String, "high")
        XCTAssertNil(body["temperature"])
        let headers = try XCTUnwrap(MockAnthropicProtocol.headers.first)
        XCTAssertEqual(headers["x-api-key"], "test-key")
        XCTAssertEqual(headers["anthropic-beta"], "server-side-fallback-2026-07-01,thinking-binding-controls-2026-08-01")
    }

    func testReplaysThinkingWithinARun() async throws {
        MockAnthropicProtocol.streams = [toolTurn, textTurn]
        let provider = provider()
        let user = LLMMessage.text(role: .user, "What time is it?")
        let first = try await provider.sendMessage(system: "", messages: [user], tools: [], onTextDelta: { _ in })
        let history = [
            user,
            LLMMessage(role: .assistant, contentBlocks: first.contentBlocks),
            LLMMessage(role: .tool, contentBlocks: [.toolResult(toolUseId: "toolu_1", content: "12:00", isError: false)]),
        ]
        _ = try await provider.sendMessage(system: "", messages: history, tools: [], onTextDelta: { _ in })

        let messages = try XCTUnwrap(MockAnthropicProtocol.requests.last?["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.map { $0["role"] as? String }, ["user", "assistant", "user"])
        let assistant = try XCTUnwrap(messages[1]["content"] as? [[String: Any]])
        XCTAssertEqual(assistant.map { $0["type"] as? String }, ["thinking", "text", "tool_use"])
        XCTAssertEqual(assistant[0]["signature"] as? String, "sig-1")
        let result = try XCTUnwrap((messages[2]["content"] as? [[String: Any]])?.first)
        XCTAssertEqual(result["type"] as? String, "tool_result")
    }

    func testEarlierRunsReplayWithoutThinking() async throws {
        MockAnthropicProtocol.streams = [textTurn]
        let history: [LLMMessage] = [
            .text(role: .user, "Hi"),
            LLMMessage(role: .assistant, contentBlocks: [.text("Hello"), .toolUse(id: "toolu_old", name: "current_time", input: [:])]),
            LLMMessage(role: .tool, contentBlocks: [.toolResult(toolUseId: "toolu_old", content: "9:00", isError: false)]),
            .text(role: .assistant, "It's nine."),
            .text(role: .user, "And now?"),
        ]
        _ = try await provider().sendMessage(system: "", messages: history, tools: [], onTextDelta: { _ in })

        let messages = try XCTUnwrap(MockAnthropicProtocol.requests.last?["messages"] as? [[String: Any]])
        // The tool result and the final user text merge into one user turn so roles alternate.
        XCTAssertEqual(messages.map { $0["role"] as? String }, ["user", "assistant", "user", "assistant", "user"])
        let types = messages.flatMap { ($0["content"] as? [[String: Any]] ?? []).map { $0["type"] as? String } }
        XCTAssertFalse(types.contains("thinking"))
    }

    func testRefusalDropsToolCallsAndSaysSo() async throws {
        MockAnthropicProtocol.streams = [MockAnthropicProtocol.sse([
            ["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]],
            ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "Sure"]],
            ["type": "content_block_stop", "index": 0],
            ["type": "content_block_start", "index": 1, "content_block": ["type": "tool_use", "id": "toolu_2", "name": "run_command", "input": [:]]],
            ["type": "content_block_stop", "index": 1],
            ["type": "message_delta", "delta": ["stop_reason": "refusal"]],
        ])]
        let response = try await provider().sendMessage(system: "", messages: [.text(role: .user, "x")], tools: [], onTextDelta: { _ in })
        XCTAssertEqual(response.stopReason, .endTurn)
        XCTAssertEqual(response.contentBlocks.count, 2)
        XCTAssertEqual(response.contentBlocks.first, .text("Sure"))
    }

    func testMidStreamFallbackKeepsOnlyTextFromTheDeclinedAttempt() async throws {
        MockAnthropicProtocol.streams = [MockAnthropicProtocol.sse([
            ["type": "content_block_start", "index": 0, "content_block": ["type": "thinking", "thinking": "", "signature": "a"]],
            ["type": "content_block_stop", "index": 0],
            ["type": "content_block_start", "index": 1, "content_block": ["type": "text", "text": "Part one. "]],
            ["type": "content_block_stop", "index": 1],
            ["type": "content_block_start", "index": 2, "content_block": ["type": "fallback", "from": ["model": "claude-opus-5-5"], "to": ["model": "claude-opus-4-8"]]],
            ["type": "content_block_stop", "index": 2],
            ["type": "content_block_start", "index": 3, "content_block": ["type": "text", "text": "Part two."]],
            ["type": "content_block_stop", "index": 3],
            ["type": "message_delta", "delta": ["stop_reason": "end_turn"]],
        ])]
        let response = try await provider().sendMessage(system: "", messages: [.text(role: .user, "x")], tools: [], onTextDelta: { _ in })
        XCTAssertEqual(response.contentBlocks, [.text("Part one. "), .text("Part two.")])
    }

    func testOlderModelsGetNoAdaptiveThinkingOrFallbacks() {
        let haiku = ModelCapabilities(model: "claude-haiku-4-5")
        XCTAssertFalse(haiku.adaptiveThinking)
        XCTAssertFalse(haiku.serverFallbacks)
        XCTAssertTrue(haiku.betas.isEmpty)

        let sonnet = ModelCapabilities(model: "claude-sonnet-5-5")
        XCTAssertTrue(sonnet.adaptiveThinking)
        XCTAssertTrue(sonnet.serverFallbacks)

        let newHaiku = ModelCapabilities(model: "claude-haiku-5-5")
        XCTAssertTrue(newHaiku.adaptiveThinking)
        XCTAssertFalse(newHaiku.serverFallbacks)
    }
}

final class ActivityPhraseTests: XCTestCase {
    func testDescribesEachActionInOnePlainPhrase() {
        XCTAssertEqual(DisplayMapping.activity(toolName: "web_search", input: ["query": .string("swift actors")]), "Searching the web")
        XCTAssertEqual(DisplayMapping.activity(toolName: "fetch_url", input: ["url": .string("https://www.example.com/a/b")]),
                       "Reading example.com")
        XCTAssertEqual(DisplayMapping.activity(toolName: "fetch_url", input: [:]), "Reading a web page")
        XCTAssertEqual(DisplayMapping.activity(toolName: "read_file", input: ["path": .string("~/Notes/todo.md")]),
                       "Reading todo.md")
        XCTAssertEqual(DisplayMapping.activity(toolName: "run_command", input: ["command": .string("ls -la\necho hi")]),
                       "Running a command")
        XCTAssertEqual(DisplayMapping.activity(toolName: "remember", input: [:]), "Updating memory")
        XCTAssertEqual(DisplayMapping.activity(toolName: "some_new_tool", input: [:]), "Using some new tool")
    }

    func testClipsLongNames() {
        let phrase = DisplayMapping.activity(toolName: "read_file", input: ["path": .string("~/" + String(repeating: "a", count: 200) + ".md")])
        XCTAssertLessThan(phrase.count, 90)
        XCTAssertTrue(phrase.contains("…"))
    }
}

final class ProviderKeysTests: XCTestCase {
    private func endpoints(envKey: String? = nil) -> [ProviderEndpoint] {
        ServerConfig.fromEnvironment(envKey.map { ["OPENROUTER_API_KEY": $0] } ?? [:]).providers
    }

    func testSetKeyAppliesNowAndSurvivesRestartOwnerOnly() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let keys = ProviderKeys(endpoints: endpoints(), directory: directory)
        let before = await keys.endpoint("openrouter")
        XCTAssertNil(before?.apiKey)

        try await keys.setKey("  sk-or-test \n", for: "openrouter")
        let now = await keys.endpoint("openrouter")
        XCTAssertEqual(now?.apiKey, "sk-or-test")

        let file = ProviderKeys.file(for: "openrouter", in: directory)
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o600)

        let reloaded = await ProviderKeys(endpoints: endpoints(), directory: directory).endpoint("openrouter")
        XCTAssertEqual(reloaded?.apiKey, "sk-or-test")
    }

    func testClearedKeyStaysClearedOverLaunchEnvironment() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let keys = ProviderKeys(endpoints: endpoints(envKey: "from-env"), directory: directory)
        let initial = await keys.endpoint("openrouter")
        XCTAssertEqual(initial?.apiKey, "from-env")

        try await keys.setKey(nil, for: "openrouter")
        let reloaded = await ProviderKeys(endpoints: endpoints(envKey: "from-env"), directory: directory).endpoint("openrouter")
        XCTAssertNil(reloaded?.apiKey)
    }

    func testOnlyHostedProvidersTakeKeys() async {
        let keys = ProviderKeys(endpoints: endpoints(), directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        do {
            try await keys.setKey("x", for: "ollama")
            XCTFail("Ollama shouldn't accept a key")
        } catch ProviderKeys.KeyError.notSettable {
        } catch { XCTFail("\(error)") }
        do {
            try await keys.setKey("x", for: "nope")
            XCTFail("Unknown provider shouldn't accept a key")
        } catch ProviderKeys.KeyError.unknownProvider {
        } catch { XCTFail("\(error)") }
    }
}

final class ReadOnlyCommandTests: XCTestCase {
    private let home = URL(fileURLWithPath: ComputerAccess.home)

    private func readOnly(_ command: String) -> Bool {
        ReadOnlyCommand.isReadOnly(command, in: home)
    }

    func testPlainLookingCommandsRunWithoutApproval() {
        for command in [
            "ls -la", "ls ~/Documents | head -20", "cat README.md", "grep -n 'foo$' notes.txt",
            "git status", "git -C ~/Projects/x log --oneline -5", "git diff HEAD~1 -- src",
            "cd ~/Projects && git branch -a", "find . -name '*.swift' -type f", "wc -l a.txt b.txt; pwd",
            "du -sh ~/Downloads", "which swift || echo none", "sort -n data.txt | head",
        ] {
            XCTAssertTrue(readOnly(command), command)
        }
    }

    func testAnythingThatCouldChangeThingsNeedsApproval() {
        for command in [
            "rm -rf foo", "ls > out.txt", "cat a >> b", "echo $(rm x)", "echo `rm x`", "ls; rm x",
            "ls && touch x", "find . -delete", "find . -exec rm {} +", "sort -o out in", "sort -no out in",
            "git push", "git commit -m x", "git branch -D main", "git tag v1", "git -c core.pager=x log",
            "git diff --output=x", "FOO=1 ls", "sleep 100 &", "sed -i s/a/b/ f", "awk '{print}' f",
            "xargs rm", "tee f", "sort -n data.txt | uniq", "ls | sh", "echo \"$HOME\"", "cat 'unterminated", "", "rg --pre=sh foo",
            "ls (x)", "cat ~/**/id_rsa", "hostname evil",
        ] {
            XCTAssertFalse(readOnly(command), command)
        }
    }

    func testSensitiveFilesStillNeedApproval() {
        for command in [
            "cat ~/.ssh/id_rsa", "cat .env", "cd ~/.ssh && cat config", "head -1 ~/.aws/credentials",
            "grep -r token ~", "rg password", "grep --file=~/.netrc x y", "cat server.pem",
        ] {
            XCTAssertFalse(readOnly(command), command)
        }
        XCTAssertTrue(ReadOnlyCommand.isReadOnly("rg TODO", in: home.appendingPathComponent("Projects")))
    }
}
