import CorvidShared
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import NIOCore
import SwiftAgentCore
import XCTest
@testable import CorvidServer
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class MCPParsingTests: XCTestCase {
    func testEventStreamMessagesSkipNonDataLinesAndJoinMultilineData() {
        let body = "event: message\r\nid: 1\r\ndata: {\"jsonrpc\":\"2.0\",\r\ndata: \"id\":1,\"result\":{}}\r\n\r\n: ping\n\ndata: {\"id\":2,\"result\":{\"ok\":true}}\n\n"
        let messages = MCPClient.eventStreamMessages(Data(body.utf8))
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0]["id"], .number(1))
        XCTAssertEqual(messages[1]["result"], .object(["ok": .bool(true)]))
    }

    func testToolResultTextKeepsTextAndNotesOtherContent() {
        let result: JSONObject = ["content": .array([
            .object(["type": .string("text"), "text": .string("Found 2 pages")]),
            .object(["type": .string("image"), "data": .string("…"), "mimeType": .string("image/png")]),
            .object(["type": .string("resource_link"), "name": .string("Roadmap"), "uri": .string("notion://page/1")]),
        ])]
        XCTAssertEqual(MCPClient.text(ofToolResult: result), "Found 2 pages\n\n[Image]\n\n[Roadmap: notion://page/1]")
        XCTAssertEqual(MCPClient.text(ofToolResult: ["structuredContent": .object(["n": .number(3)])]), "{\"n\":3}")
        XCTAssertEqual(MCPClient.text(ofToolResult: [:]), "(No output)")
    }

    func testLongToolResultsAreCut() {
        let long = String(repeating: "a", count: MCPClient.maxResultCharacters + 10)
        let text = MCPClient.text(ofToolResult: ["content": .array([.object(["type": .string("text"), "text": .string(long)])])])
        XCTAssertTrue(text.hasSuffix("[Truncated: the result is \(long.count) characters]"))
    }
}

final class OAuthTests: XCTestCase {
    func testChallengeParsing() {
        let header = #"Bearer realm="OAuth", resource_metadata="https://mcp.notion.com/.well-known/oauth-protected-resource/mcp", scope="default""#
        let challenge = OAuth.parseChallenge(header)
        XCTAssertEqual(challenge.resourceMetadata?.absoluteString, "https://mcp.notion.com/.well-known/oauth-protected-resource/mcp")
        XCTAssertEqual(challenge.scope, "default")
        XCTAssertNil(OAuth.parseChallenge("Bearer").resourceMetadata)
    }

    func testResourceMustBeTheMCPServer() {
        let mcp = URL(string: "https://mcp.notion.com/mcp")!
        XCTAssertTrue(OAuth.isResource("https://mcp.notion.com/mcp", for: mcp))
        XCTAssertTrue(OAuth.isResource("https://mcp.notion.com", for: mcp))
        XCTAssertTrue(OAuth.isResource("https://MCP.notion.com/", for: mcp))
        XCTAssertFalse(OAuth.isResource("https://evil.example.com/mcp", for: mcp))
        XCTAssertFalse(OAuth.isResource("https://mcp.notion.com/other", for: mcp))
        XCTAssertFalse(OAuth.isResource("https://mcp.notion.com/mc", for: mcp))
        XCTAssertFalse(OAuth.isResource("http://mcp.notion.com/mcp", for: mcp))
    }

    func testServerCallbackURL() {
        XCTAssertEqual(ConnectorSignIn.serverCallbackURL(for: URL(string: "http://127.0.0.1:8080")!).absoluteString, "http://localhost:8080/oauth/callback")
        XCTAssertEqual(ConnectorSignIn.serverCallbackURL(for: URL(string: "https://mac.tail1.ts.net/")!).absoluteString, "https://mac.tail1.ts.net/oauth/callback")
        XCTAssertEqual(ConnectorSignIn.serverCallbackURL(for: URL(string: "https://host/corvid?x=1")!).absoluteString, "https://host/corvid/oauth/callback")
    }

    func testQueryParsingDecodesPlusAndEscapes() {
        let items = OAuth.parseQuery("code=4%2F0Abc&error_description=The+user+said+no&bad=%zz&empty")
        XCTAssertEqual(items.map(\.name), ["code", "error_description", "bad", "empty"])
        XCTAssertEqual(items.map(\.value), ["4/0Abc", "The user said no", "%zz", ""])
    }

