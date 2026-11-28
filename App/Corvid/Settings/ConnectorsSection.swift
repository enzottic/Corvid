import AuthenticationServices
import CorvidClient
import SwiftUI

/// Apps and services connected through their MCP servers. Sign-ins are saved on the server, never on this device.
struct ConnectorsSection: View {
    @Environment(ServerConnection.self) private var connection
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    @State private var list: ConnectorList?
    @State private var errorMessage: String?
    /// The connector or catalog entry being worked on.
    @State private var busyID: String?
    @State private var customName = ""
    @State private var customURL = ""

    var body: some View {
        Section {
            if let list {
                if list.connectors.isEmpty {
                    Text("Connect an app and every persona can use it.")
                        .foregroundStyle(.secondary)
                }
                ForEach(list.connectors) { connector in
                    ConnectorRow(
                        connector: connector,
                        busy: busyID == connector.id,
                        signIn: { Task { await signIn(connector.id) } },
                        remove: { Task { await remove(connector.id) } }
                    )
                }
                ForEach(list.catalog) { entry in
                    LabeledContent {
                        Button(busyID == entry.id ? "Connecting…" : "Connect") {
                            Task { await add(AddConnectorRequest(catalogID: entry.id), busyID: entry.id) }
                        }
                        .disabled(busyID != nil)
                    } label: {
                        Text(entry.name)
                        Text(entry.summary)
                    }
                }
                DisclosureGroup("Other App (MCP Server)") {
                    TextField("Name", text: $customName)
                    TextField("https://example.com/mcp", text: $customURL)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                    Button(busyID == "custom" ? "Connecting…" : "Connect") {
                        guard let url = customURLValue else { return }
                        Task {
                            if await add(AddConnectorRequest(name: customName, url: url), busyID: "custom") {
                                customName = ""
                                customURL = ""
                            }
                        }
                    }
                    .disabled(busyID != nil || customURLValue == nil || customName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } else if errorMessage == nil {
                ProgressView()
            }
            if let errorMessage {
                Text(errorMessage).font(.callout).foregroundStyle(.red)
            }
        } header: {
            Text("Connected Apps")
        } footer: {
            Text("Every persona can use connected apps. Changes in an app, like editing a page, wait for your OK. Sign-ins are saved on the server running Corvid, not on this device.")
        }
        .task(id: connection.settings) { await reload() }
    }

    private var customURLValue: URL? {
        URL(string: customURL.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.host() == nil ? nil : $0 }
    }

    private func reload() async {
        do {
            list = try await connection.api.connectors()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Adds an app, then signs in right away if it needs it. Returns whether it was added.
    @discardableResult
    private func add(_ request: AddConnectorRequest, busyID id: String) async -> Bool {
        busyID = id
        defer { busyID = nil }
        do {
            let added = try await connection.api.addConnector(request)
            await reload()
            if added.status == .needsSignIn { await signIn(added.id) }
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    private func signIn(_ id: String) async {
        busyID = id
        defer { busyID = nil }
        do {
            let url = try await connection.api.startConnectorSignIn(id)
            let callback = try await webAuthenticationSession.authenticate(using: url, callbackURLScheme: ConnectorSignIn.callbackScheme)
            _ = try await connection.api.finishConnectorSignIn(callbackURL: callback)
            await reload()
        } catch ASWebAuthenticationSessionError.canceledLogin {
            await reload()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func remove(_ id: String) async {
        busyID = id
        defer { busyID = nil }
        do {
            try await connection.api.removeConnector(id)
            await reload()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct ConnectorRow: View {
    let connector: ConnectorInfo
    let busy: Bool
    let signIn: () -> Void
    let remove: () -> Void

    var body: some View {
        LabeledContent {
            HStack {
                if connector.status == .needsSignIn {
                    Button(busy ? "Signing In…" : "Sign In", action: signIn).disabled(busy)
                }
                Button("Remove", role: .destructive, action: remove).disabled(busy)
            }
        } label: {
            Text(connector.name)
            Text(statusText).foregroundStyle(connector.status == .connected ? Color.secondary : Color.orange)
        }
    }

    private var statusText: String {
        switch connector.status {
        case .connected:
            return connector.toolCount.map { "Connected · \($0) tool\($0 == 1 ? "" : "s")" } ?? "Connected"
        case .needsSignIn:
            return "Needs signing in"
        case .unavailable:
            return connector.detail ?? "Can't be reached right now"
        }
    }
}
