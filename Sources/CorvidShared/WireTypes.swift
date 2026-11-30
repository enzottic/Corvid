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

/// Something a persona can be allowed to do. Each maps to one or more server tools.
public enum PersonaCapability: String, Codable, Sendable, CaseIterable, Identifiable {
    case clock
    case web
    case memory
    case schedule
    case computer

    public var id: String { rawValue }

    /// Off until the user turns it on for a persona, rather than on until they turn it off.
    public var isOptIn: Bool { self == .computer }

    public var label: String {
        switch self {
        case .clock: return "Clock"
        case .web: return "Web search"
        case .memory: return "Memory"
        case .schedule: return "Reminders & tasks"
        case .computer: return "Computer"
        }
    }

    public var explanation: String {
        switch self {
        case .clock: return "Check the current date and time."
        case .web: return "Search the web and read pages."
        case .memory: return "See and save what Corvid knows about you."
        case .schedule: return "Set reminders and scheduled tasks that notify you."
        case .computer: return "Read files on your Mac. Edits, new files and commands wait for your OK."
        }
    }
}

public struct AvatarStyle: Codable, Sendable, Hashable {
    /// An SF Symbol name.
    public var symbol: String
    /// A color name the app maps to its palette (e.g. "purple").
    public var color: String

    public init(symbol: String, color: String) {
        self.symbol = symbol
        self.color = color
    }

    public static let standard = AvatarStyle(symbol: "sparkle", color: "purple")
}

/// A user-defined agent with one persistent conversation.
public struct Persona: Codable, Sendable, Identifiable, Hashable {
    public var id: UUID
    public var name: String
    public var instructions: String
    public var avatar: AvatarStyle
    public var providerID: String
    public var model: String
    public var disabledCapabilities: Set<PersonaCapability>
    /// Opt-in capabilities the user turned on. Ones that aren't opt-in are ignored here.
    public var enabledCapabilities: Set<PersonaCapability>
    public var updatedAt: Date
    public var preview: String?
    public var isPinned: Bool

    public init(
        id: UUID, name: String, instructions: String = "", avatar: AvatarStyle = .standard,
        providerID: String, model: String, disabledCapabilities: Set<PersonaCapability> = [],
        enabledCapabilities: Set<PersonaCapability> = [],
        updatedAt: Date, preview: String? = nil, isPinned: Bool = false
    ) {
        self.id = id
        self.name = name
        self.instructions = instructions
        self.avatar = avatar
        self.providerID = providerID
        self.model = model
        self.disabledCapabilities = disabledCapabilities
        self.enabledCapabilities = enabledCapabilities
        self.updatedAt = updatedAt
        self.preview = preview
        self.isPinned = isPinned
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        instructions = try container.decode(String.self, forKey: .instructions)
        avatar = try container.decode(AvatarStyle.self, forKey: .avatar)
        providerID = try container.decode(String.self, forKey: .providerID)
        model = try container.decode(String.self, forKey: .model)
        disabledCapabilities = try container.decode(Set<PersonaCapability>.self, forKey: .disabledCapabilities)
        // Saved before opt-in capabilities existed.
        enabledCapabilities = try container.decodeIfPresent(Set<PersonaCapability>.self, forKey: .enabledCapabilities) ?? []
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        preview = try container.decodeIfPresent(String.self, forKey: .preview)
        isPinned = try container.decode(Bool.self, forKey: .isPinned)
    }

    public func allows(_ capability: PersonaCapability) -> Bool {
        capability.isOptIn ? enabledCapabilities.contains(capability) : !disabledCapabilities.contains(capability)
    }

    /// Pinned personas first, then most recently active.
    public static func listOrder(_ lhs: Persona, _ rhs: Persona) -> Bool {
        if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
        return lhs.updatedAt > rhs.updatedAt
    }
}

