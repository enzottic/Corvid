import Foundation
import SwiftAgentCore

/// Shared path handling for the tools that reach the machine the server runs on.
enum ComputerAccess {
    static var home: String { FileManager.default.homeDirectoryForCurrentUser.path }

    /// How tool descriptions and the system prompt name the machine.
    #if os(macOS)
    static let machine = "the user's Mac"
    #else
    static let machine = "the server (a Linux machine)"
    #endif

    /// zsh where it's installed (always on macOS), bash otherwise.
    static let shell = FileManager.default.isExecutableFile(atPath: "/bin/zsh") ? "/bin/zsh" : "/bin/bash"
    static var shellName: String { (shell as NSString).lastPathComponent }

    /// Expands `~`, makes relative paths relative to home, and resolves `..` and symlinks.
    static func resolve(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ComputerToolError.missing("path") }
        var path = (trimmed as NSString).expandingTildeInPath
        if !path.hasPrefix("/") { path = (home as NSString).appendingPathComponent(path) }
        return URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
    }

    /// Shows paths under home as `~/…` so approval cards stay short.
    static func display(_ url: URL) -> String {
        let path = url.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    static func display(raw: String) -> String {
        (try? resolve(raw)).map(display) ?? raw
    }

    private static let sensitiveFolders = [
        ".ssh", ".gnupg", ".aws", ".azure", ".kube", ".docker", ".config/gh", ".config/gcloud",
        "Library/Keychains", "Library/Cookies", "Library/Messages", "Library/Mail", "Library/Safari",
        "Library/Application Support/Google/Chrome", "Library/Application Support/Firefox",
        "Library/Application Support/BraveSoftware", "Library/Application Support/Arc",
        "Library/Application Support/Microsoft Edge",
        ".config/google-chrome", ".config/chromium", ".mozilla",
    ]
    private static let sensitiveNames: Set<String> = [".netrc", ".npmrc", ".pypirc", ".git-credentials", "id_rsa", "id_ed25519", "id_ecdsa"]
    private static let sensitiveExtensions: Set<String> = ["pem", "key", "p12", "pfx", "keychain", "keychain-db"]

    /// Files that likely hold secrets. Reading them goes through `run_command` so the user approves it.
    static func isSensitive(_ url: URL) -> Bool {
        let path = url.path
        for folder in sensitiveFolders {
            let full = (home as NSString).appendingPathComponent(folder)
            if path == full || path.hasPrefix(full + "/") { return true }
        }
        let name = url.lastPathComponent
        if sensitiveNames.contains(name) || name == ".env" || name.hasPrefix(".env.") { return true }
        return sensitiveExtensions.contains(url.pathExtension.lowercased())
    }

    /// Whether a recursive search of `folder` would reach one of the sensitive folders.
    static func containsSensitiveFolder(_ folder: URL) -> Bool {
        let path = folder.path == "/" ? "" : folder.path
        return sensitiveFolders.contains { ((home as NSString).appendingPathComponent($0)).hasPrefix(path + "/") }
    }

    static func string(_ input: JSONObject, _ key: String) throws -> String {
        guard let value = input[key]?.stringValue else { throw ComputerToolError.missing(key) }
        return value
    }

    static func int(_ input: JSONObject, _ key: String) -> Int? {
        if case .number(let n)? = input[key] { return Int(n) }
        return input[key]?.stringValue.flatMap { Int($0) }
    }

    static func bool(_ input: JSONObject, _ key: String) -> Bool {
        if case .bool(let b)? = input[key] { return b }
        return input[key]?.stringValue == "true"
    }

    /// The first `lines` lines of `text`, noting how many were left out.
    static func preview(_ text: String, lines: Int = 40, prefix: String = "") -> String {
        let all = text.components(separatedBy: "\n")
        var shown = all.prefix(lines).map { prefix + $0 }.joined(separator: "\n")
        if all.count > lines { shown += "\n… \(all.count - lines) more lines" }
        return shown
    }
}

enum ComputerToolError: LocalizedError {
    case missing(String)
    case notFound(String)
    case notAFile(String)
    case notAFolder(String)
    case binary(String)
    case sensitive(String)
    case matchNotFound(String)
    case ambiguousMatch(String, Int)
    case noChange

