import Foundation

// Studio Cloud, from the app's side: the calls to Studio's server and the stream to a sandbox that ⌘I
// (CloudHandoff.swift) is made of.
//
//   CloudAPI   the server's JSON API, as the signed-in account (Account.swift has the tokens)
//   CloudConn  one connection to a sandbox: commands run in it over a WebSocket, in frames
//   CloudSync  the repository, sent as git objects plus the uncommitted work on top
//   CloudMCP   the MCP servers that can go along: the account's, and this Mac's that work from the cloud
//
// The agent inside the sandbox (sandboxd) does the receiving: `sandboxd sync-status / sync-pack /
// sync-apply` for the repository and `sandboxd handoff-receive` for the conversation.

struct CloudError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

// MARK: - The server's API

enum CloudAPI {
    /// A request as the signed-in account. Returns the reply's JSON (nil for an empty one); a reply that
    /// isn't 2xx throws the server's own message.
    @discardableResult
    static func call(_ method: String, _ path: String, _ body: [String: Any]? = nil) async throws -> Any? {
        let token = try await Account.shared.accessToken()
        var req = URLRequest(url: Account.serverURL.appendingPathComponent(path))
        req.httpMethod = method
        req.timeoutInterval = 60
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = data.isEmpty ? nil : try? JSONSerialization.jsonObject(with: data)
        guard (200..<300).contains(status) else {
            throw CloudError(((json as? [String: Any])?["message"] as? String) ?? "The Studio server answered \(status).")
        }
        return json
    }

    struct Sandbox: Equatable {
        let id: String, name: String, state: String, reason: String, agentConnected: Bool
        /// Claude in it is in the middle of a turn.
        let working: Bool
        let created: Date
        init?(_ json: Any?) {
            guard let d = json as? [String: Any], let id = d["id"] as? String else { return nil }
            self.id = id
            name = d["name"] as? String ?? id
            state = d["state"] as? String ?? ""
            reason = d["state_reason"] as? String ?? ""
            agentConnected = d["agent_connected"] as? Bool ?? false
            working = (d["claude"] as? [String: Any])?["working"] as? Bool ?? false
            let stamp = d["created_at"] as? String ?? ""
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            created = fractional.date(from: stamp) ?? ISO8601DateFormatter().date(from: stamp) ?? .distantPast
        }
    }

    /// The account's sandboxes that still exist, running or stopped.
    static func sandboxes() async throws -> [Sandbox] {
        let list = (try await call("GET", "v1/boxes") as? [String: Any])?["boxes"] as? [Any] ?? []
        return list.compactMap(Sandbox.init).filter { $0.state != "deleted" }
    }

    static func sandbox(_ id: String) async throws -> Sandbox? {
        try await sandboxes().first { $0.id == id }
    }

    /// Starts a stopped sandbox if need be and waits until the agent inside it answers. `say` gets what the
    /// sandbox is doing meanwhile ("starting · building the base image…").
    static func waitRunning(_ sandbox: Sandbox, say: (String) -> Void) async throws -> Sandbox {
        var s = sandbox
        if s.state == "stopped" || s.state == "error" {
            s = Sandbox(try await call("POST", "v1/boxes/\(s.id)/start")) ?? s
        }
        let deadline = Date().addingTimeInterval(25 * 60)   // the first sandbox on an account builds its base image
        while true {
            if s.state == "running" && s.agentConnected { return s }
            if s.state == "error" { throw CloudError("\(s.name) couldn't start: \(s.reason)") }
            say(s.reason.isEmpty ? s.state.capitalized + "…" : s.reason.prefix(1).uppercased() + s.reason.dropFirst())
            if Date() > deadline { throw CloudError("\(s.name) still wasn't running after 25 minutes.") }
            try await Task.sleep(for: .seconds(1))
            guard let next = try await CloudAPI.sandbox(s.id) else { throw CloudError("\(s.name) was deleted.") }
            s = next
        }
    }
}

// MARK: - A connection to a sandbox

