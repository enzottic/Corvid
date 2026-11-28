import CorvidClient
import SwiftUI

enum PreferenceKey {
    static let showsThinking = "showsThinking"
}

struct SettingsView: View {
    @Environment(ServerConnection.self) private var connection
    @Environment(ModelCatalog.self) private var catalog
    @Environment(PersonaListModel.self) private var personaList
    @Environment(\.dismiss) private var dismiss
    @State private var urlText = ""
    @State private var token = ""
    @State private var status: String?
    @State private var testing = false
    @AppStorage(PreferenceKey.showsThinking) private var showsThinking = true

    var body: some View {
        Form {
            Section {
                TextField("Server URL", text: $urlText)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
                SecureField("Token (optional)", text: $token)
            } header: {
                Text("Server")
            } footer: {
                Text("Simulator or Mac: http://127.0.0.1:8080. Phone: your Mac's Tailscale HTTPS address from `tailscale serve`.")
            }

            Section {
                Button(testing ? "Testing…" : "Test Connection") { Task { await test() } }
                    .disabled(testing || parsedSettings == nil)
                if let status {
                    Text(status).font(.callout).foregroundStyle(.secondary)
                }
            }

            Section {
                Toggle("Show thinking", isOn: $showsThinking)
            } header: {
                Text("Chat")
            } footer: {
                Text("Includes tool steps.")
            }

            NotificationSection()

            ScheduleSection(personaName: { personaList.persona($0)?.name })

            MemorySection()

            SearchSection()

            ConnectorsSection()

            ForEach(catalog.providers) { provider in
                ProviderSection(provider: provider)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    if let settings = parsedSettings { connection.update(settings) }
                    dismiss()
                }
                .disabled(parsedSettings == nil)
            }
            #if os(iOS)
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            #endif
        }
        .onAppear {
            urlText = connection.settings.baseURL.absoluteString
            token = connection.settings.token ?? ""
        }
    }

    private var parsedSettings: CorvidConnection? {
        guard let url = URL(string: urlText.trimmingCharacters(in: .whitespaces)),
              let scheme = url.scheme, ["http", "https"].contains(scheme), url.host != nil
        else { return nil }
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        return CorvidConnection(baseURL: url, token: token.isEmpty ? nil : token)
    }

    private func test() async {
        guard let connection = parsedSettings else { return }
        testing = true
        defer { testing = false }
        let api = CorvidAPI(connection: connection)
        do {
            let list = try await api.models()
            let count = list.providers.reduce(0) { $0 + $1.models.count }
            status = "Connected. \(count) model(s) available."
        } catch {
            status = error.localizedDescription
        }
    }
}

/// One provider's models, plus a key field for hosted providers. The key is saved on the server, never on this device.
private struct ProviderSection: View {
    let provider: ProviderModels
    @Environment(ServerConnection.self) private var connection
    @Environment(ModelCatalog.self) private var catalog
    @State private var keyText = ""
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        Section {
            if let hasKey = provider.hasAPIKey {
                if hasKey {
                    LabeledContent("API key") {
                        Button("Remove", role: .destructive) { Task { await save(nil) } }
                            .disabled(saving)
                    }
                } else {
                    SecureField("API key", text: $keyText)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .onSubmit { Task { await save(keyText) } }
                    Button(saving ? "Saving…" : "Save Key") { Task { await save(keyText) } }
                        .disabled(saving || keyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if let error {
                    Text(error).font(.callout).foregroundStyle(.red)
                }
            }
            if !provider.isReachable, provider.hasAPIKey != false {
                Label(provider.hasAPIKey == nil ? "Not running" : "Not reachable", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
            }
            if provider.models.count > 8 {
                DisclosureGroup("\(provider.models.count) models") {
                    ForEach(provider.models, id: \.self) { Text($0) }
                }
            } else {
                ForEach(provider.models, id: \.self) { Text($0) }
            }
        } header: {
            Text(provider.name)
        } footer: {
            if provider.hasAPIKey != nil {
                Text(provider.hasAPIKey == true
                     ? "A key is saved on the server."
                     : "Saved on the server running Corvid, not on this device.")
            }
        }
    }

    private func save(_ key: String?) async {
        saving = true
        defer { saving = false }
        do {
            if let key {
                try await connection.api.setProviderKey(key, for: provider.id)
            } else {
                try await connection.api.removeProviderKey(for: provider.id)
            }
            keyText = ""
            error = nil
            await catalog.refresh()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
