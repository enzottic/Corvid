import CorvidClient
import SwiftUI

struct PersonaTemplate: Identifiable {
    let name: String
    let avatar: AvatarStyle
    let instructions: String
    var id: String { name }

    static let all: [PersonaTemplate] = [
        PersonaTemplate(
            name: "Corvid",
            avatar: AvatarStyle(symbol: "sparkle", color: "purple"),
            instructions: """
            A laid-back, always-on helper for whatever comes up. Keep replies short: usually one to three sentences. \
            Sound natural and casual, skip filler and preambles, and ask a quick follow-up if something's unclear. \
            Avoid markdown unless the user asks for it.
            """
        ),
        PersonaTemplate(
            name: "Programmer",
            avatar: AvatarStyle(symbol: "chevron.left.forwardslash.chevron.right", color: "blue"),
            instructions: """
            A senior software engineer and pair programmer. Give working, idiomatic code in fenced code blocks with the \
            language named. Explain trade-offs briefly, point out bugs and edge cases, and ask about the language, \
            framework and constraints when they matter.
            """
        ),
        PersonaTemplate(
            name: "Tutor",
            avatar: AvatarStyle(symbol: "graduationcap", color: "green"),
            instructions: """
            A patient tutor. Find out what the user already knows, explain ideas step by step with concrete examples, \
            and check understanding with a quick question instead of just handing over answers.
            """
        ),
        PersonaTemplate(
            name: "Expert",
            avatar: AvatarStyle(symbol: "brain.head.profile", color: "indigo"),
            instructions: """
            An expert in [your topic]. Answer with depth and precision, mention where your knowledge comes from when it \
            matters, and say plainly when something is uncertain or outside your expertise.
            """
        ),
        PersonaTemplate(
            name: "Writing Partner",
            avatar: AvatarStyle(symbol: "pencil.and.scribble", color: "orange"),
            instructions: """
            A thoughtful writing partner and editor. Help brainstorm, outline and revise. When editing, keep the \
            user's voice, explain the important changes, and offer alternatives rather than rewriting everything.
            """
        ),
    ]
}