public struct CreatePersonaRequest: Codable, Sendable {
    public var name: String
    public var instructions: String
    public var avatar: AvatarStyle
    public var providerID: String?
    public var model: String?
    public var disabledCapabilities: Set<PersonaCapability>
    public var enabledCapabilities: Set<PersonaCapability>?

    public init(
        name: String, instructions: String = "", avatar: AvatarStyle = .standard,
        providerID: String? = nil, model: String? = nil, disabledCapabilities: Set<PersonaCapability> = [],
        enabledCapabilities: Set<PersonaCapability> = []
    ) {
        self.name = name
        self.instructions = instructions
        self.avatar = avatar
        self.providerID = providerID
        self.model = model
        self.disabledCapabilities = disabledCapabilities
        self.enabledCapabilities = enabledCapabilities
    }
}

/// Fields left nil are unchanged. `providerID` and `model` must be sent together.
public struct UpdatePersonaRequest: Codable, Sendable {
    public var name: String?
    public var instructions: String?
    public var avatar: AvatarStyle?
    public var providerID: String?
    public var model: String?
    public var disabledCapabilities: Set<PersonaCapability>?
    public var enabledCapabilities: Set<PersonaCapability>?
    public var isPinned: Bool?

    public init(
        name: String? = nil, instructions: String? = nil, avatar: AvatarStyle? = nil,
        providerID: String? = nil, model: String? = nil,
        disabledCapabilities: Set<PersonaCapability>? = nil, enabledCapabilities: Set<PersonaCapability>? = nil,
        isPinned: Bool? = nil
    ) {
        self.name = name
        self.instructions = instructions
        self.avatar = avatar
        self.providerID = providerID
        self.model = model
        self.disabledCapabilities = disabledCapabilities
        self.enabledCapabilities = enabledCapabilities
        self.isPinned = isPinned
    }
}

public struct DisplayItem: Codable, Sendable, Identifiable, Hashable {
    public enum Kind: String, Codable, Sendable {
        case user
        case assistant
        case tool
        case reasoning
        /// A scheduled reminder or task coming due, shown as a small note rather than a bubble.
        case scheduled
    }

    public var id: String
    public var kind: Kind
    public var text: String
    public var toolName: String?
    public var isError: Bool
    /// Web pages behind an assistant reply, set on the last reply of a turn that searched the web.
    public var sources: [WebSource]?
    /// Images the user attached to this message, as refs for `CorvidAPI.image(_:of:)`.
    public var images: [String]?

    public init(
        id: String = UUID().uuidString, kind: Kind, text: String, toolName: String? = nil,
        isError: Bool = false, sources: [WebSource]? = nil, images: [String]? = nil
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.toolName = toolName
        self.isError = isError
        self.sources = sources
        self.images = images
    }
}

public struct WebSource: Codable, Sendable, Hashable, Identifiable {
    public var url: String
    public var title: String
    public var snippet: String
    /// The agent opened the page itself, not just saw it in search results.
    public var wasRead: Bool

    public var id: String { url }

    public init(url: String, title: String, snippet: String = "", wasRead: Bool = false) {
        self.url = url
        self.title = title
        self.snippet = snippet
        self.wasRead = wasRead
    }
}

public struct PersonaDetail: Codable, Sendable {
    public var persona: Persona
    public var items: [DisplayItem]
    public var activeRunID: UUID?
    /// What the persona remembers of older messages it no longer sees directly.
    public var summary: String?

    public init(persona: Persona, items: [DisplayItem], activeRunID: UUID?, summary: String? = nil) {
        self.persona = persona
        self.summary = summary
        self.items = items
        self.activeRunID = activeRunID
    }
}

public struct SendMessageRequest: Codable, Sendable {
    public var text: String
    public var images: [ImageUpload]?
    /// The device's IANA time zone, which the server keeps for reminders and the clock. Older apps don't send it.
    public var timeZone: String?
    public init(text: String, images: [ImageUpload]? = nil, timeZone: String? = nil) {
        self.text = text
        self.images = images
        self.timeZone = timeZone
    }
}

