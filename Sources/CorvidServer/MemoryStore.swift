import CorvidShared
import Foundation

actor MemoryStore {
    private let fileURL: URL
    private var facts: [MemoryFact]

    init(directory: URL) {
        fileURL = directory.appendingPathComponent("memory.json")
        facts = (try? Data(contentsOf: fileURL))
            .flatMap { try? JSONDecoder.corvid.decode([MemoryFact].self, from: $0) } ?? []
    }

    func all() -> [MemoryFact] {
        facts
    }

    @discardableResult
    func remember(_ text: String) -> MemoryFact? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let existing = facts.first(where: { $0.text.caseInsensitiveCompare(text) == .orderedSame }) {
            return existing
        }
        let fact = MemoryFact(id: UUID(), text: text, createdAt: Date())
        facts.append(fact)
        persist()
        return fact
    }

    func forget(matching text: String) -> [MemoryFact] {
        let needle = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        let removed = facts.filter { $0.text.localizedCaseInsensitiveContains(needle) }
        guard !removed.isEmpty else { return [] }
        facts.removeAll { removed.contains($0) }
        persist()
        return removed
    }

    func forget(id: UUID) -> Bool {
        guard facts.contains(where: { $0.id == id }) else { return false }
        facts.removeAll { $0.id == id }
        persist()
        return true
    }

    func forgetAll() {
        facts.removeAll()
        persist()
    }

    private func persist() {
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder.corvid.encode(facts) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
