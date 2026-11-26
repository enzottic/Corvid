import CorvidClient
import SwiftUI

struct MemorySection: View {
    @Environment(ServerConnection.self) private var connection
    @State private var facts: [MemoryFact] = []
    @State private var errorMessage: String?
    @State private var isConfirmingForgetAll = false

    var body: some View {
        Section {
            if facts.isEmpty {
                Text("Nothing saved yet.")
                    .foregroundStyle(.secondary)
            }
            ForEach(facts) { fact in
                HStack {
                    Text(fact.text)
                    #if os(macOS)
                    Spacer()
                    Button("Forget", systemImage: "trash", role: .destructive) { forget(fact) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                    #endif
                }
                .contextMenu {
                    Button("Forget", systemImage: "trash", role: .destructive) { forget(fact) }
                }
            }
            .onDelete { offsets in offsets.map { facts[$0] }.forEach(forget) }
            if !facts.isEmpty {
                Button("Forget All", role: .destructive) { isConfirmingForgetAll = true }
                    .confirmationDialog("Forget everything Corvid remembers about you?", isPresented: $isConfirmingForgetAll) {
                        Button("Forget All", role: .destructive, action: forgetAll)
                    } message: {
                        Text("This can't be undone.")
                    }
            }
            if let errorMessage {
                Text(errorMessage).font(.callout).foregroundStyle(.red)
            }
        } header: {
            Text("Memory")
        } footer: {
            Text("Things your personas remember about you. Every persona with Memory turned on can see these. Swipe or right-click a fact to forget it.")
        }
        .task(id: connection.settings) { await load() }
    }

    private func load() async {
        do {
            facts = try await connection.api.memories()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func forgetAll() {
        facts.removeAll()
        Task {
            do {
                try await connection.api.deleteAllMemories()
            } catch {
                errorMessage = error.localizedDescription
                await load()
            }
        }
    }

    private func forget(_ fact: MemoryFact) {
        facts.removeAll { $0.id == fact.id }
        Task {
            do {
                try await connection.api.deleteMemory(fact.id)
            } catch {
                errorMessage = error.localizedDescription
                await load()
            }
        }
    }
}
