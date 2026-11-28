import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Decides whether a shell command only looks at things, so `run_command` can run it without asking.
///
/// Deliberately strict: anything it can't fully account for needs approval. A command passes only when it is
/// a chain (`|`, `&&`, `||`, `;`) of allowlisted programs, with no redirects, substitutions, variables,
/// subshells or backgrounding, no flags that make an allowlisted program write or run something, and no
/// argument that names a file `read_file` refuses as sensitive.
enum ReadOnlyCommand {
    static func isReadOnly(_ command: String, in folder: URL) -> Bool {
        guard let segments = split(command), !segments.isEmpty else { return false }
        var cwd = folder
        for words in segments {
            guard let program = words.first else { return false }
            let args = Array(words.dropFirst())
            if program == "cd" {
                guard args.count <= 1 else { return false }
                guard let target = try? resolve(args.first ?? "~", in: cwd), !ComputerAccess.isSensitive(target) else { return false }
                cwd = target
                continue
            }
            guard allows(program: program, args: args), !touchesSensitive(program: program, args: args, in: cwd) else {
                return false
            }
        }
        return true
    }

    // MARK: - Programs

    /// Programs that never write, whatever their arguments, apart from the flags in `blockedFlags`.
    private static let readers: Set<String> = [
        "ls", "cat", "head", "tail", "wc", "stat", "du", "df", "pwd", "whoami", "id", "uname", "uptime", "date",
        "which", "type", "echo", "printf", "true", "false", "test", "[", "grep", "egrep", "fgrep", "rg", "find",
        "tree", "file", "diff", "cmp", "comm", "basename", "dirname", "realpath", "readlink", "cut", "tr", "nl",
        "column", "sort", "jq", "od", "hexdump", "strings", "seq", "cal", "ps", "lsof", "md5", "md5sum",
        "shasum", "sha1sum", "sha256sum", "cksum", "sw_vers", "mdfind", "mdls", "hostname", "nproc", "free",
    ]

    /// Flags that make an otherwise read-only program write files or run other programs.
    private static let blockedFlags: [String: Set<String>] = [
        "find": ["-delete", "-exec", "-execdir", "-ok", "-okdir", "-fprint", "-fprint0", "-fprintf", "-fls"],
        "rg": ["--pre"],
        "sort": ["-o", "--output"],
        "tree": ["-o"],
        "file": ["-C", "--compile"],
        "date": ["-s", "--set"],
    ]

    private static let gitReaders: Set<String> = [
        "status", "log", "diff", "show", "ls-files", "ls-tree", "rev-parse", "blame", "describe", "shortlog",
        "grep", "cat-file", "show-ref", "merge-base", "name-rev", "count-objects", "whatchanged", "rev-list",
    ]

    private static func allows(program: String, args: [String]) -> Bool {
        switch program {
        case "git":
            return allowsGit(args)
        case "defaults":
            return ["read", "read-type", "domains"].contains(args.first ?? "")
        case "hostname":
            return args.isEmpty
        default:
            guard readers.contains(program) else { return false }
            let blocked = blockedFlags[program] ?? []
            return !args.contains { arg in
                let flag = arg.split(separator: "=", maxSplits: 1).first.map(String.init) ?? arg
                let shortCluster = flag.hasPrefix("-") && !flag.hasPrefix("--")
                return blocked.contains(flag) || (program == "sort" && shortCluster && flag.contains("o"))
            }
        }
    }

    private static func allowsGit(_ args: [String]) -> Bool {
        var rest = args[...]
        // Global options before the subcommand. `-c` is left out on purpose: config can name programs to run.
        while let first = rest.first, first.hasPrefix("-") {
            switch first {
            case "--no-pager", "-P": rest = rest.dropFirst()
            case "-C": rest = rest.dropFirst(2)
            default: return false
            }
        }
        guard let sub = rest.first else { return false }
        let subArgs = Array(rest.dropFirst())
        if subArgs.contains(where: { $0.hasPrefix("--output") || $0 == "--ext-diff" || $0.hasPrefix("--open-files-in-pager") || $0.hasPrefix("-O") }) {
            return false
        }
        let flags = subArgs.allSatisfy { $0.hasPrefix("-") }
        switch sub {
        case "branch":
            let listing: Set<String> = ["-a", "-r", "-v", "-vv", "--list", "--all", "--remotes", "--show-current", "--verbose", "--no-color"]
            return subArgs.allSatisfy { listing.contains($0) }
        case "tag":
            return subArgs.isEmpty || subArgs.first == "-l" || subArgs.first == "--list"
        case "remote":
            return subArgs.isEmpty || subArgs == ["-v"] || subArgs.first == "get-url" || (subArgs.first == "show" && subArgs.count <= 2)
        case "stash":
            return subArgs.first == "list" || subArgs.first == "show"
        case "reflog":
            return subArgs.isEmpty || subArgs.first == "show" || flags
        case "config":
            return subArgs.contains { ["--get", "--get-all", "--list", "-l", "--get-regexp"].contains($0) }
        case "worktree":
            return subArgs.first == "list"
        default:
            return gitReaders.contains(sub)
        }
    }

