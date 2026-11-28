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
    @State private var customClientID = ""
    @State private var customClientSecret = ""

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
                        signIn: { Task { await signIn(connector) } },
                        remove: { Task { await remove(connector.id) } }
                    )
                }
                ForEach(list.catalog.filter { $0.oauthClientSetup != nil }) { entry in
                    OAuthClientForm(
                        entry: entry,
                        redirectURI: ConnectorSignIn.serverCallbackURL(for: connection.settings.baseURL),
                        busy: busyID == entry.id,
                        disabled: busyID != nil
                    ) { clientID, secret in
                        await add(AddConnectorRequest(catalogID: entry.id, oauthClientID: clientID, oauthClientSecret: secret), busyID: entry.id)
                    }
                }
                ForEach(list.catalog.filter { $0.oauthClientSetup == nil }) { entry in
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
                    TextField("OAuth client ID (optional)", text: $customClientID)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                    if !customClientID.trimmingCharacters(in: .whitespaces).isEmpty {
                        SecureField("Client secret", text: $customClientSecret)
                        LabeledContent("Redirect URI") {
                            Text(ConnectorSignIn.serverCallbackURL(for: connection.settings.baseURL).absoluteString)
                                .textSelection(.enabled).font(.callout.monospaced())
                        }
                    }
                    Text("Only needed when the app's sign-in server doesn't let Corvid register itself.")
                        .font(.callout).foregroundStyle(.secondary)
                    Button(busyID == "custom" ? "Connecting…" : "Connect") {
                        guard let url = customURLValue else { return }
                        Task {
                            let request = AddConnectorRequest(
                                name: customName, url: url,
                                oauthClientID: customClientID, oauthClientSecret: customClientSecret
                            )
                            if await add(request, busyID: "custom") {
                                customName = ""
                                customURL = ""
                                customClientID = ""
                                customClientSecret = ""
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
            if added.status == .needsSignIn { await signIn(added) }
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    private func signIn(_ connector: ConnectorInfo) async {
        busyID = connector.id
        defer { busyID = nil }
        do {
            // Apps signed in with the user's own client (like Google) return to the server's page, which finishes
            // the sign-in and then sends the browser on to the app's address.
            let redirectURI = connector.signsInThroughServer
                ? ConnectorSignIn.serverCallbackURL(for: connection.settings.baseURL).absoluteString
                : ConnectorSignIn.redirectURI
            let url = try await connection.api.startConnectorSignIn(connector.id, redirectURI: redirectURI)
            let callback = try await webAuthenticationSession.authenticate(using: url, callbackURLScheme: ConnectorSignIn.callbackScheme)
            let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if let error = items.first(where: { $0.name == "error" })?.value, connector.signsInThroughServer {
                errorMessage = error
            } else if !connector.signsInThroughServer {
                _ = try await connection.api.finishConnectorSignIn(callbackURL: callback)
            }
            await reload()
        } catch ASWebAuthenticationSessionError.canceledLogin {
            await reload()
            if connector.signsInThroughServer {
                // A wrong redirect address shows only on the sign-in server's own page, so say what to check.
                let uri = ConnectorSignIn.serverCallbackURL(for: connection.settings.baseURL).absoluteString
                errorMessage = "Sign-in was closed. If it showed an error like redirect_uri_mismatch, add \(uri) as an authorized redirect URI on your OAuth client."
            }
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

/// Connecting an app whose sign-in needs the user's own OAuth client, like Gmail or Google Drive.
private struct OAuthClientForm: View {
    let entry: ConnectorCatalogEntry
    let redirectURI: URL
    let busy: Bool
    let disabled: Bool
    /// Adds the app with this client. Returns whether it worked.
    let connect: (_ clientID: String, _ secret: String) async -> Bool
    @State private var clientID = ""
    @State private var secret = ""

    var body: some View {
        DisclosureGroup {
            if let setup = entry.oauthClientSetup {
                Text(setup.instructions).font(.callout).foregroundStyle(.secondary)
                Link("Open Google Cloud setup", destination: setup.setupURL)
                LabeledContent("Redirect URI") {
                    Text(redirectURI.absoluteString).textSelection(.enabled).font(.callout.monospaced())
                }
                if redirectURI.scheme == "http", redirectURI.host() != "localhost" {
                    Text("Google only returns to https addresses or localhost. Connect to Corvid through its Tailscale HTTPS address first.")
                        .font(.callout).foregroundStyle(.orange)
                }
            }
            if entry.hasOAuthClient {
                Text("Uses the OAuth client you saved for another app. To use a different one, paste it here.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            TextField("Client ID", text: $clientID)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            SecureField("Client secret", text: $secret)
            Button(busy ? "Connecting…" : "Connect") {
                Task {
                    if await connect(clientID, secret) {
                        clientID = ""
                        secret = ""
                    }
                }
            }
            .disabled(disabled || (!entry.hasOAuthClient && clientID.trimmingCharacters(in: .whitespaces).isEmpty))
        } label: {
            Text(entry.name)
            Text(entry.summary)
        }
    }
}
