import Foundation

// Saving conversations to the Studio account, the part that sends: each conversation's transcript file goes
// to studio-server (internal/conversations there) as it grows, in pieces of whole lines, so the account's
// other devices can read it. ConversationSync.swift decides whether anything is sent at all (signed in, the
// server keeps conversations, the switch on) and hands this the files; nothing here knows about the app.
//
// The server keeps how far into each file it has (`size`), and a piece must start exactly there. This side
// remembers the same per file, with the file's identity, in a small JSON file: a transcript that was replaced
// by another file, or is shorter than what was sent, is deleted on the server and sent again from the start.

/// A conversation Studio shows whose transcript is a file of JSON lines on this Mac.
struct ConversationFile: Hashable, Sendable {
    let agent: String   // "claude" or "codex"
    let id: String
    let path: String
    var cwd: String
    var title: String
    /// The model it last ran on and its token counts, as its status bar shows them.
    var model = ""
    var tokensIn = 0
    var tokensOut = 0

    var key: String { agent + "/" + id }
}

/// Why the server won't take anything more for now. None of these is cured by trying again.
enum ConversationStop: Sendable, Equatable {
    /// The server wants the terms agreed to first. It doesn't yet; this is for when it does.
    case termsRequired
    /// This server keeps no conversations.
    case unavailable
}