    // MARK: - Sensitive files

    /// Whether any argument names (or a recursive search would reach) a file `read_file` won't read.
    private static func touchesSensitive(program: String, args: [String], in cwd: URL) -> Bool {
        var operands: [String] = []
        for arg in args {
            if arg.hasPrefix("-") {
                // `--file=~/.ssh/id_rsa` style values.
                if let eq = arg.firstIndex(of: "=") { operands.append(String(arg[arg.index(after: eq)...])) }
            } else {
                operands.append(arg)
            }
        }
        var matched: [URL] = []
        for operand in operands where !operand.isEmpty {
            let urls = paths(for: operand, in: cwd)
            if urls.contains(where: ComputerAccess.isSensitive) { return true }
            matched += urls
        }

        let recursive = program == "rg"
            || (["grep", "egrep", "fgrep"].contains(program) && args.contains { $0 == "--recursive" || ($0.hasPrefix("-") && !$0.hasPrefix("--") && ($0.contains("r") || $0.contains("R"))) })
        guard recursive else { return false }
        var roots = matched.filter { url in
            var isFolder: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) && isFolder.boolValue
        }
        // With only a pattern, these search the working folder.
        if operands.count <= 1 { roots.append(cwd) }
        return roots.contains(where: ComputerAccess.containsSensitiveFolder)
    }

    /// The files an argument could name, expanding globs the way the shell would.
    private static func paths(for operand: String, in cwd: URL) -> [URL] {
        guard let literal = try? resolve(operand, in: cwd) else { return [] }
        guard operand.contains(where: { "*?[".contains($0) }) else { return [literal] }
        var pattern = (operand as NSString).expandingTildeInPath
        if !pattern.hasPrefix("/") { pattern = (cwd.path as NSString).appendingPathComponent(pattern) }
        var result = glob_t()
        defer { globfree(&result) }
        guard glob(pattern, 0, nil, &result) == 0 else { return [literal] }
        let matches = (0..<Int(result.gl_pathc)).compactMap { result.gl_pathv[$0].map { String(cString: $0) } }
        return [literal] + matches.map { URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath() }
    }

    private static func resolve(_ raw: String, in cwd: URL) throws -> URL {
        var path = (raw as NSString).expandingTildeInPath
        if !path.hasPrefix("/") { path = (cwd.path as NSString).appendingPathComponent(path) }
        return try ComputerAccess.resolve(path)
    }

    // MARK: - Parsing

    /// Splits a command line into the words of each command in a chain, or nil if it uses anything beyond
    /// plain words, quotes and the `|`, `&&`, `||`, `;` operators.
    static func split(_ command: String) -> [[String]]? {
        var segments: [[String]] = []
        var words: [String] = []
        var word = ""
        var inWord = false
        var chars = Array(command)[...]

        func endWord() {
            if inWord { words.append(word) }
            word = ""
            inWord = false
        }
        func endSegment() -> Bool {
            endWord()
            guard !words.isEmpty else { return false }
            segments.append(words)
            words = []
            return true
        }

        while let c = chars.popFirst() {
            switch c {
            case "'":
                inWord = true
                guard let close = chars.firstIndex(of: "'") else { return nil }
                word += chars[..<close]
                chars = chars[chars.index(after: close)...]
            case "\"":
                inWord = true
                guard let close = chars.firstIndex(of: "\"") else { return nil }
                let inner = chars[..<close]
                // Double quotes still expand `$`, backticks and backslash escapes.
                if inner.contains(where: { "$`\\!".contains($0) }) { return nil }
                word += inner
                chars = chars[chars.index(after: close)...]
            case "\\":
                guard let next = chars.popFirst(), next != "\n" else { return nil }
                inWord = true
                word.append(next)
            case " ", "\t":
                endWord()
            case "\n", ";":
                guard endSegment() else { return nil }
            case "|":
                if chars.first == "|" { chars = chars.dropFirst() }
                guard endSegment() else { return nil }
            case "&":
                guard chars.first == "&" else { return nil } // backgrounding
                chars = chars.dropFirst()
                guard endSegment() else { return nil }
            case "$", "`", ">", "<", "(", ")", "{", "}", "!":
                return nil
            case "*" where chars.first == "*":
                return nil // zsh recursive glob
            default:
                inWord = true
                word.append(c)
            }
        }
        endWord()
        if !words.isEmpty { segments.append(words) }
        // A leading `VAR=value` would change how the program behaves.
        if segments.contains(where: { $0.first?.contains("=") == true }) { return nil }
        return segments
    }
}