/// An image attached to a message. `data` travels as base64 in JSON.
public struct ImageUpload: Codable, Sendable, Equatable {
    public var mediaType: String
    public var data: Data
    public init(mediaType: String, data: Data) {
        self.mediaType = mediaType
        self.data = data
    }

    public static let maxPerMessage = 4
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
    /// Set only for hosted providers whose key can be set from the app: whether the server has one.
    public var hasAPIKey: Bool?

    public init(id: String, name: String, isReachable: Bool, models: [String], hasAPIKey: Bool? = nil) {
        self.id = id
        self.name = name
        self.isReachable = isReachable
        self.models = models
        self.hasAPIKey = hasAPIKey
    }
}

/// Body of `PUT /api/providers/:id/key`.
public struct SetProviderKeyRequest: Codable, Sendable {
    public var apiKey: String
    public init(apiKey: String) { self.apiKey = apiKey }
}

/// A web search service the server can use with the user's own key.
public struct SearchProviderInfo: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    public var name: String
    /// Where to get a key.
    public var signupURL: URL
    public var hasAPIKey: Bool

    public init(id: String, name: String, signupURL: URL, hasAPIKey: Bool) {
        self.id = id
        self.name = name
        self.signupURL = signupURL
        self.hasAPIKey = hasAPIKey
    }
}

/// Body of `GET /api/search`.
public struct SearchSettingsInfo: Codable, Sendable, Hashable {
    /// The provider `web_search` uses, or nil when none has a key yet.
    public var activeProviderID: String?
    public var providers: [SearchProviderInfo]

    public init(activeProviderID: String?, providers: [SearchProviderInfo]) {
        self.activeProviderID = activeProviderID
        self.providers = providers
    }
}

/// Body of `PUT /api/search/active`.
public struct ChooseSearchProviderRequest: Codable, Sendable {
    public var providerID: String
    public init(providerID: String) { self.providerID = providerID }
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
    /// A short, present-tense line about what the model is doing, like "Searching the web for …".
    case status(String)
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

// MARK: - Scheduling

/// How often a scheduled item repeats. Each occurrence keeps the first one's wall-clock time.
public enum RepeatFrequency: String, Codable, Sendable, CaseIterable {
    case hourly
    case daily
    case weekdays
    case weekly
    case monthly

    public var label: String {
        switch self {
        case .hourly: return "Every hour"
        case .daily: return "Every day"
        case .weekdays: return "Every weekday"
        case .weekly: return "Every week"
        case .monthly: return "Every month"
        }
    }
}

public struct ScheduledItem: Codable, Sendable, Identifiable, Hashable {
    public enum Kind: String, Codable, Sendable {
        /// Sends `message` as-is when it comes due.
        case reminder
        /// Runs the persona with `message` as its instructions, then notifies with the reply.
        case task
    }

    public var id: UUID
    public var personaID: UUID
    public var kind: Kind
    public var title: String
    public var message: String
    /// The first occurrence; repeats are counted from it.
    public var startsAt: Date
    public var repeats: RepeatFrequency?
    /// `nil` once a one-time item has run.
    public var nextRunAt: Date?
    public var isPaused: Bool
    public var createdAt: Date
    public var lastRunAt: Date?
    /// The last run's outcome: the reply preview, or why it failed.
    public var lastResult: String?

    public init(
        id: UUID = UUID(), personaID: UUID, kind: Kind, title: String, message: String,
        startsAt: Date, repeats: RepeatFrequency? = nil, nextRunAt: Date? = nil, isPaused: Bool = false,
        createdAt: Date = Date(), lastRunAt: Date? = nil, lastResult: String? = nil
    ) {
        self.id = id
        self.personaID = personaID
        self.kind = kind
        self.title = title
        self.message = message
        self.startsAt = startsAt
        self.repeats = repeats
        self.nextRunAt = nextRunAt ?? startsAt
        self.isPaused = isPaused
        self.createdAt = createdAt
        self.lastRunAt = lastRunAt
        self.lastResult = lastResult
    }

