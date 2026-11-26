import Foundation
import CorvidClient
import Observation

@Observable
@MainActor
final class ServerConnection {
    private(set) var settings: CorvidConnection
    private(set) var api: CorvidAPI

    init() {
        let settings = ConnectionSettingsStore.load()
        self.settings = settings
        self.api = CorvidAPI(connection: settings)
    }

    func update(_ settings: CorvidConnection) {
        ConnectionSettingsStore.save(settings)
        self.settings = settings
        self.api = CorvidAPI(connection: settings)
    }
}

enum ConnectionSettingsStore {
    private static let urlKey = "serverURL"
    private static let tokenAccount = "serverToken"

    static func load() -> CorvidConnection {
        let url = UserDefaults.standard.string(forKey: urlKey).flatMap(URL.init(string:))
            ?? CorvidConnection.localDefault.baseURL
        return CorvidConnection(baseURL: url, token: Keychain.read(tokenAccount))
    }

    static func save(_ settings: CorvidConnection) {
        UserDefaults.standard.set(settings.baseURL.absoluteString, forKey: urlKey)
        Keychain.write(tokenAccount, settings.token)
    }
}
