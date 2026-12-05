import AppKit

// Connecting Claude Code to Search, from Settings, one step at a time.
//
// Claude reaches Search through a small MCP server, mcp/search_mcp.py, which
// Claude Code starts and which talks to the bench's socket (see Bench.swift
// and Agent.swift). It ships inside the app, in Contents/Resources, so a
// person who only ever downloaded Search has it. Settings › General shows,
// under "Let Claude use Search", what is still missing: Claude Code itself,
// Python 3 to run the server, and the server added to Claude Code — which a
// button does, through Claude Code's own `claude mcp add` — and then checks
// that it all holds together: Claude Code starts the server, and the server
// reaches Search.
//
// Nothing here runs on its own: every step is a button, or a look that
// changes nothing. A test world never touches your Claude Code: it keeps
// Claude Code's settings of its own (CLAUDE_CONFIG_DIR), and names the server
// after itself, pointed at its own socket.

@MainActor
final class ClaudeLink: ObservableObject {
    static let shared = ClaudeLink()

    /// Where one step stands.
    enum Step: Equatable {
        /// Not looked at yet.
        case unknown
        case checking
        case done(String)
        /// Still to do, with what to do.
        case missing(String)
        /// There, but not right.
        case warning(String)

        var done: Bool { if case .done = self { return true } else { return false } }

        var said: String {
            switch self {
            case .unknown: return ""
            case .checking: return "Checking…"
            case .done(let s), .missing(let s), .warning(let s): return s
            }
        }
    }

    @Published private(set) var claude: Step = .unknown
    @Published private(set) var python: Step = .unknown
    @Published private(set) var added: Step = .unknown
    @Published private(set) var connection: Step = .unknown
    /// Adding or checking, so the buttons wait.
    @Published private(set) var busy = false
    /// Looking at the steps again.
    @Published private(set) var looking = false
    /// What is registered under Search's name isn't Search's: left alone.
    @Published private(set) var foreign = false

    private(set) var claudePath: String?
    private(set) var pythonPath: String?
    /// The server as Claude Code has it now: what it runs, with what.
    typealias Server = (command: String, args: [String], env: [String: String])
    private var server: Server?

    /// Claude Code has something under Search's name.
    var registered: Bool { server != nil }
    /// The server the connection was last checked with: changed since, the
    /// answer is no longer about it.
    private var checked: String?

    private var serverSaid: String? {
        server.map { "\($0.command) \($0.args) \($0.env.sorted { $0.key < $1.key })" }
    }

    /// What Claude Code calls Search: "search" for the browser you use, and a
    /// name of its own for a test world.
    static var name: String { Store.world.map { "search-\($0)" } ?? "search" }

    /// The server, inside the app — or, run from the build folder, beside
    /// the source it was built from.
    static var script: URL? {
        if let bundled = Bundle.main.url(forResource: "search_mcp", withExtension: "py") { return bundled }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("mcp/search_mcp.py")
        return FileManager.default.fileExists(atPath: source.path) ? source : nil
    }

    /// Claude Code's settings of a test world's own; nil for yours.
    static var configDirectory: URL? { Store.testing ? Store.file("claude-config") : nil }

    /// Where Claude Code keeps the servers added for every project.
    static var configFile: URL {
        configDirectory?.appendingPathComponent(".claude.json")
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude.json")
    }

    /// The command that adds Search to Claude Code, for a person who would
    /// rather paste it into Terminal.
    var command: String {
        let python = pythonPath ?? "python3"
        let script = ClaudeLink.script?.path ?? "/path/to/Search/mcp/search_mcp.py"
        let world = Store.world.map { " -e SEARCH_WORLD=\($0)" } ?? ""
        return "claude mcp add --scope user \(ClaudeLink.name)\(world) -- \(ClaudeLink.quoted(python)) \(ClaudeLink.quoted(script))"
    }

    /// Claude Code's own installer, for a Mac without it.
    static let installClaude = "curl -fsSL https://claude.ai/install.sh | bash"

    /// What to ask Claude once it is connected.
    static let firstAsk = "What tabs do I have open in Search?"

    // MARK: - looking