    public var isFinished: Bool { nextRunAt == nil }
}

/// Body of `PATCH /api/schedules/:id`.
public struct UpdateScheduleRequest: Codable, Sendable {
    public var isPaused: Bool?
    public init(isPaused: Bool? = nil) { self.isPaused = isPaused }
}

/// Body of `POST /api/devices`: where to send push notifications.
public struct RegisterDeviceRequest: Codable, Sendable {
    public enum Environment: String, Codable, Sendable {
        case sandbox
        case production
    }

    /// The APNs device token, hex encoded.
    public var token: String
    public var environment: Environment
    public var name: String?

    public init(token: String, environment: Environment, name: String? = nil) {
        self.token = token
        self.environment = environment
        self.name = name
    }
}

public struct NotificationStatus: Codable, Sendable {
    /// The server has an APNs key and can send pushes.
    public var isConfigured: Bool
    public var deviceCount: Int

    public init(isConfigured: Bool, deviceCount: Int) {
        self.isConfigured = isConfigured
        self.deviceCount = deviceCount
    }
}

// MARK: - Connected apps

/// Where an app's sign-in page sends the browser back to, caught by the app's web sign-in sheet.
public enum ConnectorSignIn {
    public static let callbackScheme = "corvid"
    public static let redirectURI = "corvid://oauth/callback"

    /// The server's own sign-in return page, for sign-in servers that only send browsers back to https
    /// (or localhost) addresses, like Google's. It finishes the sign-in, then sends the browser on to
    /// `redirectURI` with `connector` (or `error`) set, which closes the app's sign-in sheet.
    public static let serverCallbackPath = "oauth/callback"

    /// The address of `serverBaseURL`'s return page, as it has to be registered with the sign-in server.
    /// 127.0.0.1 becomes localhost, the only plain-http host Google takes.
    public static func serverCallbackURL(for serverBaseURL: URL) -> URL {
        var components = URLComponents(url: serverBaseURL, resolvingAgainstBaseURL: false)!
        if components.host == "127.0.0.1" || components.host == "::1" { components.host = "localhost" }
        components.query = nil
        components.fragment = nil
        let base = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = base + "/" + serverCallbackPath
        return components.url!
    }
}

/// How to make the OAuth client an app needs, for sign-in servers that don't let Corvid register itself.
public struct OAuthClientSetup: Codable, Sendable, Hashable {
    /// Apps in the same group, like Gmail and Google Drive, share one client.
    public var group: String
    /// Where to create the client.
    public var setupURL: URL
    public var instructions: String

    public init(group: String, setupURL: URL, instructions: String) {
        self.group = group
        self.setupURL = setupURL
        self.instructions = instructions
    }
}

/// An app or service connected to Corvid through its MCP server.
public struct ConnectorInfo: Codable, Sendable, Identifiable, Hashable {
    public enum Status: String, Codable, Sendable {
        case connected
        /// Never signed in, or the sign-in ran out and couldn't be renewed.
        case needsSignIn
        /// Signed in, but the server couldn't be reached or failed.
        case unavailable
    }

    /// Short and stable, like "notion". Tool names start with it.
    public var id: String
    public var name: String
    public var url: URL
    public var status: Status
    /// Why it's unavailable, when it is.
    public var detail: String?
    /// How many tools it offers, once known.
    public var toolCount: Int?
    /// The catalog entry it was added from, if any.
    public var catalogID: String?
    /// Sign-in uses the user's own OAuth client and comes back through the server's return page.
    public var signsInThroughServer: Bool