    func testConnectorTypesFromOlderServersDecode() throws {
        let info = try JSONDecoder().decode(ConnectorInfo.self, from: Data(#"{"id":"notion","name":"Notion","url":"https://mcp.notion.com/mcp","status":"connected"}"#.utf8))
        XCTAssertFalse(info.signsInThroughServer)
        let entry = try JSONDecoder().decode(ConnectorCatalogEntry.self, from: Data(#"{"id":"notion","name":"Notion","url":"https://mcp.notion.com/mcp","summary":""}"#.utf8))
        XCTAssertFalse(entry.hasOAuthClient)
        XCTAssertNil(entry.oauthClientSetup)
    }

    func testOldSavedClientsDecode() throws {
        let client = try JSONDecoder().decode(OAuthClient.self, from: Data(#"{"clientID":"a","redirectURI":"corvid://oauth/callback"}"#.utf8))
        XCTAssertFalse(client.isUserProvided)
    }

    func testGoogleAppsAskForTheirOwnScopesAndOfflineAccess() {
        let gmail = ConnectorCatalog.all.first { $0.entry.id == "gmail" }
        XCTAssertEqual(gmail?.entry.url.absoluteString, "https://gmailmcp.googleapis.com/mcp/v1self")
        XCTAssertEqual(gmail?.authorizationParameters["access_type"], "offline")
        XCTAssertTrue(gmail?.requiresSignIn ?? false)
        XCTAssertEqual(gmail?.entry.oauthClientSetup?.group, ConnectorCatalog.all.first { $0.entry.id == "google_drive" }?.entry.oauthClientSetup?.group)
    }

    func testWellKnownURLsTryThePathFirst() {
        XCTAssertEqual(
            OAuth.wellKnownURLs("oauth-protected-resource", for: URL(string: "https://mcp.example.com/v1/mcp?x=1")!).map(\.absoluteString),
            ["https://mcp.example.com/.well-known/oauth-protected-resource/v1/mcp", "https://mcp.example.com/.well-known/oauth-protected-resource"]
        )
        XCTAssertEqual(
            OAuth.wellKnownURLs("oauth-authorization-server", for: URL(string: "https://auth.example.com")!).map(\.absoluteString),
            ["https://auth.example.com/.well-known/oauth-authorization-server"]
        )
    }

    func testPKCEChallengeIsUnpaddedBase64URLOfSHA256() {
        // Worked out separately with Python's hashlib and base64.urlsafe_b64encode.
        XCTAssertEqual(OAuth.challenge(for: "dBjftJeZ4CVP-mJ92K9KmvtXJQKMH1sR4CdZvzrBy6s"), "6EUXChCDE_o67JGdzeI5pr6JaWNyzkUEg5AyDUD9C-U")
        let (verifier, challenge) = OAuth.makePKCE()
        XCTAssertEqual(verifier.count, 43)
        XCTAssertEqual(challenge, OAuth.challenge(for: verifier))
    }

    func testFormEncodingEscapesReservedCharacters() {
        XCTAssertEqual(OAuth.formEncode(["b": "x y&z", "a": "corvid://oauth/callback"]), "a=corvid%3A%2F%2Foauth%2Fcallback&b=x%20y%26z")
    }
}

final class ConnectorNamingTests: XCTestCase {
    func testToolNamesAreSafeForModelAPIs() {
        XCTAssertEqual(MCPTool.toolName(connectorID: "notion", tool: "notion-search"), "notion__notion-search")
        XCTAssertEqual(MCPTool.toolName(connectorID: "wiki", tool: "get page.v2"), "wiki__get_page_v2")
        XCTAssertEqual(MCPTool.toolName(connectorID: "a", tool: String(repeating: "x", count: 100)).count, 64)
    }

    func testSlugs() {
        XCTAssertEqual(ConnectorStore.slug("Notion"), "notion")
        XCTAssertEqual(ConnectorStore.slug("My Team's Wiki!"), "my_team_s_wiki")
        XCTAssertEqual(ConnectorStore.slug("日本"), "app")
    }

    func testPromptMentionsConnectedAndUnavailableApps() {
        let persona = Persona(id: UUID(), name: "A", providerID: "p", model: "m", updatedAt: Date())
        let prompt = PersonaPrompt.build(persona: persona, memories: [], connectedApps: ["Notion"], unavailableApps: ["Wiki"])
        XCTAssertTrue(prompt.contains("connected to the user's Notion."))
        XCTAssertTrue(prompt.contains("Wiki is connected but can't be reached"))
        XCTAssertFalse(PersonaPrompt.build(persona: persona, memories: []).contains("connected to the user's"))
    }

    func testConnectorToolsGetAFriendlyStatus() {
        XCTAssertEqual(DisplayMapping.activity(toolName: "notion__notion-search", input: [:]), "Working in Notion")
    }
}

/// A connected app end to end, against an in-process MCP server that needs OAuth.
final class ConnectorStoreTests: XCTestCase {
    private var server: Task<Void, Error>?
    private var fake: FakeMCPServer!
    private var baseURL: URL!

    override func setUp() async throws {
        fake = FakeMCPServer()
        let (stream, continuation) = AsyncStream<Int>.makeStream()
        let app = Application(
            router: fake.router(),
            configuration: .init(address: .hostname("127.0.0.1", port: 0)),
            onServerRunning: { channel in continuation.yield(channel.localAddress?.port ?? 0) }
        )
        server = Task { try await app.runService() }
        var iterator = stream.makeAsyncIterator()
        let port = await iterator.next() ?? 0
        baseURL = URL(string: "http://127.0.0.1:\(port)")!
        await fake.setOrigin(baseURL)
    }

    override func tearDown() async throws {
        server?.cancel()
    }

    private func makeStore(_ directory: URL) -> ConnectorStore {
        ConnectorStore(directory: directory, catalog: [])
    }

    func testSignInListToolsCallThemAndRefreshTheToken() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeStore(directory)

        let added = try await store.add(AddConnectorRequest(name: "Test Wiki", url: baseURL.appendingPathComponent("mcp")))
        XCTAssertEqual(added.id, "test_wiki")
        XCTAssertEqual(added.status, .needsSignIn)

        let authorize = try await store.startSignIn("test_wiki", redirectURI: ConnectorSignIn.redirectURI)
        let query = URLComponents(url: authorize, resolvingAgainstBaseURL: false)!.queryItems!
        func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
        XCTAssertEqual(authorize.path, "/authorize")
        XCTAssertEqual(value("client_id"), "client-1")
        XCTAssertEqual(value("code_challenge_method"), "S256")
        XCTAssertEqual(value("resource"), baseURL.appendingPathComponent("mcp").absoluteString)
        XCTAssertEqual(value("scope"), "read write")
        await fake.expectChallenge(value("code_challenge")!)

        // A stale or forged state is turned down.
        do {
            _ = try await store.finishSignIn(callbackURL: URL(string: "corvid://oauth/callback?code=the-code&state=nope")!)
            XCTFail("Expected the unknown state to be refused")
        } catch ConnectorError.signInExpired {}

        let signedIn = try await store.finishSignIn(
            callbackURL: URL(string: "corvid://oauth/callback?code=the-code&state=\(value("state")!)")!
        )
        XCTAssertEqual(signedIn.status, .connected)
        XCTAssertEqual(signedIn.toolCount, 2)

        let (tools, connected, unavailable) = await store.tools()
        XCTAssertEqual(connected, ["Test Wiki"])
        XCTAssertEqual(unavailable, [])
        XCTAssertEqual(tools.map(\.name), ["test_wiki__create_page", "test_wiki__search"])
        let search = try XCTUnwrap(tools.first { $0.name == "test_wiki__search" })
        let create = try XCTUnwrap(tools.first { $0.name == "test_wiki__create_page" })
        // Added by URL, so its read-only hints aren't trusted.
        XCTAssertEqual(search.safetyLevel, .needsConfirmation)
        XCTAssertEqual(create.safetyLevel, .needsConfirmation)
        XCTAssertEqual(create.humanReadableSummary(for: ["title": .string("Plans")]), "Test Wiki: Create page (title: Plans)")
        XCTAssertTrue(search.description.hasPrefix("[Test Wiki] "))

        let first = try await search.execute(input: ["query": .string("roadmap")])
        XCTAssertEqual(first, "Results for roadmap")

        // The server stops taking the first token; the store refreshes it and the call goes through.
        await fake.rotateToken()
        let second = try await search.execute(input: ["query": .string("q3")])
        XCTAssertEqual(second, "Results for q3")
        let refreshes = await fake.refreshCount
        XCTAssertEqual(refreshes, 1)

        // Errors from the tool reach the model as errors.
        do {
            _ = try await search.execute(input: ["query": .string("fail")])
            XCTFail("Expected a tool error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Search is down")
        }

        // The sign-in is saved, owner-only, and loads again.
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("connectors.json").path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let reloaded = makeStore(directory)
        let again = await reloaded.tools()
        XCTAssertEqual(again.tools.count, 2)
    }

    func testARevokedSignInShowsAsNeedingSignIn() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeStore(directory)
        _ = try await store.add(AddConnectorRequest(name: "Wiki", url: baseURL.appendingPathComponent("mcp")))
        let authorize = try await store.startSignIn("wiki", redirectURI: ConnectorSignIn.redirectURI)
        let query = URLComponents(url: authorize, resolvingAgainstBaseURL: false)!.queryItems!
        await fake.expectChallenge(query.first { $0.name == "code_challenge" }!.value!)
        let state = query.first { $0.name == "state" }!.value!
        _ = try await store.finishSignIn(callbackURL: URL(string: "corvid://oauth/callback?code=the-code&state=\(state)")!)

        await fake.revokeEverything()
        await fake.rotateToken()
        let (tools, _, _) = await store.tools()
        // Tools were cached at sign-in; the next call finds out.
        let search = try XCTUnwrap(tools.first { $0.name == "wiki__search" })
        do {
            _ = try await search.execute(input: ["query": .string("x")])
            XCTFail("Expected the call to fail")
        } catch {}

        let status = await store.info("wiki")?.status
        XCTAssertEqual(status, .needsSignIn)
        let after = await store.tools()
        XCTAssertEqual(after.unavailable, ["Wiki"])
        XCTAssertEqual(after.connected, [])
    }

    private func signIn(_ store: ConnectorStore, _ id: String) async throws {
        let authorize = try await store.startSignIn(id, redirectURI: ConnectorSignIn.redirectURI)
        let query = URLComponents(url: authorize, resolvingAgainstBaseURL: false)!.queryItems!
        await fake.expectChallenge(query.first { $0.name == "code_challenge" }!.value!)
        let state = query.first { $0.name == "state" }!.value!
        _ = try await store.finishSignIn(callbackURL: URL(string: "corvid://oauth/callback?code=the-code&state=\(state)")!)
    }

    func testCatalogAppsAreTrustedToMarkReadOnlyTools() async throws {
        let entry = ConnectorCatalogEntry(id: "wiki", name: "Wiki", url: baseURL.appendingPathComponent("mcp"), summary: "")
        let store = ConnectorStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), catalog: [CatalogApp(entry: entry)])
        _ = try await store.add(AddConnectorRequest(catalogID: "wiki"))
        try await signIn(store, "wiki")
        let tools = await store.tools().tools
        XCTAssertEqual(tools.first { $0.name == "wiki__search" }?.safetyLevel, .safe)
        XCTAssertEqual(tools.first { $0.name == "wiki__create_page" }?.safetyLevel, .needsConfirmation)
    }

    func testCollidingToolNamesAreMadeUnique() async throws {
        await fake.setOpen(true)
        await fake.addCollidingTools()
        let store = makeStore(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        _ = try await store.add(AddConnectorRequest(name: "Wiki", url: baseURL.appendingPathComponent("mcp")))
        let names = await store.tools().tools.map(\.name)
        XCTAssertEqual(Set(names).count, names.count)
        XCTAssertTrue(names.contains("wiki__get_page"))
        XCTAssertTrue(names.contains("wiki__get_page_2"))
        XCTAssertTrue(names.allSatisfy { $0.count <= 64 })
        XCTAssertEqual(names.filter { $0.hasPrefix("wiki__" + String(repeating: "x", count: 50)) }.count, 2)
    }

    func testAnOldToolListIsUsedRightAwayAndRefreshedForNextTime() async throws {
        await fake.setOpen(true)
        let store = ConnectorStore(
            directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            catalog: [], toolCacheLifetime: 0
        )
        _ = try await store.add(AddConnectorRequest(name: "Wiki", url: baseURL.appendingPathComponent("mcp")))
        let first = await store.tools().tools.map(\.name)
        await fake.addCollidingTools()

        // Past its lifetime, the old list still answers at once…
        let stale = await store.tools().tools.map(\.name)
        XCTAssertEqual(stale, first)
        // …while the new one is fetched in the background for the next message.
        var fresh = stale
        for _ in 0..<50 where fresh == first {
            try await Task.sleep(for: .milliseconds(20))
            fresh = await store.tools().tools.map(\.name)
        }
        XCTAssertTrue(fresh.contains("wiki__get_page_2"))
    }

    func testAFailingTokenServerKeepsTheSignIn() async throws {
        let store = makeStore(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        _ = try await store.add(AddConnectorRequest(name: "Wiki", url: baseURL.appendingPathComponent("mcp")))
        try await signIn(store, "wiki")
        let fetched = await store.tools().tools
        let search = try XCTUnwrap(fetched.first { $0.name == "wiki__search" })

        await fake.setTokenServerDown(true)
        await fake.rotateToken()
        do {
            _ = try await search.execute(input: ["query": .string("x")])
            XCTFail("Expected the call to fail")
        } catch {}
        let status = await store.info("wiki")?.status
        XCTAssertEqual(status, .unavailable)

        // Once the token server is back, the saved refresh token still works.
        await fake.setTokenServerDown(false)
        let result = try await search.execute(input: ["query": .string("back")])
        XCTAssertEqual(result, "Results for back")
    }

    func testABadToolCallLeavesTheAppConnected() async throws {
        await fake.setOpen(true)
        let store = makeStore(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        _ = try await store.add(AddConnectorRequest(name: "Wiki", url: baseURL.appendingPathComponent("mcp")))
        let fetched = await store.tools().tools
        let search = try XCTUnwrap(fetched.first { $0.name == "wiki__search" })
        do {
            _ = try await search.execute(input: ["query": .string("badargs")])
            XCTFail("Expected an invalid-params error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Invalid params")
        }
        let info = await store.info("wiki")
        XCTAssertEqual(info?.status, .connected)
        XCTAssertEqual(info?.toolCount, 2)
    }

    func testConcurrentCallsShareOneSession() async throws {
        await fake.setOpen(true)
        let client = MCPClient(url: baseURL.appendingPathComponent("mcp"))
        async let first = client.listTools()
        async let second = client.listTools()
        _ = try await (first, second)
        let count = await fake.initializeCount
        XCTAssertEqual(count, 1)
    }

    func testEveryConnectedAppIsShared() async throws {
        await fake.setOpen(true)
        let store = makeStore(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        _ = try await store.add(AddConnectorRequest(name: "Wiki", url: baseURL.appendingPathComponent("mcp")))
        _ = try await store.add(AddConnectorRequest(name: "Docs", url: baseURL.appendingPathComponent("mcp")))
        let shared = await store.tools()
        XCTAssertEqual(shared.connected, ["Docs", "Wiki"])
        XCTAssertEqual(shared.tools.map(\.name), ["docs__create_page", "docs__search", "wiki__create_page", "wiki__search"])
    }

    /// Like Google: no self-registration, so the user brings a client, shared by apps in its group.
    func testAppsSignInWithTheUsersOwnClient() async throws {
        await fake.setRegistration(false)
        await fake.setOpen(true) // Like Google, it lists tools without a token, so the probe can't tell.
        let setup = OAuthClientSetup(group: "fake", setupURL: URL(string: "https://example.com/setup")!, instructions: "")
        let mcp = baseURL.appendingPathComponent("mcp")
        let catalog = [
            CatalogApp(entry: ConnectorCatalogEntry(id: "mail", name: "Mail", url: mcp, summary: "", oauthClientSetup: setup),
                       scopes: ["read", "write"], authorizationParameters: ["access_type": "offline"], requiresSignIn: true),
            CatalogApp(entry: ConnectorCatalogEntry(id: "files", name: "Files", url: mcp, summary: "", oauthClientSetup: setup),
                       requiresSignIn: true),
        ]
        let store = ConnectorStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), catalog: catalog)

        do {
            _ = try await store.add(AddConnectorRequest(catalogID: "mail"))
            XCTFail("Expected a client to be asked for")
        } catch ConnectorError.needsOAuthClient {}

        let added = try await store.add(AddConnectorRequest(catalogID: "mail", oauthClientID: " client-1 ", oauthClientSecret: "s3cret"))
        XCTAssertEqual(added.status, .needsSignIn)
        XCTAssertTrue(added.signsInThroughServer)
        let catalogNow = await store.list().catalog
        XCTAssertEqual(catalogNow.map(\.id), ["files"])
        XCTAssertTrue(catalogNow[0].hasOAuthClient)

        await fake.setOpen(false)
        let redirect = "https://corvid.example.ts.net/oauth/callback"
        await fake.expectRedirect(redirect)
        let authorize = try await store.startSignIn("mail", redirectURI: redirect)
        let query = URLComponents(url: authorize, resolvingAgainstBaseURL: false)!.queryItems!
        func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
        XCTAssertEqual(value("client_id"), "client-1")
        XCTAssertEqual(value("redirect_uri"), redirect)
        XCTAssertEqual(value("scope"), "read write")
        XCTAssertEqual(value("access_type"), "offline")
        await fake.expectChallenge(value("code_challenge")!)
        await fake.expectSecret("s3cret")

        let signedIn = try await store.finishSignIn(query: [
            URLQueryItem(name: "state", value: value("state")), URLQueryItem(name: "code", value: "the-code"),
        ])
        XCTAssertEqual(signedIn.status, .connected)

        // The second app in the group reuses the client.
        let files = try await store.add(AddConnectorRequest(catalogID: "files"))
        XCTAssertEqual(files.status, .needsSignIn)
        let filesSignIn = try await store.startSignIn("files", redirectURI: redirect)
        XCTAssertEqual(URLComponents(url: filesSignIn, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "client_id" }?.value, "client-1")
    }

    private func userClientStore() async throws -> ConnectorStore {
        await fake.setRegistration(false)
        let setup = OAuthClientSetup(group: "fake", setupURL: URL(string: "https://example.com/setup")!, instructions: "")
        let mcp = baseURL.appendingPathComponent("mcp")
        let catalog = [
            CatalogApp(entry: ConnectorCatalogEntry(id: "mail", name: "Mail", url: mcp, summary: "", oauthClientSetup: setup), requiresSignIn: true),
            CatalogApp(entry: ConnectorCatalogEntry(id: "files", name: "Files", url: mcp, summary: "", oauthClientSetup: setup), requiresSignIn: true),
        ]
        let store = ConnectorStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), catalog: catalog)
        _ = try await store.add(AddConnectorRequest(catalogID: "mail", oauthClientID: "client-1", oauthClientSecret: "s3cret"))
        await fake.expectSecret("s3cret")
        return store
    }

    func testEachSignInKeepsItsOwnRedirect() async throws {
        let store = try await userClientStore()
        let mac = "http://localhost:8080/oauth/callback"
        let first = try await store.startSignIn("mail", redirectURI: mac)
        // Another device starts one too, with its own address, before the first finishes.
        _ = try await store.startSignIn("mail", redirectURI: "https://mac.tailnet.ts.net/oauth/callback")
        let query = URLComponents(url: first, resolvingAgainstBaseURL: false)!.queryItems!
        await fake.expectChallenge(query.first { $0.name == "code_challenge" }!.value!)
        await fake.expectRedirect(mac)
        let info = try await store.finishSignIn(query: [
            URLQueryItem(name: "state", value: query.first { $0.name == "state" }!.value), URLQueryItem(name: "code", value: "the-code"),
        ])
        XCTAssertEqual(info.status, .connected)
    }

    func testAnotherClientCanReplaceTheSavedOne() async throws {
        let store = try await userClientStore()
        _ = try await store.add(AddConnectorRequest(catalogID: "files", oauthClientID: "client-2"))
        let url = try await store.startSignIn("files", redirectURI: "http://localhost/oauth/callback")
        XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "client_id" }?.value, "client-2")
    }