actor ConversationUploader {
    /// The most of a file sent in one request, and the longest single line that is sent at all. A longer
    /// line (a pasted image, a huge tool result) is left out: the server is told the piece covers it.
    static let pieceBytes = 4 << 20
    static let longestLine = 12 << 20

    private struct Sent: Codable, Equatable {
        var dev: UInt64
        var ino: UInt64
        var offset: UInt64
    }
    private struct State: Codable {
        var user = ""
        var files: [String: Sent] = [:]
    }
    private struct Failure: Error { let message: String }
    private enum Answer { case saved(UInt64), conflict(UInt64), stop(ConversationStop) }

    private let server: URL
    private let device: String
    private let token: @Sendable () async throws -> String
    private let stateURL: URL
    private let http: URLSession
    private var state: State
    private var queue: [ConversationFile] = []
    private var running: Set<String> = []
    /// Files whose last try failed, and the size each had then. One is tried again when it has grown, or
    /// when something that could have been the cause changed (`retry()`: the network came back).
    private var failed: [String: UInt64] = [:]
    private var stopped = false
    private let onStop: @Sendable (ConversationStop) -> Void
    private let onError: @Sendable (String?) -> Void

    /// `user` is whose conversations these are: what was remembered for someone else is forgotten.
    /// `stateURL` is where to remember how far each file has been sent.
    init(server: URL, user: String, device: String, stateURL: URL,
         token: @escaping @Sendable () async throws -> String,
         onStop: @escaping @Sendable (ConversationStop) -> Void = { _ in },
         onError: @escaping @Sendable (String?) -> Void = { _ in }) {
        self.server = server
        self.device = device
        self.token = token
        self.stateURL = stateURL
        self.onStop = onStop
        self.onError = onError
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 120
        http = URLSession(configuration: config)
        var loaded = (try? Data(contentsOf: stateURL)).flatMap { try? JSONDecoder().decode(State.self, from: $0) } ?? State()
        if loaded.user != user { loaded = State(user: user) }
        state = loaded
    }

    /// The conversations Studio shows right now. Each one that has grown since it was last sent is sent, two
    /// at a time. Called whenever Studio has looked at the transcripts again.
    func offer(_ files: [ConversationFile]) {
        guard !stopped else { return }
        for f in files where !running.contains(f.key) && !queue.contains(where: { $0.key == f.key }) {
            guard let now = Self.identity(f.path) else { continue }
            if let sent = state.files[f.key], sent.dev == now.dev, sent.ino == now.ino, sent.offset == now.size { continue }
            if failed[f.key] == now.size { continue }
            queue.append(f)
        }
        pump()
    }

    /// Try the files that failed again: what stopped them may be over.
    func retry() { failed = [:] }

    /// Send nothing more (signed out, or switched off). Requests already on their way finish.
    func stop() {
        stopped = true
        queue = []
    }

    /// Forget how far every file was sent, as after the saved copies were deleted on the server.
    func forgetAll() {
        state.files = [:]
        failed = [:]
        persist()
    }

    private func pump() {
        while running.count < 2, !queue.isEmpty {
            let f = queue.removeFirst()
            running.insert(f.key)
            Task {
                await self.send(f)
                self.running.remove(f.key)
                self.pump()
            }
        }
    }

    /// Send everything of one file that isn't on the server yet.
    private func send(_ f: ConversationFile) async {
        var conflicts = 0
        do {
            while !stopped {
                guard let now = Self.identity(f.path) else { return }
                var sent = state.files[f.key]
                if let s = sent, s.dev != now.dev || s.ino != now.ino || s.offset > now.size {
                    // not the file that was sent: start it over
                    try await delete(f)
                    sent = nil
                    state.files[f.key] = nil
                    persist()
                }
                let offset = sent?.offset ?? 0
                guard now.size > offset, let piece = Self.piece(of: f.path, from: offset) else { break }
                switch try await put(f, offset: offset, piece: piece) {
                case .saved(let size):
                    conflicts = 0
                    state.files[f.key] = Sent(dev: now.dev, ino: now.ino, offset: size)
                case .conflict(let size):
                    conflicts += 1
                    if conflicts > 3 { throw Failure(message: "Studio's server and this Mac disagree about a saved conversation.") }
                    if sent != nil, size > offset, size <= now.size, Self.lineEnds(f.path, at: size) {
                        // a piece of this file got there and its answer didn't get back: carry on after it
                        state.files[f.key] = Sent(dev: now.dev, ino: now.ino, offset: size)
                    } else {
                        // the server has something we can't vouch for (nothing remembered here, or it is
                        // behind what was sent): replace it with this file
                        try await delete(f)
                        state.files[f.key] = nil
                    }
                case .stop(let why):
                    stopped = true
                    queue = []
                    onStop(why)
                    return
                }
                persist()
            }
            failed[f.key] = nil
            if failed.isEmpty { onError(nil) }
        } catch {
            if let size = Self.identity(f.path)?.size { failed[f.key] = size }
            onError((error as? Failure)?.message ?? error.localizedDescription)
        }
    }

    // MARK: The server

    private func request(_ method: String, _ f: ConversationFile, query: [URLQueryItem] = []) async throws -> URLRequest {
        let url = server.appendingPathComponent("v1/conversations").appendingPathComponent(f.agent).appendingPathComponent(f.id)
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            parts.queryItems = query
            // URLComponents leaves "+" alone, and a server reads it as a space
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        var req = URLRequest(url: parts.url!)
        req.httpMethod = method
        req.setValue("Bearer \(try await token())", forHTTPHeaderField: "Authorization")
        return req
    }

    private func put(_ f: ConversationFile, offset: UInt64, piece: Piece) async throws -> Answer {
        var req = try await request("PUT", f, query: [
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "next", value: String(piece.next)),
            URLQueryItem(name: "title", value: String(f.title.prefix(200))),
            URLQueryItem(name: "cwd", value: f.cwd),
            URLQueryItem(name: "device", value: device),
            URLQueryItem(name: "model", value: f.model),
            URLQueryItem(name: "tokens_in", value: String(f.tokensIn)),
            URLQueryItem(name: "tokens_out", value: String(f.tokensOut)),
        ])
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await http.upload(for: req, from: Self.deflate(piece.text))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let size = (json["size"] as? NSNumber)?.uint64Value
        switch (status, json["error"] as? String) {
        case (200, _): return .saved(size ?? piece.next)
        case (409, _): return .conflict(size ?? 0)
        case (403, "terms_required"): return .stop(.termsRequired)
        case (503, "unavailable"), (404, _), (405, _): return .stop(.unavailable)   // 404/405: a server from before this
        default: throw Failure(message: (json["message"] as? String) ?? "The Studio server answered \(status).")
        }
    }

    private func delete(_ f: ConversationFile) async throws {
        let (data, response) = try await http.data(for: try await request("DELETE", f))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            throw Failure(message: (json?["message"] as? String) ?? "The Studio server answered \(status).")
        }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: stateURL, options: .atomic)
    }

    // MARK: The file

    private static func identity(_ path: String) -> (dev: UInt64, ino: UInt64, size: UInt64)? {
        var st = stat()
        guard stat(path, &st) == 0, st.st_size >= 0 else { return nil }
        return (UInt64(bitPattern: Int64(st.st_dev)), UInt64(st.st_ino), UInt64(st.st_size))
    }

    /// Whole lines of a file, and where in the file they end.
    struct Piece {
        var text: Data
        var next: UInt64
    }

    /// The next whole lines of the file from `offset`: up to `pieceBytes` of them, or one longer line by
    /// itself. A line longer than `longestLine` gives a piece with no text that ends after it. Nil when no
    /// line has been finished since `offset` (the agent is still writing it).
    static func piece(of path: String, from offset: UInt64) -> Piece? {
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        func read(_ at: UInt64, _ count: Int) -> Data {
            guard (try? fh.seek(toOffset: at)) != nil else { return Data() }
            return (try? fh.read(upToCount: count)) ?? Data()
        }
        var line = read(offset, pieceBytes)
        if let end = line.lastIndex(of: 0x0A) {
            let length = end - line.startIndex + 1
            return Piece(text: line.prefix(length), next: offset + UInt64(length))
        }
        // one line, longer than a piece: read on to its end
        var at = offset + UInt64(line.count)
        while true {
            let more = read(at, 1 << 20)
            if more.isEmpty { return nil }
            if let end = more.firstIndex(of: 0x0A) {
                let length = end - more.startIndex + 1
                let next = at + UInt64(length)
                guard line.count + length <= longestLine else { return Piece(text: Data(), next: next) }
                line.append(more.prefix(length))
                return Piece(text: line, next: next)
            }
            if line.count <= longestLine { line.append(more) }   // past that it is dropped anyway: don't hold it
            at += UInt64(more.count)
        }
    }

    /// Whether a line ends just before `offset`: only such a place can be where a piece ended.
    private static func lineEnds(_ path: String, at offset: UInt64) -> Bool {
        guard offset > 0, let fh = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? fh.close() }
        guard (try? fh.seek(toOffset: offset - 1)) != nil else { return false }
        return (try? fh.read(upToCount: 1)) == Data([0x0A])
    }

    /// Raw DEFLATE, which is what the server inflates.
    static func deflate(_ text: Data) -> Data {
        // an empty stream: the system's compressor makes nothing of no input
        guard !text.isEmpty, let out = try? (text as NSData).compressed(using: .zlib) as Data, !out.isEmpty else {
            return text.isEmpty ? Data([0x03, 0x00]) : Self.stored(text)
        }
        return out
    }

    /// DEFLATE without compressing (stored blocks), for the case the compressor fails.
    private static func stored(_ text: Data) -> Data {
        var out = Data(capacity: text.count + text.count / 65_535 * 5 + 5)
        var at = text.startIndex
        while at < text.endIndex {
            let n = min(65_535, text.endIndex - at)
            let last: UInt8 = at + n == text.endIndex ? 1 : 0
            out.append(contentsOf: [last, UInt8(n & 0xFF), UInt8(n >> 8), UInt8(~n & 0xFF), UInt8((~n >> 8) & 0xFF)])
            out.append(text[at..<(at + n)])
            at += n
        }
        return out
    }
}
