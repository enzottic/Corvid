import CorvidClient
import SwiftUI

enum PreferenceKey {
    static let showsThinking = "showsThinking"
}

struct SettingsView: View {
    @Environment(ServerConnection.self) private var connection
    @Environment(ModelCatalog.self) private var catalog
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
                Text("Shows the model's reasoning and tool steps above each reply.")
            }

            MemorySection()

            ForEach(catalog.providers) { provider in
                Section(provider.name) {
                    if !provider.isReachable {
                        Label("Not running", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(provider.models, id: \.self) { name in
                        Text(name)
                    }
                }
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