    var errorDescription: String? {
        switch self {
        case .missing(let key): return "Missing \(key)."
        case .notFound(let path): return "Nothing exists at \(path)."
        case .notAFile(let path): return "\(path) is a folder, not a file."
        case .notAFolder(let path): return "\(path) is a file, not a folder."
        case .binary(let path): return "\(path) isn't a text file."
        case .sensitive(let path):
            return "\(path) may hold passwords or keys, so it can't be read directly. If the user wants it read, use run_command (for example `cat`) so they can approve it."
        case .matchNotFound(let path): return "old_string wasn't found in \(path). Read the file again and copy the text exactly, including whitespace."
        case .ambiguousMatch(let path, let count):
            return "old_string appears \(count) times in \(path). Include more surrounding text so it matches once, or set replace_all."
        case .noChange: return "old_string and new_string are the same."
        }
    }
}

// MARK: - Reading

struct ListDirectoryTool: AgentTool {
    let name = "list_directory"
    let description = "List the files and folders inside a folder on \(ComputerAccess.machine). Paths can be absolute or start with ~."
    let safetyLevel: ToolSafetyLevel = .safe
    let inputSchema: JSONObject = [
        "type": .string("object"),
        "properties": .object([
            "path": .object(["type": .string("string"), "description": .string("Folder to list, e.g. ~/Documents.")]),
            "show_hidden": .object(["type": .string("boolean"), "description": .string("Include dotfiles. Defaults to false.")]),
        ]),
        "required": .array([.string("path")]),
    ]

    var maxEntries = 500

    func execute(input: JSONObject) async throws -> String {
        let url = try ComputerAccess.resolve(try ComputerAccess.string(input, "path"))
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else {
            throw ComputerToolError.notFound(ComputerAccess.display(url))
        }
        guard isFolder.boolValue else { throw ComputerToolError.notAFolder(ComputerAccess.display(url)) }

        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey]
        let options: FileManager.DirectoryEnumerationOptions = ComputerAccess.bool(input, "show_hidden") ? [] : [.skipsHiddenFiles]
        let entries = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: options)
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        guard !entries.isEmpty else { return "\(ComputerAccess.display(url)) is empty." }

        var lines = entries.prefix(maxEntries).map { entry -> String in
            let values = try? entry.resourceValues(forKeys: Set(keys))
            if values?.isDirectory == true { return entry.lastPathComponent + "/" }
            let size = values?.fileSize.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) }
            return entry.lastPathComponent + (size.map { "  (\($0))" } ?? "")
        }
        if entries.count > maxEntries { lines.append("… \(entries.count - maxEntries) more") }
        return "\(ComputerAccess.display(url)):\n" + lines.joined(separator: "\n")
    }

    func humanReadableSummary(for input: JSONObject) -> String {
        "List \(ComputerAccess.display(raw: input["path"]?.stringValue ?? "a folder"))"
    }
}

struct ReadFileTool: AgentTool {
    let name = "read_file"
    let description = "Read a text file on \(ComputerAccess.machine). Returns numbered lines. For long files, use offset and limit to read a section."
    let safetyLevel: ToolSafetyLevel = .safe
    let inputSchema: JSONObject = [
        "type": .string("object"),
        "properties": .object([
            "path": .object(["type": .string("string"), "description": .string("File to read. Absolute or starting with ~.")]),
            "offset": .object(["type": .string("integer"), "description": .string("Line to start at, counting from 1.")]),
            "limit": .object(["type": .string("integer"), "description": .string("How many lines to read. Defaults to 2000.")]),
        ]),
        "required": .array([.string("path")]),
    ]

    // About 7,500 tokens. Every later call of the run resends it, so long files are read in sections.
    var maxCharacters = 30_000

    func execute(input: JSONObject) async throws -> String {
        let url = try ComputerAccess.resolve(try ComputerAccess.string(input, "path"))
        let shown = ComputerAccess.display(url)
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else { throw ComputerToolError.notFound(shown) }
        guard !isFolder.boolValue else { throw ComputerToolError.notAFile(shown) }
        guard !ComputerAccess.isSensitive(url) else { throw ComputerToolError.sensitive(shown) }

        let data = try Data(contentsOf: url)
        guard !data.prefix(8192).contains(0), let text = String(data: data, encoding: .utf8) else {
            throw ComputerToolError.binary(shown)
        }
        if text.isEmpty { return "\(shown) is empty." }

        let lines = text.components(separatedBy: "\n")
        let start = max(1, ComputerAccess.int(input, "offset") ?? 1)
        let limit = max(1, ComputerAccess.int(input, "limit") ?? 2000)
        guard start <= lines.count else { return "\(shown) has only \(lines.count) lines." }
        let end = min(lines.count, start + limit - 1)

        var output = ""
        var lastLine = start - 1
        for number in start...end {
            let line = "\(number)\t\(lines[number - 1])\n"
            if output.count + line.count > maxCharacters { break }
            output += line
            lastLine = number
        }
        if lastLine < lines.count {
            output += "[Showing lines \(start)–\(lastLine) of \(lines.count). Use offset \(lastLine + 1) to read on.]"
        }
        return output
    }