    /// Every step looked at again. Changes nothing.
    func refresh() {
        guard !busy, !looking else { return }
        if claude == .unknown { claude = .checking }
        if python == .unknown { python = .checking }
        if added == .unknown { added = .checking }
        looking = true
        Task {
            await look()
            looking = false
        }
    }

    private func look() async {
        claudePath = await ClaudeLink.findClaude()
        if let path = claudePath {
            let version = await ClaudeLink.run(path, ["--version"], timeout: 10)
            let number = version?.out.split(separator: " ").first.map(String.init) ?? ""
            claude = .done(number.isEmpty ? "Found at \(ClaudeLink.tilde(path))" : "Claude Code \(number), at \(ClaudeLink.tilde(path))")
        } else {
            claude = .missing("Not found on this Mac. Install it from Terminal, then check again")
        }

        let py = await ClaudeLink.pythonStep()
        pythonPath = py.path
        python = py.step

        readRegistration()
    }

    /// What Claude Code has under Search's name, read from its settings file.
    private func readRegistration() {
        defer { if serverSaid != checked { connection = .unknown } }
        foreign = false
        server = ClaudeLink.readServer(in: ClaudeLink.configFile)
        guard let server else {
            added = .missing("Not added yet")
            return
        }
        guard server.args.contains(where: { $0.hasSuffix("search_mcp.py") }) else {
            foreign = true
            added = .warning("Claude Code already has a server named “\(ClaudeLink.name)” that isn't Search's — remove it with claude mcp remove \(ClaudeLink.name) -s user, then add Search")
            return
        }
        if let issue = ClaudeLink.serverIssue(server) {
            added = .warning("Added, but \(issue)" + (issue.contains("runs another") ? " — Update makes it this Search's" : ""))
        } else {
            added = .done("Added, for every project")
        }
    }

    // MARK: - doing

    /// Search added to Claude Code, or brought up to date: the copy of the
    /// server inside this app, for every project. Then checked.
    func add(_ done: @escaping (String) -> Void) {
        guard !busy else { return }
        // Read again first: what is under the name may have changed since
        // the last look, and a server that isn't Search's is never replaced.
        readRegistration()
        guard !foreign, let claude = claudePath, let python = pythonPath, let script = ClaudeLink.script else { return }
        busy = true
        added = .checking
        Task {
            if self.server != nil {
                _ = await ClaudeLink.run(claude, ["mcp", "remove", "--scope", "user", ClaudeLink.name], timeout: 20)
            }
            var args = ["mcp", "add", "--scope", "user", ClaudeLink.name]
            if let world = Store.world { args += ["-e", "SEARCH_WORLD=\(world)"] }
            args += ["--", python, script.path]
            let out = await ClaudeLink.run(claude, args, timeout: 20)
            readRegistration()
            busy = false
            guard added.done else {
                added = .warning("Claude Code didn't add it" + ((out?.out).map { ": " + ClaudeLink.firstLine($0) } ?? ""))
                done("Claude Code didn't add Search")
                return
            }
            done("Search is added to Claude Code")
            check()
        }
    }

    /// Whether it holds together: Claude Code starts the server, and the
    /// server, started the same way, reaches Search and hears back.
    func check() {
        guard !busy else { return }
        guard let claude = claudePath else { connection = .missing("Claude Code first"); return }
        guard let server else { connection = .missing("Add Search to Claude Code first"); return }
        busy = true
        connection = .checking
        checked = serverSaid
        Task {
            defer { busy = false }
            // Claude Code's own look: it starts the server as a session would.
            let seen = await ClaudeLink.run(claude, ["mcp", "get", ClaudeLink.name], timeout: 45)
            let status = seen?.out.split(separator: "\n").first { $0.contains("Status:") }
                .map { $0.replacingOccurrences(of: "Status:", with: "").trimmingCharacters(in: .whitespaces) } ?? ""
            guard status.contains("Connected") else {
                let issue = seen?.out.split(separator: "\n").first { $0.contains("Issue:") }
                    .map { $0.replacingOccurrences(of: "Issue:", with: "").trimmingCharacters(in: .whitespaces) }
                connection = .warning("Claude Code couldn't start it" + (issue.map { ": \($0)" } ?? (status.isEmpty ? "" : " (\(status))")))
                return
            }
            // Then through the server to Search and back, as a tool call.
            switch await ClaudeLink.roundTrip(server) {
            case .success(let said): connection = .done("Claude Code starts it, and it reaches Search — \(said)")
            case .failure(let why): connection = .warning("Claude Code starts it, but it didn't reach Search: \(why.said)")
            }
        }
    }

