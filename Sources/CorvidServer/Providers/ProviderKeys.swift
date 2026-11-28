import Foundation
#if canImport(Glibc)
import Glibc
private let posixWrite = Glibc.write
#elseif canImport(Musl)
import Musl
private let posixWrite = Musl.write
#else
private let posixWrite = Darwin.write
#endif

/// API keys for hosted providers, settable from the app at runtime.
///
/// Keys live in `<id>-api-key` files in the data directory (the same files `scripts/corvid <id>-key` writes),
/// readable only by the owner. Whatever the environment supplied at launch is the starting value, and a file
/// wins over it, so a key set from the app survives restarts and a cleared key stays cleared.
actor ProviderKeys {
    private let directory: URL
    private var endpoints: [ProviderEndpoint]

    init(endpoints: [ProviderEndpoint], directory: URL) {
        self.directory = directory
        self.endpoints = endpoints
        for index in self.endpoints.indices where self.endpoints[index].requiresAPIKey {
            let url = Self.file(for: self.endpoints[index].id, in: directory)
            if let saved = try? String(contentsOf: url, encoding: .utf8) {
                let key = saved.trimmingCharacters(in: .whitespacesAndNewlines)
                self.endpoints[index].apiKey = key.isEmpty ? nil : key
            }
        }
    }

    /// Every provider with its current key applied.
    func all() -> [ProviderEndpoint] { endpoints }

    func endpoint(_ id: String) -> ProviderEndpoint? {
        endpoints.first { $0.id == id }
    }

    enum KeyError: Error { case unknownProvider, notSettable }

    /// Saves `key` for provider `id`, or removes it when `key` is nil or blank.
    func setKey(_ key: String?, for id: String) throws {
        guard let index = endpoints.firstIndex(where: { $0.id == id }) else { throw KeyError.unknownProvider }
        guard endpoints[index].requiresAPIKey else { throw KeyError.notSettable }
        let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let url = Self.file(for: id, in: directory)
        if trimmed.isEmpty {
            // An empty file (not a missing one) so a key from the launch environment doesn't come back on restart.
            try write("", to: url)
            endpoints[index].apiKey = nil
        } else {
            try write(trimmed, to: url)
            endpoints[index].apiKey = trimmed
        }
    }

    private func write(_ text: String, to url: URL) throws {
        try writeOwnerOnly(text, to: url, in: directory)
    }

    static func file(for id: String, in directory: URL) -> URL {
        directory.appendingPathComponent("\(id)-api-key")
    }
}

/// Writes `text` to `url` readable only by the owner. The temp file is created owner-only and then swapped in,
/// so a key is never world-readable, even for a moment.
func writeOwnerOnly(_ text: String, to url: URL, in directory: URL) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let temp = url.path + ".tmp"
    unlink(temp)
    let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
    let bytes = Array(text.utf8)
    let written = bytes.withUnsafeBytes { posixWrite(fd, $0.baseAddress, $0.count) }
    close(fd)
    guard written == bytes.count, rename(temp, url.path) == 0 else {
        unlink(temp)
        throw CocoaError(.fileWriteUnknown)
    }
}