    func humanReadableSummary(for input: JSONObject) -> String {
        "Read \(ComputerAccess.display(raw: input["path"]?.stringValue ?? "a file"))"
    }
}

// MARK: - Changing

struct WriteFileTool: AgentTool {
    let name = "write_file"
    let description = "Create a file on \(ComputerAccess.machine), or replace one completely. Creates missing folders. For changing part of an existing file, use edit_file instead. The user approves each write."
    let safetyLevel: ToolSafetyLevel = .needsConfirmation
    let inputSchema: JSONObject = [
        "type": .string("object"),
        "properties": .object([
            "path": .object(["type": .string("string"), "description": .string("File to write. Absolute or starting with ~.")]),
            "content": .object(["type": .string("string"), "description": .string("The file's full new contents.")]),
        ]),
        "required": .array([.string("path"), .string("content")]),
    ]

    func execute(input: JSONObject) async throws -> String {
        let url = try ComputerAccess.resolve(try ComputerAccess.string(input, "path"))
        let content = try ComputerAccess.string(input, "content")
        var isFolder: ObjCBool = false
        let existed = FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder)
        if existed, isFolder.boolValue { throw ComputerToolError.notAFile(ComputerAccess.display(url)) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url, options: .atomic)
        let lines = content.isEmpty ? 0 : content.components(separatedBy: "\n").count
        return "\(existed ? "Replaced" : "Created") \(ComputerAccess.display(url)) (\(lines) lines)."
    }

    /// First line is the request; the rest is shown on the approval card.
    func humanReadableSummary(for input: JSONObject) -> String {
        let raw = input["path"]?.stringValue ?? ""
        let exists = (try? ComputerAccess.resolve(raw)).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        let content = input["content"]?.stringValue ?? ""
        return "\(exists ? "Replace" : "Create") \(ComputerAccess.display(raw: raw))\n" + ComputerAccess.preview(content)
    }
}

struct EditFileTool: AgentTool {
    let name = "edit_file"
    let description = "Change part of a text file on \(ComputerAccess.machine) by replacing old_string with new_string. old_string must match the file exactly, including whitespace, and appear once unless replace_all is set. Read the file first. The user approves each edit."
    let safetyLevel: ToolSafetyLevel = .needsConfirmation
    let inputSchema: JSONObject = [
        "type": .string("object"),
        "properties": .object([
            "path": .object(["type": .string("string"), "description": .string("File to edit. Absolute or starting with ~.")]),
            "old_string": .object(["type": .string("string"), "description": .string("Exact text to replace.")]),
            "new_string": .object(["type": .string("string"), "description": .string("Text to put in its place.")]),
            "replace_all": .object(["type": .string("boolean"), "description": .string("Replace every match. Defaults to false.")]),
        ]),
        "required": .array([.string("path"), .string("old_string"), .string("new_string")]),
    ]

    func execute(input: JSONObject) async throws -> String {
        let url = try ComputerAccess.resolve(try ComputerAccess.string(input, "path"))
        let shown = ComputerAccess.display(url)
        let old = try ComputerAccess.string(input, "old_string")
        let new = try ComputerAccess.string(input, "new_string")
        guard !old.isEmpty else { throw ComputerToolError.missing("old_string") }
        guard old != new else { throw ComputerToolError.noChange }
        guard FileManager.default.fileExists(atPath: url.path) else { throw ComputerToolError.notFound(shown) }
        guard let text = String(data: try Data(contentsOf: url), encoding: .utf8) else { throw ComputerToolError.binary(shown) }

        let count = text.components(separatedBy: old).count - 1
        guard count > 0 else { throw ComputerToolError.matchNotFound(shown) }
        let replaceAll = ComputerAccess.bool(input, "replace_all")
        guard count == 1 || replaceAll else { throw ComputerToolError.ambiguousMatch(shown, count) }

        let updated: String
        if replaceAll {
            updated = text.replacingOccurrences(of: old, with: new)
        } else {
            let range = text.range(of: old)!
            updated = text.replacingCharacters(in: range, with: new)
        }
        try Data(updated.utf8).write(to: url, options: .atomic)
        return "Edited \(shown) (\(replaceAll ? count : 1) \(replaceAll && count > 1 ? "replacements" : "replacement"))."
    }