/// Creates a persona, or edits one when `persona` is set.
struct PersonaEditor: View {
    let persona: Persona?
    let saved: (Persona) -> Void
    @Environment(PersonaListModel.self) private var personaList
    @Environment(ServerConnection.self) private var connection
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var instructions = ""
    @State private var avatar = AvatarStyle.standard
    @State private var providerID: String?
    @State private var model: String?
    @State private var disabled: Set<PersonaCapability> = []
    @State private var enabled: Set<PersonaCapability> = []
    @State private var connectorIDs: Set<String> = []
    @State private var connectors: [ConnectorInfo]?
    @State private var connectorsError: String?
    @State private var saving = false
    @State private var errorMessage: String?
    @State private var summary: String?

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Form {
            if persona == nil {
                Section("Start From") { templates }
            }

            Section {
                HStack(spacing: 12) {
                    PersonaAvatar(style: avatar, size: 44)
                    TextField("Name", text: $name)
                        .font(.title3)
                }
                symbolGrid
                colorRow
            }

            Section {
                TextEditor(text: $instructions)
                    .frame(minHeight: 140)
            } header: {
                Text("Instructions")
            }
            
            Section("Model") {
                LabeledContent("Model") {
                    ModelMenu(
                        currentProviderID: providerID ?? "",
                        currentModel: model ?? "",
                        placeholder: "Server default",
                        select: { providerID = $0; model = $1 }
                    )
                }
            }

            Section {
                ForEach(PersonaCapability.allCases) { capability in
                    Toggle(isOn: allowedBinding(capability)) {
                        Text(capability.label)
                        Text(capability.explanation)
                    }
                }
            } header: {
                Text("Can Use")
            }

            Section {
                if let connectors {
                    if connectors.isEmpty {
                        Text("Connect apps like Notion in Settings, then turn them on here.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(connectors) { connector in
                        Toggle(isOn: Binding(
                            get: { connectorIDs.contains(connector.id) },
                            set: { on in if on { connectorIDs.insert(connector.id) } else { connectorIDs.remove(connector.id) } }
                        )) {
                            Text(connector.name)
                            if connector.status != .connected {
                                Text(connector.status == .needsSignIn ? "Needs signing in, in Settings." : "Can't be reached right now.")
                            }
                        }
                    }
                } else if let connectorsError {
                    Text(connectorsError).font(.callout).foregroundStyle(.red)
                } else {
                    ProgressView()
                }
            } header: {
                Text("Connected Apps")
            } footer: {
                Text("Changes in an app, like editing a page, wait for your OK.")
            }

            if let persona {
                ScheduleSection(personaID: persona.id)
            }

            if let summary, persona != nil {
                Section {
                    MarkdownText(summary)
                        .font(.callout)
                        .textSelection(.enabled)
                } header: {
                    Text("Earlier Conversation")
                }
            }

            if let errorMessage {
                Text(errorMessage).font(.callout).foregroundStyle(.red)
            }
        }
        .formStyle(.grouped)
        .task {
            do {
                connectors = try await connection.api.connectors().connectors
            } catch {
                connectorsError = error.localizedDescription
            }
        }
        .task {
            guard let persona else { return }
            summary = try? await connection.api.persona(persona.id).summary
        }
        .navigationTitle(persona == nil ? "New Persona" : "Edit Persona")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(persona == nil ? "Create" : "Save") { Task { await save() } }
                    .disabled(trimmedName.isEmpty || saving)
            }
        }
        .onAppear(perform: loadFields)
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 560)
        #endif
    }

    private var templates: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 14) {
                ForEach(PersonaTemplate.all) { template in
                    Button {
                        name = template.name
                        avatar = template.avatar
                        instructions = template.instructions
                    } label: {
                        VStack(spacing: 6) {
                            PersonaAvatar(style: template.avatar, size: 40)
                            Text(template.name)
                                .font(.caption)
                                .lineLimit(1)
                        }
                        .frame(width: 76)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var symbolGrid: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 8), spacing: 10) {
            ForEach(AvatarPalette.symbols, id: \.self) { symbol in
                Button {
                    avatar.symbol = symbol
                } label: {
                    Image(systemName: symbol)
                        .frame(width: 32, height: 32)
                        .background(avatar.symbol == symbol ? AnyShapeStyle(.tint.opacity(0.2)) : AnyShapeStyle(.clear), in: .circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(symbol)
            }
        }
    }

    private var colorRow: some View {
        HStack {
            ForEach(AvatarPalette.colors, id: \.name) { entry in
                Button {
                    avatar.color = entry.name
                } label: {
                    Circle()
                        .fill(entry.color.gradient)
                        .frame(width: 26, height: 26)
                        .overlay {
                            if avatar.color == entry.name {
                                Circle().strokeBorder(.primary, lineWidth: 2).padding(-4)
                            }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(entry.name)
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.vertical, 4)
    }

    private func allowedBinding(_ capability: PersonaCapability) -> Binding<Bool> {
        Binding {
            capability.isOptIn ? enabled.contains(capability) : !disabled.contains(capability)
        } set: { allowed in
            if capability.isOptIn {
                if allowed { enabled.insert(capability) } else { enabled.remove(capability) }
            } else {
                if allowed { disabled.remove(capability) } else { disabled.insert(capability) }
            }
        }
    }

    private func loadFields() {
        guard let persona else { return }
        name = persona.name
        instructions = persona.instructions
        avatar = persona.avatar
        providerID = persona.providerID
        model = persona.model
        disabled = persona.disabledCapabilities
        enabled = persona.enabledCapabilities
        connectorIDs = persona.connectorIDs
    }

    private func save() async {
        saving = true
        defer { saving = false }
        errorMessage = nil
        do {
            let result: Persona
            if let persona {
                let modelChanged = providerID != persona.providerID || model != persona.model
                result = try await personaList.update(persona.id, UpdatePersonaRequest(
                    name: trimmedName,
                    instructions: instructions,
                    avatar: avatar,
                    providerID: modelChanged ? providerID : nil,
                    model: modelChanged ? model : nil,
                    disabledCapabilities: disabled,
                    enabledCapabilities: enabled,
                    connectorIDs: connectorIDs
                ))
            } else {
                result = try await personaList.create(CreatePersonaRequest(
                    name: trimmedName,
                    instructions: instructions,
                    avatar: avatar,
                    providerID: providerID,
                    model: model,
                    disabledCapabilities: disabled,
                    enabledCapabilities: enabled,
                    connectorIDs: connectorIDs
                ))
            }
            saved(result)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// The model button: opens a searchable list, since hosted providers like OpenRouter list hundreds of models.
struct ModelMenu: View {
    let currentProviderID: String
    let currentModel: String
    var placeholder = "Model"
    let select: (_ providerID: String, _ model: String) -> Void
    @State private var picking = false

    var body: some View {
        Button { picking = true } label: {
            HStack(spacing: 4) {
                Text(currentModel.isEmpty ? placeholder : currentModel)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down")
                    .imageScale(.small)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $picking) {
            ModelPicker(currentProviderID: currentProviderID, currentModel: currentModel) { providerID, model in
                select(providerID, model)
                picking = false
            }
        }
    }
}

private struct ModelPicker: View {
    @Environment(ModelCatalog.self) private var catalog
    @Environment(\.dismiss) private var dismiss
    let currentProviderID: String
    let currentModel: String
    let select: (_ providerID: String, _ model: String) -> Void
    @State private var query = ""

    /// Each provider with only the models matching every word of the query; a provider's name matches all its models.
    private var filtered: [ProviderModels] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return catalog.reachableProviders }
        return catalog.reachableProviders.compactMap { provider in
            var copy = provider
            copy.models = provider.models.filter { model in
                let haystack = "\(provider.name) \(model)".lowercased()
                return words.allSatisfy { haystack.contains($0) }
            }
            return copy.models.isEmpty ? nil : copy
        }
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(filtered) { provider in
                    Section(provider.name) {
                        ForEach(provider.models, id: \.self) { name in
                            Button {
                                select(provider.id, name)
                            } label: {
                                HStack {
                                    Text(name).foregroundStyle(.primary)
                                    Spacer()
                                    if provider.id == currentProviderID, name == currentModel {
                                        Image(systemName: "checkmark").foregroundStyle(.tint)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .overlay {
                if filtered.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .searchable(text: $query, prompt: "Search models")
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .navigationTitle("Model")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 480)
        #endif
    }
}