    func testCallbackRouteFinishesSignInWithoutTheAPIToken() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let connectors = try await userClientStore()
        let config = ServerConfig.fromEnvironment(["CORVID_DATA_DIR": directory.path, "CORVID_TOKEN": "api-token"])
        let personas = PersonaStore(directory: directory)
        let memory = MemoryStore(directory: directory)
        let schedules = ScheduleStore(directory: directory)
        let keys = ProviderKeys(endpoints: config.providers, directory: directory)
        let services = Services(
            config: config, store: personas,
            runs: RunManager(store: personas, config: config, keys: keys, tools: [], memory: memory, schedules: schedules, connectors: connectors),
            memory: memory, keys: keys, search: SearchSettings(directory: directory), schedules: schedules,
            notifier: Notifier(directory: directory, credentials: nil), connectors: connectors
        )
        let redirect = "http://localhost:8080/oauth/callback"
        await fake.expectRedirect(redirect)
        let first = URLComponents(url: try await connectors.startSignIn("mail", redirectURI: redirect), resolvingAgainstBaseURL: false)!.queryItems!
        await fake.expectChallenge(first.first { $0.name == "code_challenge" }!.value!)
        let firstState = first.first { $0.name == "state" }!.value!
        let denied = URLComponents(url: try await connectors.startSignIn("mail", redirectURI: redirect), resolvingAgainstBaseURL: false)!.queryItems!
        let deniedState = denied.first { $0.name == "state" }!.value!