    func humanReadableSummary(for input: JSONObject) -> String {
        let path = ComputerAccess.display(raw: input["path"]?.stringValue ?? "")
        let old = input["old_string"]?.stringValue ?? ""
        let new = input["new_string"]?.stringValue ?? ""
        let scope = ComputerAccess.bool(input, "replace_all") ? " (every match)" : ""
        return "Edit \(path)\(scope)\n"
            + ComputerAccess.preview(old, lines: 20, prefix: "- ") + "\n"
            + ComputerAccess.preview(new, lines: 20, prefix: "+ ")
    }
}

// MARK: - Commands

struct RunCommandTool: AgentTool {
    let name = "run_command"
    let description = "Run a shell command (\(ComputerAccess.shellName)) on \(ComputerAccess.machine) and return its output and exit code. There's no terminal to type into, so avoid commands that wait for input, and never use sudo. Read-only commands (ls, cat, grep, find, git status/log/diff, and similar) run right away; the user approves anything else."
    let safetyLevel: ToolSafetyLevel = .needsConfirmation

    func needsConfirmation(for input: JSONObject) -> Bool {
        guard let command = input["command"]?.stringValue,
              let folder = try? ComputerAccess.resolve(input["working_directory"]?.stringValue ?? "~")
        else { return true }
        return !ReadOnlyCommand.isReadOnly(command, in: folder)
    }
    let inputSchema: JSONObject = [
        "type": .string("object"),
        "properties": .object([
            "command": .object(["type": .string("string"), "description": .string("The command line to run.")]),
            "working_directory": .object(["type": .string("string"), "description": .string("Folder to run it in. Defaults to ~.")]),
            "timeout_seconds": .object(["type": .string("integer"), "description": .string("Stop it after this long. Defaults to 120, at most 600.")]),
        ]),
        "required": .array([.string("command")]),
    ]

    var maxCharacters = 20_000

    func execute(input: JSONObject) async throws -> String {
        let command = try ComputerAccess.string(input, "command")
        let folder = try ComputerAccess.resolve(input["working_directory"]?.stringValue ?? "~")
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder), isFolder.boolValue else {
            throw ComputerToolError.notFound(ComputerAccess.display(folder))
        }
        let timeout = min(600, max(1, ComputerAccess.int(input, "timeout_seconds") ?? 120))

        let result = try await ShellRunner.run(command, in: folder, timeout: .seconds(timeout))
        var output = result.output.trimmingCharacters(in: .newlines)
        if output.count > maxCharacters {
            output = String(output.prefix(maxCharacters / 2)) + "\n\n[… \(output.count - maxCharacters) characters cut …]\n\n" + String(output.suffix(maxCharacters / 2))
        }
        let status = result.timedOut ? "Stopped after \(timeout)s (timed out)." : "Exit code \(result.exitCode)."
        return (output.isEmpty ? "(no output)" : output) + "\n\n" + status
    }

    func humanReadableSummary(for input: JSONObject) -> String {
        let folder = ComputerAccess.display(raw: input["working_directory"]?.stringValue ?? "~")
        return "Run a command in \(folder)\n" + (input["command"]?.stringValue ?? "")
    }
}

enum ShellRunner {
    struct Result: Sendable {
        var output: String
        var exitCode: Int32
        var timedOut: Bool
    }

    private final class Buffer: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func append(_ chunk: Data) { lock.withLock { data.append(chunk) } }
        var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }

    /// Runs `command` through a login shell with stdout and stderr combined. Cancelling the task stops the command.
    static func run(_ command: String, in folder: URL, timeout: Duration) async throws -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ComputerAccess.shell)
        process.arguments = ["-lc", command]
        process.currentDirectoryURL = folder
        process.standardInput = FileHandle.nullDevice
        var environment = ProcessInfo.processInfo.environment
        environment["TERM"] = "dumb"
        environment["NO_COLOR"] = "1"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        process.environment = environment

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let buffer = Buffer()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if !chunk.isEmpty { buffer.append(chunk) }
        }

        let timedOut = Flag()
        let exitCode: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, Error>) in
                process.terminationHandler = { finished in continuation.resume(returning: finished.terminationStatus) }
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: error)
                    return
                }
                Task {
                    try? await Task.sleep(for: timeout)
                    if process.isRunning {
                        timedOut.set()
                        stop(process)
                    }
                }
            }
        } onCancel: {
            stop(process)
        }

        // Give the pipe a moment to drain. A background child may hold it open, so don't wait for EOF.
        try? await Task.sleep(for: .milliseconds(100))
        pipe.fileHandleForReading.readabilityHandler = nil
        return Result(output: buffer.text, exitCode: exitCode, timedOut: timedOut.isSet)
    }

    private static func stop(_ process: Process) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if process.isRunning { kill(pid, SIGKILL) }
        }
    }
}