    public init(id: String, name: String, url: URL, status: Status, detail: String? = nil, toolCount: Int? = nil,
                catalogID: String? = nil, signsInThroughServer: Bool = false) {
        self.id = id
        self.name = name
        self.url = url
        self.status = status
        self.detail = detail
        self.toolCount = toolCount
        self.catalogID = catalogID
        self.signsInThroughServer = signsInThroughServer
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        url = try container.decode(URL.self, forKey: .url)
        status = try container.decode(Status.self, forKey: .status)
        detail = try container.decodeIfPresent(String.self, forKey: .detail)
        toolCount = try container.decodeIfPresent(Int.self, forKey: .toolCount)
        catalogID = try container.decodeIfPresent(String.self, forKey: .catalogID)
        // Sent by servers from before users could bring their own OAuth clients.
        signsInThroughServer = try container.decodeIfPresent(Bool.self, forKey: .signsInThroughServer) ?? false
    }
}

/// An app Corvid knows how to connect to.
public struct ConnectorCatalogEntry: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    public var name: String
    public var url: URL
    public var summary: String
    /// Set when the user has to bring their own OAuth client to connect it.
    public var oauthClientSetup: OAuthClientSetup?
    /// The server already has a client for this entry's group, so it can connect without asking for one.
    public var hasOAuthClient: Bool

    public init(id: String, name: String, url: URL, summary: String, oauthClientSetup: OAuthClientSetup? = nil, hasOAuthClient: Bool = false) {
        self.id = id
        self.name = name
        self.url = url
        self.summary = summary
        self.oauthClientSetup = oauthClientSetup
        self.hasOAuthClient = hasOAuthClient
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        url = try container.decode(URL.self, forKey: .url)
        summary = try container.decode(String.self, forKey: .summary)
        // Sent by servers from before users could bring their own OAuth clients.
        oauthClientSetup = try container.decodeIfPresent(OAuthClientSetup.self, forKey: .oauthClientSetup)
        hasOAuthClient = try container.decodeIfPresent(Bool.self, forKey: .hasOAuthClient) ?? false
    }
}

/// Body of `GET /api/connectors`.
public struct ConnectorList: Codable, Sendable, Hashable {
    public var connectors: [ConnectorInfo]
    public var catalog: [ConnectorCatalogEntry]

    public init(connectors: [ConnectorInfo], catalog: [ConnectorCatalogEntry]) {
        self.connectors = connectors
        self.catalog = catalog
    }
}

/// Body of `POST /api/connectors`: a catalog entry, or any MCP server by URL.
public struct AddConnectorRequest: Codable, Sendable {
    public var catalogID: String?
    public var name: String?
    public var url: URL?
    /// The user's own OAuth client, for sign-in servers that don't let Corvid register itself.
    public var oauthClientID: String?
    public var oauthClientSecret: String?

    public init(catalogID: String, oauthClientID: String? = nil, oauthClientSecret: String? = nil) {
        self.catalogID = catalogID
        self.oauthClientID = oauthClientID
        self.oauthClientSecret = oauthClientSecret
    }

    public init(name: String, url: URL, oauthClientID: String? = nil, oauthClientSecret: String? = nil) {
        self.name = name
        self.url = url
        self.oauthClientID = oauthClientID
        self.oauthClientSecret = oauthClientSecret
    }
}

/// Body of `POST /api/connectors/:id/sign-in`.
public struct StartConnectorSignInRequest: Codable, Sendable {
    public var redirectURI: String
    public init(redirectURI: String = ConnectorSignIn.redirectURI) { self.redirectURI = redirectURI }
}

public struct StartConnectorSignInResponse: Codable, Sendable {
    /// Open this in a web sign-in sheet; it ends at the redirect URI.
    public var authorizationURL: URL
    public init(authorizationURL: URL) { self.authorizationURL = authorizationURL }
}

/// Body of `POST /api/connectors/sign-in/finish`: the redirect URL the sign-in page ended at.
public struct FinishConnectorSignInRequest: Codable, Sendable {
    public var callbackURL: URL
    public init(callbackURL: URL) { self.callbackURL = callbackURL }
}
