import Foundation

public struct MemoryFact: Codable, Sendable, Identifiable, Hashable {
    public var id: UUID
    public var text: String
    public var createdAt: Date

    public init(id: UUID, text: String, createdAt: Date) {
        self.id = id
        self.text = text
        self.createdAt = createdAt
    }
}

public struct ChatSummary: Codable, Sendable, Identifiable, Hashable {
    public var id: UUID
    public var title: String
    public var providerID: String
    public var model: String
    public var updatedAt: Date
    public var preview: String?
    public var isPinned: Bool

    public init(
        id: UUID, title: String, providerID: String, model: String, updatedAt: Date,
        preview: String? = nil, isPinned: Bool = false
    ) {
        self.id = id
        self.title = title
        self.providerID = providerID
        self.model = model
        self.updatedAt = updatedAt
        self.preview = preview
        self.isPinned = isPinned
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        providerID = try container.decode(String.self, forKey: .providerID)
        model = try container.decode(String.self, forKey: .model)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        preview = try container.decodeIfPresent(String.self, forKey: .preview)
        isPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
    }

    /// Pinned chats first, then most recently updated.
    public static func listOrder(_ lhs: ChatSummary, _ rhs: ChatSummary) -> Bool {
        if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
        return lhs.updatedAt > rhs.updatedAt
    }
}

public struct UpdateChatRequest: Codable, Sendable {
    public var title: String?
    public var isPinned: Bool?

    public init(title: String? = nil, isPinned: Bool? = nil) {
        self.title = title
        self.isPinned = isPinned
    }
}

public struct DisplayItem: Codable, Sendable, Identifiable, Hashable {
    public enum Kind: String, Codable, Sendable {
        case user
        case assistant
        case tool
        case reasoning
    }

    public var id: String
    public var kind: Kind
    public var text: String
    public var toolName: String?
    public var isError: Bool

    public init(id: String = UUID().uuidString, kind: Kind, text: String, toolName: String? = nil, isError: Bool = false) {
        self.id = id
        self.kind = kind
        self.text = text
        self.toolName = toolName
        self.isError = isError
    }
}

public struct ChatDetail: Codable, Sendable {
    public var summary: ChatSummary
    public var items: [DisplayItem]
    public var activeRunID: UUID?

    public init(summary: ChatSummary, items: [DisplayItem], activeRunID: UUID?) {
        self.summary = summary
        self.items = items
        self.activeRunID = activeRunID
    }
}

public struct ChangeModelRequest: Codable, Sendable {
    public var providerID: String
    public var model: String

    public init(providerID: String, model: String) {
        self.providerID = providerID
        self.model = model
    }
}

public struct CreateChatRequest: Codable, Sendable {
    public var providerID: String?
    public var model: String?

    public init(providerID: String? = nil, model: String? = nil) {
        self.providerID = providerID
        self.model = model
    }
}

public struct SendMessageRequest: Codable, Sendable {
    public var text: String
    public init(text: String) { self.text = text }
}

public struct ApprovalDecision: Codable, Sendable {
    public var approved: Bool
    public init(approved: Bool) { self.approved = approved }
}

public struct StartRunResponse: Codable, Sendable {
    public var runID: UUID
    public init(runID: UUID) { self.runID = runID }
}

public struct ProviderModels: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    public var name: String
    public var isReachable: Bool
    public var models: [String]

    public init(id: String, name: String, isReachable: Bool, models: [String]) {
        self.id = id
        self.name = name
        self.isReachable = isReachable
        self.models = models
    }
}

public struct ModelList: Codable, Sendable {
    public var defaultProviderID: String
    public var defaultModel: String?
    public var providers: [ProviderModels]

    public init(defaultProviderID: String, defaultModel: String?, providers: [ProviderModels]) {
        self.defaultProviderID = defaultProviderID
        self.defaultModel = defaultModel
        self.providers = providers
    }
}

public enum RunEvent: Codable, Sendable, Equatable {
    case textDelta(text: String)
    case reasoningDelta(text: String)
    case toolStarted(name: String, summary: String)
    case toolFinished(name: String, result: String, isError: Bool)
    case approvalRequested(id: UUID, toolName: String, summary: String)
    case approvalResolved(id: UUID, approved: Bool)
    case error(String)
    case done
}

public struct SequencedEvent: Codable, Sendable, Equatable {
    public var seq: Int
    public var event: RunEvent
    public init(seq: Int, event: RunEvent) {
        self.seq = seq
        self.event = event
    }
}

public extension JSONEncoder {
    static var corvid: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

public extension JSONDecoder {
    static var corvid: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