/// The frames the server relays between this app and the agent in a sandbox:
/// [type: u8][channel: u32 big-endian][payload]. Channel 0 is the sandbox as a whole; any other is one stream.
private enum Wire {
    static let execStart: UInt8 = 2, execStdin: UInt8 = 12, execStdinEOF: UInt8 = 13, execStdout: UInt8 = 14
    static let execStderr: UInt8 = 15, execExit: UInt8 = 16, close: UInt8 = 18, error: UInt8 = 20, ack: UInt8 = 21, status: UInt8 = 30

    static func frame(_ type: UInt8, _ channel: UInt32, _ payload: Data = Data()) -> Data {
        var d = Data([type, UInt8(channel >> 24), UInt8((channel >> 16) & 0xff), UInt8((channel >> 8) & 0xff), UInt8(channel & 0xff)])
        d.append(payload)
        return d
    }
}

/// Commands in a sandbox, over one WebSocket. An actor: frames arrive on the socket's own schedule.
actor CloudConn {
    struct Result {
        var code = 1
        var stdout = Data()
        var stderr = Data()
        /// What the command said, errors first: for showing when it failed.
        var text: String {
            [String(decoding: stderr, as: UTF8.self), String(decoding: stdout, as: UTF8.self)]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\n")
        }
        /// The last line of its output: sandboxd's commands end with a line of JSON.
        var lastLine: [String: Any] {
            let line = String(decoding: stdout, as: UTF8.self).split(separator: "\n").last.map(String.init) ?? ""
            return ((try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]) ?? [:]
        }
    }

    private struct Stream {
        var result = Result()
        var acked: Int64 = 0
        var done = false
        var failure: String?
        var waiter: CheckedContinuation<Void, Never>?
    }

    private let task: URLSessionWebSocketTask
    private var streams: [UInt32: Stream] = [:]
    private var next: UInt32 = 1
    private var agentConnected = false
    private var closed = false
    private var statusWaiters: [CheckedContinuation<Void, Never>] = []

    /// The most stdin sent ahead of what the sandbox says it has consumed, and how much goes in one frame.
    private static let window: Int64 = 8 << 20
    private static let chunk = 256 << 10

    init(sandbox: String) async throws {
        let token = try await Account.shared.accessToken()
        var comps = URLComponents(url: Account.serverURL.appendingPathComponent("v1/boxes/\(sandbox)/attach"), resolvingAgainstBaseURL: false)!
        comps.scheme = comps.scheme == "https" ? "wss" : "ws"
        comps.queryItems = [URLQueryItem(name: "kind", value: "cli")]
        var req = URLRequest(url: comps.url!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        task = URLSession.shared.webSocketTask(with: req)
        task.maximumMessageSize = 32 << 20
        task.resume()
        Task { await self.receive() }
    }

    private func receive() async {
        while true {
            guard let message = try? await task.receive() else { break }
            if case .data(let d) = message, d.count >= 5 { handle(d) }
        }
        // the connection is gone: nobody waits for ever
        closed = true
        for id in streams.keys { finish(id) }
        statusWaiters.forEach { $0.resume() }
        statusWaiters = []
    }

    private func handle(_ d: Data) {
        let type = d[d.startIndex]
        let channel = d.dropFirst().prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        let payload = Data(d.dropFirst(5))
        func object() -> [String: Any] { ((try? JSONSerialization.jsonObject(with: payload)) as? [String: Any]) ?? [:] }
        if channel == 0 {
            if type == Wire.status {
                agentConnected = object()["agentConnected"] as? Bool ?? false
                if agentConnected { statusWaiters.forEach { $0.resume() }; statusWaiters = [] }
            }
            return
        }
        guard streams[channel] != nil else { return }
        switch type {
        case Wire.execStdout: streams[channel]!.result.stdout.append(payload)
        case Wire.execStderr: streams[channel]!.result.stderr.append(payload)
        case Wire.execExit: streams[channel]!.result.code = object()["code"] as? Int ?? 1
        case Wire.ack:
            streams[channel]!.acked = (object()["bytes"] as? NSNumber)?.int64Value ?? streams[channel]!.acked
            wake(channel)
        case Wire.error: streams[channel]!.failure = object()["message"] as? String ?? "The sandbox reported an error."
        case Wire.close: finish(channel)
        default: break
        }
    }

    private func wake(_ channel: UInt32) {
        streams[channel]?.waiter?.resume()
        streams[channel]?.waiter = nil
    }

    private func finish(_ channel: UInt32) {
        streams[channel]?.done = true
        wake(channel)
    }

    /// Returns once the agent in the sandbox is connected (or the connection has gone).
    func waitAgent() async throws {
        if !agentConnected && !closed { await withCheckedContinuation { statusWaiters.append($0) } }
        if !agentConnected { throw CloudError("The connection to the sandbox closed.") }
    }

    private func send(_ data: Data) async throws {
        try await task.send(.data(data))
    }

    /// Waits for the stream to change: an acknowledgement, its end, or the connection going.
    private func changed(_ channel: UInt32) async {
        if streams[channel]?.done != false { return }
        await withCheckedContinuation { streams[channel]?.waiter = $0 }
    }

    /// Runs a command in the sandbox and waits for it to exit. `stdin` is streamed to it, and no more than
    /// `window` is sent ahead of what the sandbox has taken, so a big upload doesn't pile up on the way.
    /// `sent` is called with the bytes gone so far.
    func exec(_ argv: [String], stdin: FileHandle? = nil, data: Data? = nil, sent: (@Sendable (Int64) -> Void)? = nil) async throws -> Result {
        guard !closed else { throw CloudError("The connection to the sandbox closed.") }
        let channel = next
        next += 1
        streams[channel] = Stream()
        defer { streams[channel] = nil }
        try await send(Wire.frame(Wire.execStart, channel, try JSONSerialization.data(withJSONObject: ["argv": argv])))

        var total: Int64 = 0
        func push(_ piece: Data) async throws {
            var offset = piece.startIndex
            while offset < piece.endIndex, streams[channel]?.done == false {
                while total - (streams[channel]?.acked ?? 0) > Self.window, streams[channel]?.done == false { await changed(channel) }
                let end = min(offset + Self.chunk, piece.endIndex)
                try await send(Wire.frame(Wire.execStdin, channel, piece.subdata(in: offset..<end)))
                total += Int64(end - offset)
                offset = end
                sent?(total)
            }
        }
        if let data { try await push(data) }
        if let stdin {
            while streams[channel]?.done == false {
                // read off the actor: a pipe's read blocks until git has more
                let piece = await Task.detached { stdin.availableData }.value
                if piece.isEmpty { break }
                try await push(piece)
            }
        }
        if streams[channel]?.done == false { try await send(Wire.frame(Wire.execStdinEOF, channel)) }
        while streams[channel]?.done == false { await changed(channel) }
        guard let stream = streams[channel] else { throw CloudError("The connection to the sandbox closed.") }
        if let failure = stream.failure { throw CloudError(failure) }
        if closed && stream.result.code != 0 { throw CloudError("The connection to the sandbox closed.") }
        return stream.result
    }

    func close() {
        task.cancel(with: .normalClosure, reason: nil)
    }
}

// MARK: - Local commands

/// Runs a program here and returns what it printed. `git` and `tar` are found the way the user's shell finds them.
enum Local {
    static var environment: [String: String] {
        var env = LaunchEnv.environment(tab: nil) ?? ProcessInfo.processInfo.environment
        env["COPYFILE_DISABLE"] = "1"   // no ._ files from macOS tar
        return env
    }

    static func process(_ argv: [String], cwd: String, stdin: Any? = nil, stdout: Any? = nil) -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = argv
        p.currentDirectoryURL = URL(fileURLWithPath: cwd)
        p.environment = environment
        p.standardInput = stdin ?? FileHandle.nullDevice
        p.standardOutput = stdout ?? Pipe()
        p.standardError = Pipe()
        return p
    }

    /// The command's output and whether it succeeded. Run off the main thread.
    static func run(_ argv: [String], cwd: String, input: Data? = nil) -> (out: Data, ok: Bool) {
        let out = Pipe()
        let inPipe = input.map { _ in Pipe() }
        let p = process(argv, cwd: cwd, stdin: inPipe, stdout: out)
        guard (try? p.run()) != nil else { return (Data(), false) }
        if let input, let inPipe {
            DispatchQueue.global().async {
                inPipe.fileHandleForWriting.write(input)
                try? inPipe.fileHandleForWriting.close()
            }
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (data, p.terminationStatus == 0)
    }

    static func text(_ argv: [String], cwd: String) -> String? {
        let r = run(argv, cwd: cwd)
        return r.ok ? String(decoding: r.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }
}

// MARK: - The repository

struct CloudRepo {
    let root: String, name: String, branch: String, head: String, origin: String

    /// The git repository a folder is in.
    static func at(_ dir: String) throws -> CloudRepo {
        guard let root = Local.text(["git", "rev-parse", "--show-toplevel"], cwd: dir) else {
            throw CloudError("This session's folder isn't in a git repository, so there is nothing to sync to a sandbox.")
        }
        guard let head = Local.text(["git", "rev-parse", "HEAD"], cwd: root), head != "HEAD", !head.isEmpty else {
            throw CloudError("This repository has no commits yet. Commit once before sending it to the cloud.")
        }
        let name = (root as NSString).lastPathComponent.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "-", options: .regularExpression)
        return CloudRepo(root: root, name: name,
                         branch: Local.text(["git", "symbolic-ref", "--short", "-q", "HEAD"], cwd: root) ?? "",
                         head: head, origin: Local.text(["git", "remote", "get-url", "origin"], cwd: root) ?? "")
    }

    // Which sandbox this repository went to last time (.git/studio-cloud.json), so the next ⌘I from it goes
    // to the same one, and only sends what changed.
    private var linkPath: String { root + "/.git/studio-cloud.json" }

    var linkedSandbox: String? {
        guard let d = FileManager.default.contents(atPath: linkPath),
              let link = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              link["server"] as? String == Account.serverURL.absoluteString else { return nil }
        return link["sandbox"] as? String
    }

    func link(to sandbox: String) {
        let link = ["sandbox": sandbox, "server": Account.serverURL.absoluteString]
        try? JSONSerialization.data(withJSONObject: link, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: linkPath))
    }

    /// A small tar of what git hasn't committed: meta.json, the diff against HEAD, and the untracked files.
    func overlay() throws -> Data {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("studio-cloud-sync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let diff = Local.run(["git", "diff", "--binary", "HEAD"], cwd: root)
        guard diff.ok else { throw CloudError("Couldn't read the uncommitted changes (git diff failed).") }
        try diff.out.write(to: tmp.appendingPathComponent("changes.patch"))
        var files = ["meta.json", "changes.patch"]

        let untracked = Local.run(["git", "ls-files", "--others", "--exclude-standard", "-z"], cwd: root).out
        if !untracked.isEmpty {
            let tar = Local.run(["tar", "-cf", tmp.appendingPathComponent("untracked.tar").path, "--null", "-T", "-"], cwd: root, input: untracked)
            guard tar.ok else { throw CloudError("Couldn't pack the untracked files.") }
            files.append("untracked.tar")
        }
        let meta: [String: Any] = ["repo": name, "branch": branch, "head": head, "originUrl": origin]
        try JSONSerialization.data(withJSONObject: meta).write(to: tmp.appendingPathComponent("meta.json"))
        let packed = Local.run(["tar", "-cf", "-"] + files, cwd: tmp.path)
        guard packed.ok else { throw CloudError("Couldn't pack the uncommitted changes.") }
        return packed.out
    }

    /// Starts git writing the objects the sandbox needs: everything of HEAD's commit (no base), or a thin
    /// pack of what is new since `base`. `shallow` is where the sandbox's history stops.
    func pack(base: String?, shallow: [String]) throws -> (output: FileHandle, wait: () -> Void) {
        let out = Pipe()
        if let base {
            let commits = shallow.filter { $0.range(of: "^[0-9a-f]{40,64}$", options: .regularExpression) != nil }
            let revs = (commits.map { "--shallow \($0)" } + [head, "^\(base)"]).joined(separator: "\n") + "\n"
            let input = Pipe()
            let p = Local.process(["git", "pack-objects", "--stdout", "-q", "--revs", "--thin"] + (shallow.isEmpty ? [] : ["--shallow"]),
                                  cwd: root, stdin: input, stdout: out)
            try p.run()
            input.fileHandleForWriting.write(Data(revs.utf8))
            try? input.fileHandleForWriting.close()
            try? out.fileHandleForWriting.close()   // ours: the reader sees the end when git is done
            return (out.fileHandleForReading, { p.waitUntilExit() })
        }
        let between = Pipe()
        let list = Local.process(["git", "rev-list", "--objects", "--max-count=1", head], cwd: root, stdout: between)
        let p = Local.process(["git", "pack-objects", "--stdout", "-q"], cwd: root, stdin: between, stdout: out)
        try list.run()
        try p.run()
        try? between.fileHandleForWriting.close()
        try? out.fileHandleForWriting.close()
        return (out.fileHandleForReading, { list.waitUntilExit(); p.waitUntilExit() })
    }
}

enum CloudSync {
    /// Brings the sandbox's copy of the repository to what is in the folder now, uncommitted work included.
    /// Returns where the repository is in the sandbox, and how it got there (snapshot, incremental, up-to-date).
    static func push(_ repo: CloudRepo, over conn: CloudConn, say: @escaping @Sendable (String) -> Void) async throws -> (dest: String, mode: String) {
        let status = try await conn.exec(["sandboxd", "sync-status", "--repo", repo.name])
        guard status.code == 0 else { throw CloudError("Sync failed: \(status.text)") }
        let have = status.lastLine
        let theirs = have["localHead"] as? String ?? ""
        let shallow = have["shallow"] as? [String] ?? []

        var mode = "snapshot"
        var base: String?
        if theirs == repo.head {
            mode = "up-to-date"
        } else if !theirs.isEmpty,
                  Local.run(["git", "cat-file", "-e", theirs + "^{commit}"], cwd: repo.root).ok,
                  Local.run(["git", "merge-base", "--is-ancestor", theirs, repo.head], cwd: repo.root).ok {
            mode = "incremental"
            base = theirs
        }

        func send(_ mode: String, base: String?) async throws -> CloudConn.Result {
            let (stream, wait) = try repo.pack(base: base, shallow: shallow)
            defer { wait() }
            let started = Date()
            let what = mode == "snapshot" ? "a snapshot" : "changes"
            return try await conn.exec(["sandboxd", "sync-pack", "--repo", repo.name, "--head", repo.head] + (mode == "snapshot" ? ["--shallow"] : []),
                                       stdin: stream) { n in
                let mib = Double(n) / 1_048_576
                say(String(format: "Sending %@: %.1f MiB · %.0f MiB/s", what, mib, mib / max(Date().timeIntervalSince(started), 0.001)))
            }
        }
        if mode != "up-to-date" {
            var res = try await send(mode, base: base)
            // A thin pack can still lean on objects the sandbox lacks; a full snapshot of HEAD always works.
            if res.code != 0, mode == "incremental", res.text.range(of: "index-pack|unresolved delta|missing", options: [.regularExpression, .caseInsensitive]) != nil {
                mode = "snapshot"
                res = try await send(mode, base: nil)
            }
            guard res.code == 0 else { throw CloudError("Sync failed: \(res.text)") }
        }

        say("Applying uncommitted changes…")
        let applied = try await conn.exec(["sandboxd", "sync-apply"], data: try repo.overlay())
        guard applied.code == 0, let dest = applied.lastLine["dest"] as? String, !dest.isEmpty else {
            throw CloudError("Sync failed: \(applied.text)")
        }
        return (dest, mode)
    }
}

// MARK: - The conversation

enum CloudConversation {
    private static var projects: String {
        (ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"] ?? NSHomeDirectory() + "/.claude") + "/projects"
    }

    /// A session's transcript file. Claude may still be writing it, so this gives it a moment to appear.
    static func transcript(of session: String) async throws -> String {
        for _ in 0..<25 {
            let dirs = (try? FileManager.default.contentsOfDirectory(atPath: projects)) ?? []
            if let found = dirs.map({ "\(projects)/\($0)/\(session).jsonl" }).first(where: { FileManager.default.fileExists(atPath: $0) }) {
                return found
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw CloudError("This session has no saved conversation yet, so there's nothing to move. Send a message first.")
    }

    /// The transcript and its subagents' (they sit in a folder next to it), with the repository's path here
    /// replaced by where it is in the sandbox, as a tar.
    static func tar(session: String, transcript: String, localRoot: String, sandboxRoot: String) throws -> Data {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("studio-cloud-handoff-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        let from = Data(localRoot.utf8), to = Data(sandboxRoot.utf8)
        func copy(_ source: String, to relative: String, rewrite: Bool) throws {
            var data = try Data(contentsOf: URL(fileURLWithPath: source))
            if rewrite { data = data.replacing(from, with: to) }
            let target = tmp.appendingPathComponent(relative)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: target)
        }
        try copy(transcript, to: "\(session).jsonl", rewrite: true)
        var files = ["\(session).jsonl"]
        let base = (transcript as NSString).deletingLastPathComponent
        let extra = "\(base)/\(session)"
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: extra, isDirectory: &isDir), isDir.boolValue, let walker = fm.enumerator(atPath: extra) {
            for case let rel as String in walker {
                let path = "\(extra)/\(rel)"
                var d: ObjCBool = false
                guard fm.fileExists(atPath: path, isDirectory: &d), !d.boolValue else { continue }
                try copy(path, to: "\(session)/\(rel)", rewrite: rel.hasSuffix(".jsonl") || rel.hasSuffix(".json"))
            }
            files.append(session)
        }
        let packed = Local.run(["tar", "-cf", "-"] + files, cwd: tmp.path)
        guard packed.ok else { throw CloudError("Couldn't pack the conversation.") }
        return packed.out
    }
}

private extension Data {
    func replacing(_ target: Data, with replacement: Data) -> Data {
        guard !target.isEmpty else { return self }
        var out = Data()
        out.reserveCapacity(count)
        var start = startIndex
        while let found = range(of: target, in: start..<endIndex) {
            out.append(self[start..<found.lowerBound])
            out.append(replacement)
            start = found.upperBound
        }
        out.append(self[start..<endIndex])
        return out
    }
}

// MARK: - MCP servers

/// An MCP server that could go to a sandbox with a session.
struct CloudMCPServer: Identifiable {
    let name: String
    let kind: String        // http, sse, stdio
    let summary: String     // the host and path, or the command line
    /// It is (also) on this Mac; `config` is then what is uploaded when it is chosen.
    let onMac: Bool
    let pushable: Bool
    let reason: String      // why it can't go, when it can't
    var chosen: Bool
    var config: [String: Any]?
    var id: String { name }
}

enum CloudMCP {
    /// Launchers a sandbox has as well.
    private static let cloudCommands: Set<String> = ["npx", "bunx", "uvx", "pnpx", "pipx"]

    private static func kind(_ c: [String: Any]) -> String {
        let type = c["type"] as? String ?? ""
        if type == "http" || type == "sse" { return type }
        return (c["url"] as? String ?? "").isEmpty || !(c["command"] as? String ?? "").isEmpty ? "stdio" : "http"
    }

    /// Whether a server on this Mac can work from a sandbox, and why not when it can't: a remote server has
    /// to be off this machine and its network, and a command has to be one a sandbox has too.
    private static func pushable(_ c: [String: Any]) -> (Bool, String) {
        if kind(c) != "stdio" {
            guard let host = URL(string: c["url"] as? String ?? "")?.host?.lowercased() else { return (false, "its URL can't be read") }
            let local = host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".localhost") || host == "::1"
                || host.range(of: #"^(127\.|10\.|192\.168\.|169\.254\.|172\.(1[6-9]|2[0-9]|3[01])\.)"#, options: .regularExpression) != nil
            return local ? (false, "it runs on this Mac or its network") : (true, "")
        }
        let command = ((c["command"] as? String ?? "") as NSString).lastPathComponent
        if command.isEmpty { return (false, "it has no command") }
        return cloudCommands.contains(command) ? (true, "") : (false, "it is a program on this Mac (\(command))")
    }

    private static func summary(_ c: [String: Any]) -> String {
        if kind(c) != "stdio" {
            let u = URL(string: c["url"] as? String ?? "")
            return (u?.host ?? "") + (u?.path ?? "")
        }
        let command = ((c["command"] as? String ?? "") as NSString).lastPathComponent
        return ([command] + (c["args"] as? [String] ?? [])).joined(separator: " ")
    }

    /// The servers Claude Code has for a folder: the user's own, and the ones added for that project.
    /// (A repository's .mcp.json goes along with the repository.)
    private static func local(cwd: String) -> [String: [String: Any]] {
        let dir = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"] ?? NSHomeDirectory()
        guard let data = FileManager.default.contents(atPath: dir + "/.claude.json"),
              let file = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [:] }
        var out: [String: [String: Any]] = [:]
        func add(_ servers: Any?) {
            for (name, config) in servers as? [String: Any] ?? [:] {
                // "studio" is Studio's own server for this app: it means nothing in a sandbox
                guard name != "studio", name.range(of: "^[A-Za-z0-9_-]{1,64}$", options: .regularExpression) != nil,
                      let config = config as? [String: Any] else { continue }
                out[name] = config
            }
        }
        add(file["mcpServers"])
        let projects = file["projects"] as? [String: Any] ?? [:]
        for dir in [Local.text(["git", "rev-parse", "--show-toplevel"], cwd: cwd), cwd].compactMap({ $0 }) {
            add((projects[dir] as? [String: Any])?["mcpServers"])
        }
        return out
    }

    /// Every server that could go with a session from this folder: the account's and this Mac's, by name.
    static func choices(cwd: String) async throws -> [CloudMCPServer] {
        let account = (try await CloudAPI.call("GET", "v1/mcp") as? [String: Any])?["servers"] as? [[String: Any]] ?? []
        let mine = await Task.detached { local(cwd: cwd) }.value
        var byName: [String: CloudMCPServer] = [:]
        for s in account {
            guard let name = s["name"] as? String else { continue }
            let kind = s["transport"] as? String ?? ""
            let line = kind == "stdio"
                ? ([s["command"] as? String ?? ""] + (s["args"] as? [String] ?? [])).joined(separator: " ")
                : (s["url"] as? String ?? "").replacingOccurrences(of: "^https?://", with: "", options: .regularExpression)
            byName[name] = CloudMCPServer(name: name, kind: kind, summary: line, onMac: false, pushable: true, reason: "",
                                          chosen: s["enabled"] as? Bool ?? true)
        }
        for (name, config) in mine {
            let (ok, reason) = pushable(config)
            if let existing = byName[name] {
                // in the account already: this Mac's copy refreshes it when it can
                byName[name] = CloudMCPServer(name: name, kind: existing.kind, summary: existing.summary, onMac: true, pushable: true, reason: "",
                                              chosen: existing.chosen, config: ok ? config : nil)
            } else {
                byName[name] = CloudMCPServer(name: name, kind: kind(config), summary: summary(config), onMac: true, pushable: ok, reason: reason,
                                              chosen: ok, config: config)
            }
        }
        return byName.values.sorted { $0.name < $1.name }
    }

    /// Adds this Mac's chosen servers to the account, so a sandbox can be given them by name.
    static func upload(_ servers: [CloudMCPServer]) async throws {
        func filled(_ m: Any?) -> [String: String] { (m as? [String: String] ?? [:]).filter { !$0.value.isEmpty } }
        for s in servers where s.pushable {
            guard let c = s.config else { continue }
            var body: [String: Any] = ["transport": kind(c), "source": "studio"]
            if kind(c) == "stdio" {
                body["command"] = ((c["command"] as? String ?? "") as NSString).lastPathComponent
                body["args"] = c["args"] as? [String] ?? []
                body["env"] = filled(c["env"])
            } else {
                body["url"] = c["url"] as? String ?? ""
                body["headers"] = filled(c["headers"])
            }
            do {
                try await CloudAPI.call("PUT", "v1/mcp/\(s.name)", body)
            } catch {
                throw CloudError("Couldn't add the MCP server \(s.name) to your account: \(error.localizedDescription)")
            }
        }
    }
}
