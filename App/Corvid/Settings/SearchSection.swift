import CorvidClient
import SwiftUI

/// Web search providers: the user brings their own key for any of them and picks which one searches.
/// Keys are saved on the server, never on this device.
struct SearchSection: View {
    @Environment(ServerConnection.self) private var connection
    @State private var info: SearchSettingsInfo?
    @State private var errorMessage: String?

    var body: some View {
        Section {
            if let info {
                let withKeys = info.providers.filter(\.hasAPIKey)
                if withKeys.isEmpty {
                    Text("Add an API key from any provider below to turn on web search.")
                        .foregroundStyle(.secondary)
                } else {
                    Picker("Search with", selection: Binding(
                        get: { info.activeProviderID ?? withKeys[0].id },
                        set: { id in Task { await update { try await connection.api.chooseSearchProvider(id) } } }
                    )) {
                        ForEach(withKeys) { Text($0.name).tag($0.id) }
                    }
                }
                ForEach(info.providers) { provider in
                    SearchProviderRow(provider: provider) { key in
                        await update {
                            if let key {
                                try await connection.api.setSearchKey(key, for: provider.id)
                            } else {
                                try await connection.api.removeSearchKey(for: provider.id)
                            }
                        }
                    }
                }
            } else if errorMessage == nil {
                ProgressView()
            }
            if let errorMessage {
                Text(errorMessage).font(.callout).foregroundStyle(.red)
            }
        } header: {
            Text("Web Search")
        } footer: {
            Text("Keys are saved on the server running Corvid, not on this device.")
        }
        .task(id: connection.settings) {
            await update { try await connection.api.searchSettings() }
        }
    }

    /// Runs a call that returns the new settings and shows them, or shows its error.
    /// Returns whether it worked.
    @discardableResult
    private func update(_ call: () async throws -> SearchSettingsInfo) async -> Bool {
        do {
            info = try await call()
            errorMessage = nil
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }
}

private struct SearchProviderRow: View {
    let provider: SearchProviderInfo
    /// Saves a key, or removes it when passed nil. Returns whether it worked.
    let save: (String?) async -> Bool
    @State private var keyText = ""
    @State private var saving = false

    var body: some View {
        if provider.hasAPIKey {
            LabeledContent(provider.name) {
                Button("Remove Key", role: .destructive) { Task { await run(nil) } }
                    .disabled(saving)
            }
        } else {
            DisclosureGroup(provider.name) {
                SecureField("API key", text: $keyText)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .onSubmit { Task { await run(keyText) } }
                Button(saving ? "Saving…" : "Save Key") { Task { await run(keyText) } }
                    .disabled(saving || keyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Link("Get a key", destination: provider.signupURL)
            }
        }
    }

    private func run(_ key: String?) async {
        saving = true
        defer { saving = false }
        if await save(key) { keyText = "" }
    }
}
