import Foundation
import HarnessClient
import Observation

@Observable
@MainActor
final class ServerConnection {
    private(set) var settings: HarnessConnection
    private(set) var api: HarnessAPI

    init() {
        let settings = ConnectionSettingsStore.load()
        self.settings = settings
        self.api = HarnessAPI(connection: settings)
    }

    func update(_ settings: HarnessConnection) {
        ConnectionSettingsStore.save(settings)
        self.settings = settings
        self.api = HarnessAPI(connection: settings)
    }
}

enum ConnectionSettingsStore {
    private static let urlKey = "serverURL"
    private static let tokenAccount = "serverToken"

    static func load() -> HarnessConnection {
        let url = UserDefaults.standard.string(forKey: urlKey).flatMap(URL.init(string:))
            ?? HarnessConnection.localDefault.baseURL
        return HarnessConnection(baseURL: url, token: Keychain.read(tokenAccount))
    }

    static func save(_ settings: HarnessConnection) {
        UserDefaults.standard.set(settings.baseURL.absoluteString, forKey: urlKey)
        Keychain.write(tokenAccount, settings.token)
    }
}
