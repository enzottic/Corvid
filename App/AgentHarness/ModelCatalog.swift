import Foundation
import HarnessClient
import Observation

@Observable
@MainActor
final class ModelCatalog {
    private(set) var providers: [ProviderModels] = []
    private let connection: ServerConnection

    init(connection: ServerConnection) {
        self.connection = connection
    }

    var reachableProviders: [ProviderModels] {
        providers.filter(\.isReachable)
    }

    func refresh() async {
        providers = (try? await connection.api.models().providers) ?? []
    }
}
