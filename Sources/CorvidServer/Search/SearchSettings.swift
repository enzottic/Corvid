import Foundation
import CorvidShared

/// The user's search API keys and which provider `web_search` uses, settable from the app.
///
/// Keys live in `search-<id>-api-key` files in the data directory, owner-only, like the model provider keys.
/// A key from the launch environment (`BRAVE_API_KEY` and so on) is the starting value and a file wins over it,
/// so a key removed from the app stays removed. The chosen provider is kept in `search-provider`; when none
/// is chosen, or the chosen one has no key, the first provider with a key is used.
actor SearchSettings {
    enum SettingsError: Error { case unknownProvider, noKey }

    private let directory: URL
    private let providers: [any SearchProvider]
    private var keys: [String: String] = [:]
    private var chosenID: String?

    init(directory: URL, providers: [any SearchProvider] = SearchProviders.all,
         environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.directory = directory
        self.providers = providers
        for provider in providers {
            if let key = environment[provider.environmentKey], !key.isEmpty { keys[provider.id] = key }
            if let saved = try? String(contentsOf: Self.keyFile(for: provider.id, in: directory), encoding: .utf8) {
                let key = saved.trimmingCharacters(in: .whitespacesAndNewlines)
                keys[provider.id] = key.isEmpty ? nil : key
            }
        }
        let saved = (try? String(contentsOf: Self.choiceFile(in: directory), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        chosenID = saved.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The provider searches go to, with its key, or nil when no provider has a key.
    func activeProvider() -> (any SearchProvider, String)? {
        guard let id = activeID, let provider = providers.first(where: { $0.id == id }), let key = keys[id] else {
            return nil
        }
        return (provider, key)
    }

    var activeID: String? {
        if let chosenID, keys[chosenID] != nil { return chosenID }
        return providers.first { keys[$0.id] != nil }?.id
    }

    func info() -> SearchSettingsInfo {
        SearchSettingsInfo(
            activeProviderID: activeID,
            providers: providers.map {
                SearchProviderInfo(id: $0.id, name: $0.name, signupURL: $0.signupURL, hasAPIKey: keys[$0.id] != nil)
            }
        )
    }

    /// Saves `key` for provider `id`, or removes it when `key` is nil or blank.
    func setKey(_ key: String?, for id: String) throws {
        guard providers.contains(where: { $0.id == id }) else { throw SettingsError.unknownProvider }
        let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // An empty file (not a missing one) so a key from the launch environment doesn't come back on restart.
        try writeOwnerOnly(trimmed, to: Self.keyFile(for: id, in: directory), in: directory)
        keys[id] = trimmed.isEmpty ? nil : trimmed
    }

    /// Makes `id` the provider searches go to. It needs a key first.
    func choose(_ id: String) throws {
        guard providers.contains(where: { $0.id == id }) else { throw SettingsError.unknownProvider }
        guard keys[id] != nil else { throw SettingsError.noKey }
        try writeOwnerOnly(id, to: Self.choiceFile(in: directory), in: directory)
        chosenID = id
    }

    static func keyFile(for id: String, in directory: URL) -> URL {
        directory.appendingPathComponent("search-\(id)-api-key")
    }

    private static func choiceFile(in directory: URL) -> URL {
        directory.appendingPathComponent("search-provider")
    }
}