    /// Apple's command line tools, Python with them: Apple's own installer.
    func installPython() {
        Task { _ = await ClaudeLink.run("/usr/bin/xcode-select", ["--install"], timeout: 10) }
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: - finding things

    /// Where Claude Code's installers put it, or wherever your shell finds
    /// it: an app started from the Dock has a PATH of its own, without
    /// what your shell's profile adds.
    private static func findClaude() async -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return await findBinary("claude", known: [
            "\(home)/.local/bin/claude", "\(home)/.claude/local/claude", "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude", "\(home)/.npm-global/bin/claude", "\(home)/.bun/bin/claude",
        ])
    }

    static func findBinary(_ name: String, known: [String]) async -> String? {
        if let found = known.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) { return found }
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        guard let out = await run(shell, ["-lc", "command -v \(name)"], useClaudeConfig: false, timeout: 8),
              out.status == 0 else { return nil }
        let path = firstLine(out.out)
        return path.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }

    /// A Python 3.7 or later that runs without asking anything. The one in
    /// /usr/bin is only a stand-in until Apple's command line tools are in:
    /// run before, it puts up their installer — so it is tried only when
    /// xcode-select says they are.
    static func findPython() async -> (path: String, version: String)? {
        var candidates: [String] = []
        if let tools = await run("/usr/bin/xcode-select", ["-p"], timeout: 5), tools.status == 0 { candidates.append("/usr/bin/python3") }
        candidates += ["/opt/homebrew/bin/python3", "/usr/local/bin/python3"]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            guard let out = await run(path, ["-c", "import sys; print('%d.%d.%d' % sys.version_info[:3])"], timeout: 10),
                  out.status == 0 else { continue }
            let version = firstLine(out.out)
            let parts = version.split(separator: ".").compactMap { Int($0) }
            if parts.count >= 2, parts[0] == 3, parts[1] >= 7 { return (path, version) }
        }
        return nil
    }

    // MARK: - running things

    struct Ran {
        let status: Int32
        let out: String
    }

    /// A program run off the main thread, its output and errors together,
    /// stopped after `timeout`. Nil when it couldn't start.
    nonisolated static func run(_ path: String, _ args: [String], input: Data? = nil, extra: [String: String] = [:], useClaudeConfig: Bool = true, timeout: Double) async -> Ran? {
        let configDirectory = useClaudeConfig ? await MainActor.run { ClaudeLink.configDirectory } : nil
        return await Task.detached(priority: .userInitiated) { () -> Ran? in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = args
            var env = ProcessInfo.processInfo.environment
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            env["PATH"] = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"].joined(separator: ":")
            if let configDirectory { env["CLAUDE_CONFIG_DIR"] = configDirectory.path }
            env.merge(extra) { _, new in new }
            process.environment = env
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            let feed = Pipe()
            process.standardInput = input == nil ? FileHandle.nullDevice : feed
            do { try process.run() } catch { return nil }
            if let input {
                feed.fileHandleForWriting.write(input)
                try? feed.fileHandleForWriting.close()
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { if process.isRunning { process.terminate() } }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return Ran(status: process.terminationStatus, out: String(decoding: data, as: UTF8.self))
        }.value
    }

    struct Failure: Error {
        let said: String
    }

    /// The registered server started as the host starts it, asked what tabs
    /// it can use. Its requests say they come from Settings, so "last used"
    /// stays the agent's.
    static func roundTrip(_ server: Server, tool: String = "tabs_context", arguments: [String: Any] = [:], actor: String = "Claude") async -> Result<String, Failure> {
        let lines: [[String: Any]] = [
            ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2024-11-05", "capabilities": [:] as [String: Any], "clientInfo": ["name": "search-settings", "version": "1"]]],
            ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": tool, "arguments": arguments]],
        ]
        var input = Data()
        for line in lines {
            guard let data = try? JSONSerialization.data(withJSONObject: line) else { continue }
            input.append(data)
            input.append(0x0A)
        }
        let command = server.command.hasPrefix("/") ? server.command : "/usr/bin/env"
        let args = server.command.hasPrefix("/") ? server.args : [server.command] + server.args
        var extra = server.env
        extra["SEARCH_MCP_FROM"] = "settings"
        extra["SEARCH_MCP_SHUTDOWN_GRACE"] = "25"
        guard let out = await run(command, args, input: input, extra: extra, useClaudeConfig: actor == "Claude", timeout: 30) else {
            return .failure(Failure(said: "\(server.command) couldn't be started"))
        }
        for line in out.out.split(separator: "\n") {
            guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  json["id"] as? Int == 2 else { continue }
            guard let result = json["result"] as? [String: Any] else {
                return .failure(Failure(said: ((json["error"] as? [String: Any])?["message"] as? String) ?? "no answer"))
            }
            let text = ((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
            if result["isError"] as? Bool == true {
                return .failure(Failure(said: text.replacingOccurrences(of: "Error: ", with: "")))
            }
            let tabs = text.components(separatedBy: "\n\n").first?.split(separator: "\n").filter { !$0.isEmpty }.count ?? 0
            return .success(tabs == 0 ? "no tab of \(actor)'s open yet" : tabs == 1 ? "1 tab \(actor) can use" : "\(tabs) tabs \(actor) can use")
        }
        return .failure(Failure(said: out.out.isEmpty ? "the server said nothing" : firstLine(out.out)))
    }

    // MARK: - small things

    static func firstLine(_ text: String) -> String {
        text.split(separator: "\n").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
    }

    static func tilde(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    static func pythonStep() async -> (path: String?, step: Step) {
        if let found = await findPython() {
            return (found.path, .done("Python \(found.version), at \(found.path)"))
        }
        return (nil, .missing("Search's connector runs on Python 3, which comes with Apple's command line tools"))
    }

    static func serverIssue(_ server: Server) -> String? {
        guard let theirs = server.args.first(where: { $0.hasSuffix("search_mcp.py") }) else { return nil }
        let fm = FileManager.default
        let ours = script.map { URL(fileURLWithPath: theirs).standardizedFileURL == $0.standardizedFileURL } ?? false
        if !fm.fileExists(atPath: theirs) { return "it points at a file that's gone: \(tilde(theirs))" }
        if !fm.isExecutableFile(atPath: server.command) && !server.command.hasPrefix("python") { return "what runs it is gone: \(server.command)" }
        return ours ? nil : "it runs another copy: \(tilde(theirs))"
    }

    static func readServer(in file: URL) -> Server? {
        guard let data = try? Data(contentsOf: file),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let servers = json["mcpServers"] as? [String: Any],
              let obj = servers[ClaudeLink.name] as? [String: Any] else { return nil }
        return (obj["command"] as? String ?? "", obj["args"] as? [String] ?? [], obj["env"] as? [String: String] ?? [:])
    }

    /// A path as a shell reads it: in single quotes when it needs them.
    static func quoted(_ text: String) -> String {
        let plain = text.allSatisfy { $0.isLetter || $0.isNumber || "/._-+@:".contains($0) }
        return plain ? text : "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

// Connecting Gemini CLI and Antigravity to Search through mcp/search_mcp.py,
// written atomically into their JSON configs (isolated under Store when testing).
@MainActor
final class GeminiLink: ObservableObject {
    static let shared = GeminiLink()
    typealias Step = ClaudeLink.Step

    enum Profile: String, CaseIterable, Identifiable {
        case gemini, full
        var id: String { rawValue }
        var title: String { self == .gemini ? "5 tools (slim)" : "21 tools" }
        var args: [String] { ["--profile", rawValue] }
    }

    struct Target { var added = false, current = false, foreign = false }

    private static let profileKey = "gemini.profile"
    private var syncing = false, syncedProfile = false

    @Published var profile: Profile {
        didSet {
            guard profile != oldValue, !syncing else { return }
            Store.settings.set(profile.rawValue, forKey: Self.profileKey)
            readRegistration()
        }
    }
    @Published private(set) var hosts: Step = .unknown
    @Published private(set) var python: Step = .unknown
    @Published private(set) var added: Step = .unknown
    @Published private(set) var connection: Step = .unknown
    @Published private(set) var busy = false
    @Published private(set) var looking = false
    @Published private(set) var antigravity = Target()
    @Published private(set) var geminiCLI = Target()

    var antigravityAdded: Bool { antigravity.added }
    var geminiCLIAdded: Bool { geminiCLI.added }
    var foreign: Bool { antigravity.foreign || geminiCLI.foreign }
    var registered: Bool { antigravity.added || geminiCLI.added }

    private(set) var pythonPath: String?
    private var server: ClaudeLink.Server?
    private var serverProfile: Profile?
    private var checked: String?

    private init() {
        profile = Store.settings.string(forKey: Self.profileKey).flatMap(Profile.init(rawValue:)) ?? .gemini
    }

    private var serverEnv: [String: String] {
        Store.world.map { ["SEARCH_MCP_FROM": "gemini", "SEARCH_WORLD": $0] } ?? ["SEARCH_MCP_FROM": "gemini"]
    }
    private var checkKey: String {
        server.map { "\($0.command) \($0.args) \($0.env.sorted { $0.key < $1.key })" }
            ?? "new:\(profile.rawValue):\(pythonPath ?? ""):\(ClaudeLink.script?.path ?? "")"
    }

    private static func configURL(_ prod: String, test: String) -> URL {
        Store.testing ? Store.file("gemini-config").appendingPathComponent(test)
            : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(prod)
    }
    static var antigravityConfigFile: URL { configURL(".gemini/config/mcp_config.json", test: "mcp_config.json") }
    static var geminiCLIConfigFile: URL { configURL(".gemini/settings.json", test: "settings.json") }
    static var antigravityFallbackFile: URL? {
        guard !Store.testing else { return nil }
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity/mcp_config.json")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
    private static var antigravityFiles: [URL] { [antigravityConfigFile] + (antigravityFallbackFile.map { [$0] } ?? []) }

    var mcpJSON: String {
        let entry: [String: Any] = ["command": pythonPath ?? "python3", "args": [ClaudeLink.script?.path ?? "/path/to/Search/mcp/search_mcp.py"] + profile.args, "env": serverEnv]
        let data = try? JSONSerialization.data(withJSONObject: ["mcpServers": [ClaudeLink.name: entry]], options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    func refresh() {
        guard !busy, !looking else { return }
        if hosts == .unknown { hosts = .checking }
        if python == .unknown { python = .checking }
        if added == .unknown { added = .checking }
        looking = true
        Task { await look(); looking = false }
    }

    private func look() async {
        let fm = FileManager.default, home = fm.homeDirectoryForCurrentUser.path
        let agy = await ClaudeLink.findBinary("agy", known: ["\(home)/.local/bin/agy", "\(home)/.antigravity/antigravity/bin/agy", "/Applications/Antigravity.app/Contents/Resources/app/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"])
        let gemini = await ClaudeLink.findBinary("gemini", known: ["/opt/homebrew/bin/gemini", "/usr/local/bin/gemini", "\(home)/.local/bin/gemini", "\(home)/.npm-global/bin/gemini", "\(home)/.bun/bin/gemini"])
        let hasAgy = agy != nil || ["/Applications/Antigravity.app", "\(home)/Applications/Antigravity.app", "\(home)/.gemini/config", "\(home)/.gemini/antigravity"].contains { fm.fileExists(atPath: $0) }
        var found: [String] = []
        if hasAgy { found.append(agy.map { "Antigravity (\(ClaudeLink.tilde($0)))" } ?? "Antigravity") }
        if let gemini { found.append("Gemini CLI (\(ClaudeLink.tilde(gemini)))") }
        hosts = found.isEmpty ? .missing("Neither Antigravity nor Gemini CLI found on PATH — you can still add the config or copy JSON") : .done(found.joined(separator: " · "))
        let py = await ClaudeLink.pythonStep()
        pythonPath = py.path; python = py.step
        readRegistration()
    }

    private func readRegistration() {
        defer { if checkKey != checked { connection = .unknown } }
        let fm = FileManager.default
        let agyFiles = Self.antigravityFiles.filter { fm.fileExists(atPath: $0.path) }
        let cliFiles = fm.fileExists(atPath: Self.geminiCLIConfigFile.path) ? [Self.geminiCLIConfigFile] : []
        func profileOf(_ srv: ClaudeLink.Server) -> Profile {
            if let idx = srv.args.firstIndex(of: "--profile"), idx + 1 < srv.args.count,
               let p = Profile(rawValue: srv.args[idx + 1].lowercased()) { return p }
            if let arg = srv.args.first(where: { $0.hasPrefix("--profile=") }),
               let p = Profile(rawValue: String(arg.dropFirst("--profile=".count)).lowercased()) { return p }
            if let envProfile = srv.env["SEARCH_MCP_PROFILE"]?.lowercased(),
               let p = Profile(rawValue: envProfile) { return p }
            return .full
        }
        if !syncedProfile {
            syncedProfile = true
            if Store.settings.string(forKey: Self.profileKey) == nil,
               let first = (agyFiles + cliFiles).compactMap(ClaudeLink.readServer).first(where: { $0.args.contains { $0.hasSuffix("search_mcp.py") } }) {
                syncing = true; profile = profileOf(first); syncing = false
            }
        }
        var foreignFiles: [URL] = [], currentLabels: [String] = [], staleNotes: [String] = []
        server = nil; serverProfile = nil
        func evaluate(_ label: String, files: [URL]) -> Target {
            var target = Target(), currentCount = 0
            for file in files {
                guard let srv = ClaudeLink.readServer(in: file) else { continue }
                guard srv.args.contains(where: { $0.hasSuffix("search_mcp.py") }) else {
                    target.foreign = true; target.added = true; foreignFiles.append(file); continue
                }
                let regProfile = profileOf(srv)
                target.added = true
                if server == nil { server = srv; serverProfile = regProfile }
                let issue = ClaudeLink.serverIssue(srv)
                    ?? (regProfile != profile ? "configured for \(regProfile.title) — Update switches to \(profile.title)" : nil)
                if let issue { if staleNotes.allSatisfy({ !$0.hasPrefix("\(label):") }) { staleNotes.append("\(label): \(issue)") } }
                else { currentCount += 1 }
            }
            if target.added, !target.foreign {
                target.current = currentCount == files.count
                if target.current { currentLabels.append(label) }
                else if staleNotes.allSatisfy({ !$0.hasPrefix("\(label):") }) { staleNotes.append("\(label): Update syncs all config files") }
            }
            return target
        }
        antigravity = evaluate("Antigravity", files: agyFiles)
        geminiCLI = evaluate("Gemini CLI", files: cliFiles)
        if !foreignFiles.isEmpty {
            added = .warning("\(foreignFiles.map { ClaudeLink.tilde($0.path) }.joined(separator: ", ")) already has a server named “\(ClaudeLink.name)” that isn't Search's — left alone")
        } else if !staleNotes.isEmpty {
            added = .warning((currentLabels.isEmpty ? "" : "Added to \(currentLabels.joined(separator: " & ")); ") + staleNotes.joined(separator: "; "))
        } else if !currentLabels.isEmpty {
            added = .done("Added to \(currentLabels.joined(separator: " and ")) (\(profile.title))")
        } else {
            added = .missing("Not added yet — add to Antigravity, Gemini CLI, or copy JSON")
        }
    }

    func addToAntigravity(_ done: @escaping (String) -> Void) { guard !busy else { return }; readRegistration(); add(to: Self.antigravityFiles, label: "Antigravity", foreign: antigravity.foreign, done) }
    func addToGeminiCLI(_ done: @escaping (String) -> Void) { guard !busy else { return }; readRegistration(); add(to: [Self.geminiCLIConfigFile], label: "Gemini CLI", foreign: geminiCLI.foreign, done) }

    private func add(to files: [URL], label: String, foreign: Bool, _ done: @escaping (String) -> Void) {
        guard !busy, !foreign, let python = pythonPath, let script = ClaudeLink.script else { return }
        let name = ClaudeLink.name, args = [script.path] + profile.args, env = serverEnv
        busy = true; added = .checking
        Task {
            let error = await Task.detached(priority: .userInitiated) { () -> String? in
                do {
                    if files.count > 1 { for file in files.dropFirst() { _ = try Self.parseMCPConfig(at: file, name: name) } }
                    for file in files { try Self.upsertMCPServer(at: file, name: name, command: python, args: args, env: env) }
                    return nil
                }
                catch let fail as ClaudeLink.Failure { return fail.said }
                catch { return error.localizedDescription }
            }.value
            readRegistration(); busy = false
            if let error { added = .warning("Couldn't update \(label): \(error)"); done("Couldn't update \(label)") }
            else { done("Search is added to \(label)"); check() }
        }
    }

    func check() {
        guard !busy else { return }
        let target: ClaudeLink.Server, targetProfile: Profile
        if let server { target = server; targetProfile = serverProfile ?? profile }
        else if let python = pythonPath, let script = ClaudeLink.script { target = (python, [script.path] + profile.args, serverEnv); targetProfile = profile }
        else { connection = pythonPath == nil ? .missing("Python 3 first") : .warning("Search's connector wasn't found in this copy"); return }
        busy = true; connection = .checking; checked = checkKey
        let tool = targetProfile == .gemini ? "web_tab" : "tabs_context"
        let args: [String: Any] = targetProfile == .gemini ? ["action": "list"] : [:]
        Task {
            defer { busy = false }
            switch await ClaudeLink.roundTrip(target, tool: tool, arguments: args, actor: "Gemini") {
            case .success(let said): connection = .done("Connector starts and reaches Search — \(said)")
            case .failure(let why): connection = .warning("Connector couldn't reach Search: \(why.said)")
            }
        }
    }

    func installPython() { ClaudeLink.shared.installPython() }

    nonisolated private static func parseMCPConfig(at url: URL, name: String) throws -> [String: Any] {
        let fm = FileManager.default
        var root: [String: Any] = [:]
        if fm.fileExists(atPath: url.path) {
            let data = try Data(contentsOf: url)
            if !(String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? false) {
                guard let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                    throw ClaudeLink.Failure(said: "\(url.lastPathComponent) isn't valid JSON — left untouched")
                }
                root = dict
            }
        }
        if root["mcpServers"] != nil, root["mcpServers"] as? [String: Any] == nil {
            throw ClaudeLink.Failure(said: "mcpServers in \(url.lastPathComponent) isn't a JSON object — left untouched")
        }
        let servers = (root["mcpServers"] as? [String: Any]) ?? [:]
        if let cur = servers[name], !(((cur as? [String: Any])?["args"] as? [String] ?? []).contains { $0.hasSuffix("search_mcp.py") }) {
            throw ClaudeLink.Failure(said: "\(url.lastPathComponent) already has a server named “\(name)” that isn't Search's")
        }
        return root
    }

    nonisolated static func upsertMCPServer(at url: URL, name: String, command: String, args: [String], env: [String: String]) throws {
        let fm = FileManager.default
        let attrs = try? fm.attributesOfItem(atPath: url.path)
        let perms = (attrs?[.type] as? FileAttributeType == .typeRegular)
            ? (attrs?[.posixPermissions] as? NSNumber)?.intValue
            : nil
        var root = try parseMCPConfig(at: url, name: name)
        var servers = (root["mcpServers"] as? [String: Any]) ?? [:]
        servers[name] = ["command": command, "args": args, "env": env]
        root["mcpServers"] = servers
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var out = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        out.append(0x0A)
        try out.write(to: url, options: .atomic)
        try? fm.setAttributes([.posixPermissions: perms ?? 0o600], ofItemAtPath: url.path)
    }
}