        let app = Application(router: buildRouter(services))
        try await app.test(.router) { client in
            try await client.execute(uri: "/oauth/callback?state=nope&code=x", method: .get) { response in
                XCTAssertEqual(response.status, .found)
                XCTAssertTrue(response.headers[.location]?.hasPrefix("corvid://oauth/callback?error=") ?? false)
            }
            try await client.execute(uri: "/oauth/callback?state=\(deniedState)&error=access_denied&error_description=The+user+said+no", method: .get) { response in
                XCTAssertEqual(response.headers[.location], "corvid://oauth/callback?error=Sign-in%20didn't%20finish:%20The%20user%20said%20no")
            }
            try await client.execute(uri: "/oauth/callback?state=\(firstState)&code=the-code", method: .get) { response in
                XCTAssertEqual(response.status, .found)
                XCTAssertEqual(response.headers[.location], "corvid://oauth/callback?connector=mail")
            }
            // The API itself still needs the token.
            try await client.execute(uri: "/api/connectors", method: .get) { response in
                XCTAssertEqual(response.status, .unauthorized)
            }
        }
        let status = await connectors.info("mail")?.status
        XCTAssertEqual(status, .connected)
    }

    func testAServerClientMakesGroupAppsOneClick() async throws {
        await fake.setRegistration(false)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(#"{"clientID":" client-1 ","clientSecret":"s3cret"}"#.utf8).write(to: directory.appendingPathComponent("fake-oauth-client.json"))
        let setup = OAuthClientSetup(group: "fake", setupURL: URL(string: "https://example.com/setup")!, instructions: "")
        let catalog = [CatalogApp(
            entry: ConnectorCatalogEntry(id: "mail", name: "Mail", url: baseURL.appendingPathComponent("mcp"), summary: "", oauthClientSetup: setup),
            requiresSignIn: true
        )]
        let store = ConnectorStore(directory: directory, catalog: catalog, environment: [:])

        // To the app it's an ordinary app with a Connect button.
        let catalogNow = await store.list().catalog
        let entry = try XCTUnwrap(catalogNow.first)
        XCTAssertNil(entry.oauthClientSetup)
        let groups = await store.oneClickGroups
        XCTAssertEqual(groups, ["fake"])

        let added = try await store.add(AddConnectorRequest(catalogID: "mail"))
        XCTAssertEqual(added.status, .needsSignIn)
        XCTAssertTrue(added.signsInThroughServer)
        let redirect = "http://localhost:8080/oauth/callback"
        let url = try await store.startSignIn("mail", redirectURI: redirect)
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(query.first { $0.name == "client_id" }?.value, "client-1")

        await fake.expectSecret("s3cret")
        await fake.expectRedirect(redirect)
        await fake.expectChallenge(query.first { $0.name == "code_challenge" }!.value!)
        let info = try await store.finishSignIn(query: [
            URLQueryItem(name: "state", value: query.first { $0.name == "state" }!.value), URLQueryItem(name: "code", value: "the-code"),
        ])
        XCTAssertEqual(info.status, .connected)
    }

    func testServerClientsComeFromTheFileOrTheEnvironment() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fromEnvironment = ConnectorStore.loadServerClients(
            groups: ["google", "other"], directory: directory,
            environment: ["GOOGLE_OAUTH_CLIENT_ID": "env-id", "GOOGLE_OAUTH_CLIENT_SECRET": "env-secret", "OTHER_OAUTH_CLIENT_ID": " "]
        )
        XCTAssertEqual(fromEnvironment["google"]?.clientID, "env-id")
        XCTAssertEqual(fromEnvironment["google"]?.clientSecret, "env-secret")
        XCTAssertNil(fromEnvironment["other"])

        try Data(#"{"clientID":"file-id","clientSecret":"file-secret"}"#.utf8).write(to: directory.appendingPathComponent("google-oauth-client.json"))
        let fromFile = ConnectorStore.loadServerClients(
            groups: ["google"], directory: directory, environment: ["GOOGLE_OAUTH_CLIENT_ID": "env-id"]
        )
        XCTAssertEqual(fromFile["google"]?.clientID, "file-id")
        XCTAssertTrue(fromFile["google"]?.isUserProvided ?? false)
    }

    func testServersWithoutSignInConnectStraightAway() async throws {
        await fake.setOpen(true)
        let store = makeStore(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let added = try await store.add(AddConnectorRequest(name: "Open", url: baseURL.appendingPathComponent("mcp")))
        XCTAssertEqual(added.status, .connected)
        XCTAssertEqual(added.toolCount, 2)
    }

    func testOnlyHTTPSOrLocalURLs() async {
        let store = makeStore(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        do {
            _ = try await store.add(AddConnectorRequest(name: "Plain", url: URL(string: "http://example.com/mcp")!))
            XCTFail("Expected plain HTTP to be refused")
        } catch ConnectorError.invalidURL {} catch {
            XCTFail("Unexpected error \(error)")
        }
    }
}

/// An MCP server with an OAuth server in front of it, just enough of both for the tests.
actor FakeMCPServer {
    private var origin = URL(string: "http://127.0.0.1")!
    private var validToken = "access-1"
    private var issued = 1
    private var challenge: String?
    private var isOpen = false
    private var refreshAllowed = true
    private var tokenServerDown = false
    private var collidingTools = false
    private var registrationEnabled = true
    private var expectedRedirect = ConnectorSignIn.redirectURI
    private var expectedSecret: String?
    private(set) var initializeCount = 0
    private(set) var refreshCount = 0

    func setOrigin(_ url: URL) { origin = url }
    func setOpen(_ open: Bool) { isOpen = open }
    func expectChallenge(_ value: String) { challenge = value }
    func revokeEverything() { refreshAllowed = false }
    func setTokenServerDown(_ down: Bool) { tokenServerDown = down }
    func addCollidingTools() { collidingTools = true }
    func setRegistration(_ enabled: Bool) { registrationEnabled = enabled }
    func expectRedirect(_ uri: String) { expectedRedirect = uri }
    func expectSecret(_ secret: String) { expectedSecret = secret }
    var hasRegistration: Bool { registrationEnabled }

    /// Stops taking the current access token, as if it ran out early.
    func rotateToken() {
        issued += 1
        validToken = "access-\(issued)"
    }

    nonisolated func router() -> Router<BasicRequestContext> {
        let router = Router()
        router.get(".well-known/oauth-protected-resource/mcp") { _, _ in
            let origin = await self.origin
            return Self.json(["resource": .string(origin.appendingPathComponent("mcp").absoluteString),
                              "authorization_servers": .array([.string(origin.absoluteString)])])
        }
        router.get(".well-known/oauth-authorization-server") { _, _ in
            let origin = await self.origin.absoluteString
            var metadata: JSONObject = [
                "issuer": .string(origin),
                "authorization_endpoint": .string(origin + "/authorize"),
                "token_endpoint": .string(origin + "/token"),
            ]
            if await self.hasRegistration { metadata["registration_endpoint"] = .string(origin + "/register") }
            return Self.json(metadata)
        }
        router.post("register") { request, _ in
            let body = try await JSONDecoder().decode(JSONValue.self, from: Data(buffer: request.body.collect(upTo: 1 << 16)))
            guard body.objectValue?["redirect_uris"] == .array([.string(ConnectorSignIn.redirectURI)]) else {
                return Response(status: .badRequest)
            }
            return Self.json(["client_id": .string("client-1")], status: .created)
        }
        router.post("token") { request, _ in
            let text = String(buffer: try await request.body.collect(upTo: 1 << 16))
            var fields: [String: String] = [:]
            for pair in text.split(separator: "&") {
                let parts = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? String($0) }
                if parts.count == 2 { fields[parts[0]] = parts[1] }
            }
            return await self.token(fields)
        }
        router.post("mcp") { request, _ in
            let auth = request.headers[.authorization]
            let body = try await JSONDecoder().decode(JSONValue.self, from: Data(buffer: request.body.collect(upTo: 1 << 20)))
            return await self.mcp(body.objectValue ?? [:], authorization: auth)
        }
        return router
    }

    private func token(_ fields: [String: String]) -> Response {
        if tokenServerDown { return Response(status: .serviceUnavailable) }
        guard fields["client_id"] == "client-1", fields["resource"] == origin.appendingPathComponent("mcp").absoluteString,
              fields["client_secret"] == expectedSecret else {
            return Self.json(["error": .string("invalid_client")], status: .badRequest)
        }
        switch fields["grant_type"] {
        case "authorization_code":
            guard fields["code"] == "the-code", let verifier = fields["code_verifier"],
                  OAuth.challenge(for: verifier) == challenge, fields["redirect_uri"] == expectedRedirect else {
                return Self.json(["error": .string("invalid_grant")], status: .badRequest)
            }
        case "refresh_token":
            guard refreshAllowed, fields["refresh_token"] == "refresh" else {
                return Self.json(["error": .string("invalid_grant")], status: .badRequest)
            }
            refreshCount += 1
        default:
            return Self.json(["error": .string("unsupported_grant_type")], status: .badRequest)
        }
        return Self.json(["access_token": .string(validToken), "refresh_token": .string("refresh"),
                          "token_type": .string("Bearer"), "expires_in": .number(3600)])
    }

    private func mcp(_ message: JSONObject, authorization: String?) -> Response {
        guard isOpen || authorization == "Bearer \(validToken)" else {
            let metadata = origin.appendingPathComponent(".well-known/oauth-protected-resource/mcp").absoluteString
            return Response(status: .unauthorized, headers: [.wwwAuthenticate: #"Bearer resource_metadata="\#(metadata)", scope="read write""#])
        }
        let id = message["id"] ?? .null
        let params = message["params"]?.objectValue ?? [:]
        switch message["method"]?.stringValue {
        case "initialize":
            initializeCount += 1
            var response = Self.json(["jsonrpc": .string("2.0"), "id": id, "result": .object([
                "protocolVersion": .string(MCPClient.protocolVersion), "capabilities": .object(["tools": .object([:])]),
                "serverInfo": .object(["name": .string("fake"), "version": .string("1")]),
            ])])
            response.headers[HTTPField.Name("Mcp-Session-Id")!] = "session-1"
            return response
        case "notifications/initialized":
            return Response(status: .accepted)
        case "tools/list":
            // Answered as an event stream, the way many servers do.
            var tools: [JSONValue] = [
                .object(["name": .string("search"), "description": .string("Search pages"),
                         "inputSchema": .object(["type": .string("object")]), "annotations": .object(["readOnlyHint": .bool(true)])]),
                .object(["name": .string("create_page"), "title": .string("Create page"), "description": .string("Make a page"),
                         "inputSchema": .object(["type": .string("object")])]),
            ]
            if collidingTools {
                let long = String(repeating: "x", count: 70)
                for name in ["get.page", "get_page", long + "a", long + "b"] {
                    tools.append(.object(["name": .string(name), "description": .string(""), "inputSchema": .object(["type": .string("object")])]))
                }
            }
            let reply = JSONValue.object(["jsonrpc": .string("2.0"), "id": id, "result": .object(["tools": .array(tools)])])
            let data = (try? JSONEncoder().encode(reply)) ?? Data()
            return Response(status: .ok, headers: [.contentType: "text/event-stream"],
                            body: ResponseBody(byteBuffer: ByteBuffer(string: "event: message\ndata: \(String(decoding: data, as: UTF8.self))\n\n")))
        case "tools/call":
            let query = params["arguments"]?.objectValue?["query"]?.stringValue ?? ""
            if query == "badargs" {
                return Self.json(["jsonrpc": .string("2.0"), "id": id, "error": .object(["code": .number(-32602), "message": .string("Invalid params")])])
            }
            let result: JSONObject = query == "fail"
                ? ["content": .array([.object(["type": .string("text"), "text": .string("Search is down")])]), "isError": .bool(true)]
                : ["content": .array([.object(["type": .string("text"), "text": .string("Results for \(query)")])])]
            return Self.json(["jsonrpc": .string("2.0"), "id": id, "result": .object(result)])
        default:
            return Self.json(["jsonrpc": .string("2.0"), "id": id, "error": .object(["code": .number(-32601), "message": .string("Unknown method")])])
        }
    }

    private static func json(_ object: JSONObject, status: HTTPResponse.Status = .ok) -> Response {
        let data = (try? JSONEncoder().encode(JSONValue.object(object))) ?? Data()
        return Response(status: status, headers: [.contentType: "application/json"], body: ResponseBody(byteBuffer: ByteBuffer(bytes: data)))
    }
}
