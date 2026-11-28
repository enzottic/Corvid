import Foundation
import CorvidShared
import Hummingbird
import SwiftAgentCore

struct BearerAuthMiddleware<Context: RequestContext>: RouterMiddleware {
    let token: String

    func handle(_ request: Request, context: Context, next: (Request, Context) async throws -> Response) async throws -> Response {
        guard request.headers[.authorization] == "Bearer \(token)" else {
            throw HTTPError(.unauthorized)
        }
        return try await next(request, context)
    }
}

struct Services: Sendable {
    let config: ServerConfig
    let store: PersonaStore
    let runs: RunManager
    let memory: MemoryStore
    let keys: ProviderKeys
    let search: SearchSettings
    let schedules: ScheduleStore
    let notifier: Notifier
    let connectors: ConnectorStore
}

func buildRouter(_ services: Services) -> Router<BasicRequestContext> {
    let router = Router()
    let store = services.store
    let runs = services.runs
    let config = services.config
    let memory = services.memory
    let keys = services.keys
    let search = services.search
    let schedules = services.schedules
    let notifier = services.notifier
    let connectors = services.connectors

    router.get("health") { _, _ in "ok" }

    // Where sign-in servers that only return to https (or localhost) addresses, like Google's, send the browser.
    // It has no bearer token, as the redirect can't carry one: the single-use `state` from the sign-in it started
    // is what ties it to the user. It finishes the sign-in, then hands the browser back to the app.
    router.get(RouterPath(ConnectorSignIn.serverCallbackPath)) { request, _ in
        let items = OAuth.parseQuery(request.uri.query ?? "")
        var back = URLComponents(string: ConnectorSignIn.redirectURI)!
        do {
            let info = try await connectors.finishSignIn(query: items)
            back.queryItems = [URLQueryItem(name: "connector", value: info.id)]
        } catch {
            back.queryItems = [URLQueryItem(name: "error", value: error.localizedDescription)]
        }
        return Response(status: .found, headers: [.location: back.url!.absoluteString])
    }

    let api = router.group("api")
    if let token = config.token {
        api.add(middleware: BearerAuthMiddleware(token: token))
    }

    api.get("models") { _, _ in
        let providers = await ProviderFactory.listModels(await keys.all())
        return try jsonResponse(ModelList(
            defaultProviderID: config.defaultProviderID,
            defaultModel: config.defaultModel,
            providers: providers
        ))
    }

    api.put("providers/:id/key") { request, context in
        let body = try await request.decode(as: SetProviderKeyRequest.self, context: context)
        try await setKey(body.apiKey, provider: try context.parameters.require("id"), in: keys)
        return Response(status: .noContent)
    }

    api.delete("providers/:id/key") { _, context in
        try await setKey(nil, provider: try context.parameters.require("id"), in: keys)
        return Response(status: .noContent)
    }

    api.get("search") { _, _ in
        try jsonResponse(await search.info())
    }

    api.put("search/providers/:id/key") { request, context in
        let body = try await request.decode(as: SetProviderKeyRequest.self, context: context)
        try await setSearchKey(body.apiKey, provider: try context.parameters.require("id"), in: search)
        return try jsonResponse(await search.info())
    }

    api.delete("search/providers/:id/key") { _, context in
        try await setSearchKey(nil, provider: try context.parameters.require("id"), in: search)
        return try jsonResponse(await search.info())
    }

    api.put("search/active") { request, context in
        let body = try await request.decode(as: ChooseSearchProviderRequest.self, context: context)
        do {
            try await search.choose(body.providerID)
        } catch SearchSettings.SettingsError.unknownProvider {
            throw HTTPError(.notFound, message: "Unknown search provider \(body.providerID).")
        } catch SearchSettings.SettingsError.noKey {
            throw HTTPError(.badRequest, message: "Add an API key for this search provider first.")
        } catch {
            throw HTTPError(.internalServerError, message: "Couldn't save the choice on the server.")
        }
        return try jsonResponse(await search.info())
    }

    api.get("connectors") { _, _ in
        try jsonResponse(await connectors.list())
    }

    api.post("connectors") { request, context in
        let body = try await request.decode(as: AddConnectorRequest.self, context: context)
        return try await connectorCall { try jsonResponse(await connectors.add(body), status: .created) }
    }

    api.delete("connectors/:id") { _, context in
        let id = try context.parameters.require("id")
        return try await connectorCall {
            try await connectors.remove(id)
            return Response(status: .noContent)
        }
    }

    api.post("connectors/:id/sign-in") { request, context in
        let id = try context.parameters.require("id")
        let body = try await request.decode(as: StartConnectorSignInRequest.self, context: context)
        return try await connectorCall {
            let url = try await connectors.startSignIn(id, redirectURI: body.redirectURI)
            return try jsonResponse(StartConnectorSignInResponse(authorizationURL: url))
        }
    }

    api.post("connectors/sign-in/finish") { request, context in
        let body = try await request.decode(as: FinishConnectorSignInRequest.self, context: context)
        return try await connectorCall { try jsonResponse(await connectors.finishSignIn(callbackURL: body.callbackURL)) }
    }

    api.get("memory") { _, _ in
        try jsonResponse(await memory.all())
    }

    api.delete("memory") { _, _ in
        await memory.forgetAll()
        return Response(status: .noContent)
    }

    api.delete("memory/:id") { _, context in
        guard await memory.forget(id: try uuidParameter(context)) else { throw HTTPError(.notFound) }
        return Response(status: .noContent)
    }

    api.get("schedules") { request, _ in
        let persona = request.uri.queryParameters.get("persona").flatMap { UUID(uuidString: String($0)) }
        return try jsonResponse(await schedules.all(persona: persona))
    }

    api.patch("schedules/:id") { request, context in
        let id = try uuidParameter(context)
        let changes = try await request.decode(as: UpdateScheduleRequest.self, context: context)
        var item = await schedules.get(id)
        if let paused = changes.isPaused { item = await schedules.setPaused(paused, for: id) }
        guard let item else { throw HTTPError(.notFound) }
        return try jsonResponse(item)
    }

    api.delete("schedules/:id") { _, context in
        guard await schedules.delete(try uuidParameter(context)) != nil else { throw HTTPError(.notFound) }
        return Response(status: .noContent)
    }

    api.get("notifications") { _, _ in
        try jsonResponse(await notifier.status)
    }

    api.post("notifications/test") { _, _ in
        let delivered = await notifier.send(PushMessage(title: "Corvid", body: "Notifications are working."))
        return try jsonResponse(["delivered": delivered])
    }

    api.post("devices") { request, context in
        let body = try await request.decode(as: RegisterDeviceRequest.self, context: context)
        guard await notifier.register(body) else { throw HTTPError(.badRequest, message: "Invalid device token.") }
        return Response(status: .noContent)
    }

    api.delete("devices/:token") { _, context in
        await notifier.unregister(token: try context.parameters.require("token"))
        return Response(status: .noContent)
    }

    api.get("personas") { _, _ in
        try jsonResponse(await store.list())
    }

    api.post("personas") { request, context in
        let body = try await request.decode(as: CreatePersonaRequest.self, context: context)
        let providerID = body.providerID ?? config.defaultProviderID
        guard let endpoint = await keys.endpoint(providerID) else {
            throw HTTPError(.badRequest, message: "Unknown provider \(providerID).")
        }
        let requestedModel = body.model ?? (providerID == config.defaultProviderID ? config.defaultModel : nil)
        var model = requestedModel
        if model == nil { model = await ProviderFactory.firstModel(of: endpoint) }
        guard let model else {
            throw HTTPError(.serviceUnavailable, message: "\(endpoint.name) has no models available. Is it running?")
        }
        do {
            let persona = try await store.create(body, providerID: providerID, model: model)
            return try jsonResponse(persona, status: .created)
        } catch PersonaStoreError.emptyName {
            throw HTTPError(.badRequest, message: "Give your persona a name.")
        }
    }

    api.get("personas/:id") { _, context in
        let id = try uuidParameter(context)
        guard let stored = await store.get(id) else { throw HTTPError(.notFound) }
        let detail = PersonaDetail(
            persona: stored.persona,
            items: DisplayMapping.items(from: stored.messages, reasoningByMessageIndex: stored.reasoningByMessageIndex ?? [:]),
            activeRunID: await runs.activeRunID(forPersona: id),
            summary: stored.summary
        )
        return try jsonResponse(detail)
    }

    api.get("personas/:id/images/:ref") { _, context in
        let id = try uuidParameter(context)
        guard let stored = await store.get(id) else { throw HTTPError(.notFound) }
        guard let ref = context.parameters.get("ref"),
              let image = DisplayMapping.image(ref, in: stored.messages) else { throw HTTPError(.notFound) }
        return Response(
            status: .ok,
            headers: [.contentType: image.mediaType, .cacheControl: "private, max-age=31536000, immutable"],
            body: ResponseBody(byteBuffer: ByteBuffer(bytes: image.data))
        )
    }

    api.patch("personas/:id") { request, context in
        let id = try uuidParameter(context)
        let changes = try await request.decode(as: UpdatePersonaRequest.self, context: context)
        let changesModel = changes.providerID != nil || changes.model != nil
        let changesBehavior = changesModel || changes.instructions != nil || changes.disabledCapabilities != nil || changes.enabledCapabilities != nil || changes.name != nil
        if changesModel {
            guard let providerID = changes.providerID, changes.model != nil else {
                throw HTTPError(.badRequest, message: "Send providerID and model together.")
            }
            guard await keys.endpoint(providerID) != nil else {
                throw HTTPError(.badRequest, message: "Unknown provider \(providerID).")
            }
        }
        if changesBehavior, await runs.activeRunID(forPersona: id) != nil {
            throw HTTPError(.conflict, message: "Wait for the current reply to finish before changing this persona.")
        }
        guard let persona = await store.update(id, with: changes) else { throw HTTPError(.notFound) }
        return try jsonResponse(persona)
    }

    api.delete("personas/:id/messages") { _, context in
        let id = try uuidParameter(context)
        if await runs.activeRunID(forPersona: id) != nil {
            throw HTTPError(.conflict, message: "Wait for the current reply to finish before clearing the conversation.")
        }
        guard let persona = await store.clearMessages(of: id) else { throw HTTPError(.notFound) }
        return try jsonResponse(persona)
    }

    api.delete("personas/:id") { _, context in
        let id = try uuidParameter(context)
        if let runID = await runs.activeRunID(forPersona: id) {
            await runs.cancel(runID: runID)
        }
        await store.delete(id)
        await schedules.deleteAll(persona: id)
        return Response(status: .noContent)
    }

    api.post("personas/:id/messages") { request, context in
        let id = try uuidParameter(context)
        // Images make bodies far bigger than the default 2 MB limit.
        let buffer = try await request.body.collect(upTo: 40 * 1024 * 1024)
        let body = try JSONDecoder.corvid.decode(SendMessageRequest.self, from: Data(buffer: buffer))
        let text = body.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let images = body.images ?? []
        guard !text.isEmpty || !images.isEmpty else { throw HTTPError(.badRequest, message: "Message is empty.") }
        guard images.count <= ImageUpload.maxPerMessage else {
            throw HTTPError(.badRequest, message: "Attach up to \(ImageUpload.maxPerMessage) images at a time.")
        }
        guard images.allSatisfy({ DisplayMapping.imageTypes.contains($0.mediaType) }) else {
            throw HTTPError(.badRequest, message: "Images must be JPEG, PNG, GIF or WebP.")
        }
        do {
            let runID = try await runs.start(personaID: id, text: text, images: images)
            return try jsonResponse(StartRunResponse(runID: runID), status: .accepted)
        } catch RunError.personaNotFound {
            throw HTTPError(.notFound)
        } catch RunError.alreadyRunning, RunError.busy {
            throw HTTPError(.conflict, message: "This persona is already replying.")
        } catch RunError.unknownProvider(let id) {
            throw HTTPError(.badRequest, message: "Unknown provider \(id).")
        }
    }

    api.get("runs/:id/events") { request, context in
        let id = try uuidParameter(context)
        guard let run = await runs.run(id) else { throw HTTPError(.notFound) }
        let after = request.uri.queryParameters.get("after", as: Int.self) ?? 0
        let events = await run.subscribe(after: after)
        let encoder = JSONEncoder.corvid
        let body = events.map { event -> ByteBuffer in
            let json = (try? encoder.encode(event)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            return ByteBuffer(string: "id: \(event.seq)\ndata: \(json)\n\n")
        }
        return Response(
            status: .ok,
            headers: [
                .contentType: "text/event-stream",
                .cacheControl: "no-cache",
            ],
            body: ResponseBody(asyncSequence: body)
        )
    }

    api.post("runs/:id/approvals/:approvalID") { request, context in
        let runID = try uuidParameter(context)
        guard let approvalID = UUID(uuidString: try context.parameters.require("approvalID")) else {
            throw HTTPError(.badRequest, message: "Invalid approval id.")
        }
        let decision = try await request.decode(as: ApprovalDecision.self, context: context)
        guard let run = await runs.run(runID), await run.resolveApproval(approvalID, approved: decision.approved) else {
            throw HTTPError(.notFound, message: "That approval is no longer pending.")
        }
        return Response(status: .accepted)
    }

    api.post("runs/:id/cancel") { _, context in
        let id = try uuidParameter(context)
        await runs.cancel(runID: id)
        return Response(status: .accepted)
    }

    return router
}

/// Turns connector errors into HTTP errors the app shows as they are.
private func connectorCall(_ body: () async throws -> Response) async throws -> Response {
    do {
        return try await body()
    } catch ConnectorError.unknownConnector {
        throw HTTPError(.notFound, message: ConnectorError.unknownConnector.localizedDescription)
    } catch let error as ConnectorError {
        throw HTTPError(.badRequest, message: error.localizedDescription)
    } catch let error as OAuthError {
        throw HTTPError(.badGateway, message: error.localizedDescription)
    } catch let error as MCPError {
        throw HTTPError(.badGateway, message: error.localizedDescription)
    } catch let error as URLError {
        throw HTTPError(.badGateway, message: "Couldn't reach the app's server: \(error.localizedDescription)")
    }
}

private func setSearchKey(_ key: String?, provider id: String, in search: SearchSettings) async throws {
    do {
        try await search.setKey(key, for: id)
    } catch SearchSettings.SettingsError.unknownProvider {
        throw HTTPError(.notFound, message: "Unknown search provider \(id).")
    } catch {
        throw HTTPError(.internalServerError, message: "Couldn't save the key on the server.")
    }
}

private func setKey(_ key: String?, provider id: String, in keys: ProviderKeys) async throws {
    do {
        try await keys.setKey(key, for: id)
    } catch ProviderKeys.KeyError.unknownProvider {
        throw HTTPError(.notFound, message: "Unknown provider \(id).")
    } catch ProviderKeys.KeyError.notSettable {
        throw HTTPError(.badRequest, message: "This provider doesn't take an API key.")
    } catch {
        throw HTTPError(.internalServerError, message: "Couldn't save the key on the server.")
    }
}

private func uuidParameter(_ context: BasicRequestContext) throws -> UUID {
    guard let id = UUID(uuidString: try context.parameters.require("id")) else {
        throw HTTPError(.badRequest, message: "Invalid id.")
    }
    return id
}

private func jsonResponse<T: Encodable>(_ value: T, status: HTTPResponse.Status = .ok) throws -> Response {
    let data = try JSONEncoder.corvid.encode(value)
    return Response(
        status: status,
        headers: [.contentType: "application/json"],
        body: ResponseBody(byteBuffer: ByteBuffer(bytes: data))
    )
}
