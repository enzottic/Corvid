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
    let store: ChatStore
    let runs: RunManager
    let memory: MemoryStore
}

func buildRouter(_ services: Services) -> Router<BasicRequestContext> {
    let router = Router()
    let store = services.store
    let runs = services.runs
    let config = services.config
    let memory = services.memory

    router.get("health") { _, _ in "ok" }

    let api = router.group("api")
    if let token = config.token {
        api.add(middleware: BearerAuthMiddleware(token: token))
    }

    api.get("models") { _, _ in
        let providers = await ProviderFactory.listModels(config.providers)
        return try jsonResponse(ModelList(
            defaultProviderID: config.defaultProviderID,
            defaultModel: config.defaultModel,
            providers: providers
        ))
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

    api.get("chats") { _, _ in
        try jsonResponse(await store.list())
    }

    api.post("chats") { request, context in
        let body = (try? await request.decode(as: CreateChatRequest.self, context: context)) ?? CreateChatRequest()
        let providerID = body.providerID ?? config.defaultProviderID
        guard let endpoint = config.provider(providerID) else {
            throw HTTPError(.badRequest, message: "Unknown provider \(providerID).")
        }
        let requestedModel = body.model ?? (providerID == config.defaultProviderID ? config.defaultModel : nil)
        var model = requestedModel
        if model == nil { model = await ProviderFactory.firstModel(of: endpoint) }
        guard let model else {
            throw HTTPError(.serviceUnavailable, message: "\(endpoint.name) has no models available. Is it running?")
        }
        let summary = await store.create(providerID: providerID, model: model)
        return try jsonResponse(summary, status: .created)
    }

    api.get("chats/:id") { _, context in
        let id = try uuidParameter(context)
        guard let chat = await store.get(id) else { throw HTTPError(.notFound) }
        let detail = ChatDetail(
            summary: chat.summary,
            items: DisplayMapping.items(from: chat.messages, reasoningByMessageIndex: chat.reasoningByMessageIndex ?? [:]),
            activeRunID: await runs.activeRunID(forChat: id)
        )
        return try jsonResponse(detail)
    }

    api.put("chats/:id/model") { request, context in
        let id = try uuidParameter(context)
        let body = try await request.decode(as: ChangeModelRequest.self, context: context)
        guard config.provider(body.providerID) != nil else {
            throw HTTPError(.badRequest, message: "Unknown provider \(body.providerID).")
        }
        if await runs.activeRunID(forChat: id) != nil {
            throw HTTPError(.conflict, message: "Wait for the current reply to finish before switching models.")
        }
        guard let summary = await store.changeModel(of: id, providerID: body.providerID, model: body.model) else {
            throw HTTPError(.notFound)
        }
        return try jsonResponse(summary)
    }

    api.patch("chats/:id") { request, context in
        let id = try uuidParameter(context)
        let changes = try await request.decode(as: UpdateChatRequest.self, context: context)
        guard let summary = await store.update(id, with: changes) else { throw HTTPError(.notFound) }
        return try jsonResponse(summary)
    }

    api.delete("chats/:id") { _, context in
        let id = try uuidParameter(context)
        if let runID = await runs.activeRunID(forChat: id) {
            await runs.cancel(runID: runID)
        }
        await store.delete(id)
        return Response(status: .noContent)
    }

    api.post("chats/:id/messages") { request, context in
        let id = try uuidParameter(context)
        let body = try await request.decode(as: SendMessageRequest.self, context: context)
        let text = body.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw HTTPError(.badRequest, message: "Message is empty.") }
        do {
            let runID = try await runs.start(chatID: id, text: text)
            return try jsonResponse(StartRunResponse(runID: runID), status: .accepted)
        } catch RunError.chatNotFound {
            throw HTTPError(.notFound)
        } catch RunError.alreadyRunning {
            throw HTTPError(.conflict, message: "This chat already has a run in progress.")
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
