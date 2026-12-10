// studio-attach --cloud <server url> <sandbox id> [shell]: a Studio tab's terminal on a cloud sandbox's
// Claude, or with `shell` on a shell of its own in the sandbox (⌃` from a cloud tab). A shell that is
// reconnected is a new one: the sandbox ends a shell when its stream closes.
//
// Like the worker mode, it passes the terminal through raw and reconnects on its own. The other end is
// Studio's server, which relays to the agent in the sandbox in frames: [type: u8][channel: u32 BE][payload],
// channel 0 for the sandbox as a whole (its status, links to open here), any other channel one stream.
// The access token comes from the Studio app each time it connects (the app keeps it fresh), over the
// app's local control port.
import Foundation
import Darwin

private enum Frame {
    static let ptyOpen: UInt8 = 1, ptyData: UInt8 = 10, ptyResize: UInt8 = 11, close: UInt8 = 18, error: UInt8 = 20
    static let status: UInt8 = 30, openURL: UInt8 = 31, ping: UInt8 = 35

    static func encode(_ type: UInt8, _ channel: UInt32, _ payload: Data = Data()) -> Data {
        var d = Data([type, UInt8(channel >> 24), UInt8((channel >> 16) & 0xff), UInt8((channel >> 8) & 0xff), UInt8(channel & 0xff)])
        d.append(payload)
        return d
    }
    static func json(_ type: UInt8, _ channel: UInt32, _ object: [String: Any]) -> Data {
        encode(type, channel, (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
    }
}

/// Asks the running Studio app for an access token (its control port: one JSON line each way).
private func studioToken() -> String? {
    let env = ProcessInfo.processInfo.environment
    guard let file = env["STUDIO_CONTROL_FILE"], let data = FileManager.default.contents(atPath: file),
          let control = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let port = control["port"] as? Int, let secret = control["token"] as? String else { return nil }
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var tv = timeval(tv_sec: 30, tv_usec: 0)   // the app may have to refresh the token first
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(UInt16(port).bigEndian)
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    guard ok == 0, var line = try? JSONSerialization.data(withJSONObject: ["token": secret, "method": "cloud_token", "params": [:]]) else { return nil }
    line.append(0x0A)
    _ = line.withUnsafeBytes { write(fd, $0.baseAddress, line.count) }
    var reply = Data()
    var buf = [UInt8](repeating: 0, count: 16384)
    while !reply.contains(0x0A) {
        let n = read(fd, &buf, buf.count)
        if n <= 0 { break }
        reply.append(contentsOf: buf[0..<n])
    }
    let obj = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any]
    return (obj?["result"] as? [String: Any])?["token"] as? String
}

private final class CloudLink: NSObject, URLSessionWebSocketDelegate {
    private let server: URL, sandbox: String, mode: String
    private var urlSession: URLSession!
    private let lock = NSLock()
    private var task: URLSessionWebSocketTask?
    private var isOpen = false
    /// The terminal stream's channel, once it is open on this connection.
    private var channel: UInt32 = 0
    private var nextChannel: UInt32 = 1
    private var retries = 0
    private var said = ""
    private var pinger: DispatchSourceTimer?

    init(server: URL, sandbox: String, shell: Bool) {
        self.server = server; self.sandbox = sandbox; self.mode = shell ? "shell" : "main"
        super.init()
        urlSession = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
    }

    private func say(_ s: String) {
        guard s != said else { return }   // once, not at every status frame
        said = s
        FileHandle.standardOutput.write(("\r\n\u{1b}[2m" + s + "\u{1b}[0m\r\n").data(using: .utf8)!)
    }

    private func size() -> (Int, Int) {
        var w = winsize()
        return ioctl(STDOUT_FILENO, TIOCGWINSZ, &w) == 0 && w.ws_col > 0 ? (Int(w.ws_col), Int(w.ws_row)) : (120, 40)
    }

    func connect() {
        guard let token = studioToken() else {
            // Studio isn't running, or isn't signed in: nothing to reconnect to until it is
            say("Studio isn't signed in (Settings → Account). Waiting…")
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { self.connect() }
            return
        }
        var comps = URLComponents(url: server.appendingPathComponent("v1/boxes/\(sandbox)/attach"), resolvingAgainstBaseURL: false)!
        comps.scheme = comps.scheme == "https" ? "wss" : "ws"
        comps.queryItems = [URLQueryItem(name: "kind", value: "cli")]
        var req = URLRequest(url: comps.url!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let t = urlSession.webSocketTask(with: req)
        t.maximumMessageSize = 32 << 20
        lock.lock(); task = t; channel = 0; nextChannel = 1; lock.unlock()
        t.resume()
        receive(t)
    }

    func urlSession(_ s: URLSession, webSocketTask t: URLSessionWebSocketTask, didOpenWithProtocol p: String?) {
        lock.lock(); isOpen = true; lock.unlock()
        if retries > 0 { say("Reconnected.") }
        retries = 0
        // a ping now and then keeps the connection from being dropped as idle
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + 25, repeating: 25)
        timer.setEventHandler { [weak self] in self?.send(Frame.json(Frame.ping, 0, ["t": Int(Date().timeIntervalSince1970)])) }
        timer.resume()
        lock.lock(); pinger?.cancel(); pinger = timer; lock.unlock()
    }

    func urlSession(_ s: URLSession, webSocketTask t: URLSessionWebSocketTask, didCloseWith code: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        if code.rawValue == 4404 {
            say("This sandbox no longer exists.")
            exit(0)
        }
    }

    private func send(_ d: Data) {
        lock.lock(); let t = isOpen ? task : nil; lock.unlock()
        t?.send(.data(d)) { _ in }
    }

    /// Opens the terminal on the sandbox's Claude (or a new shell there), at this tab's size.
    private func openTerminal() {
        lock.lock()
        guard channel == 0 else { lock.unlock(); return }
        channel = nextChannel; nextChannel += 1
        let ch = channel
        lock.unlock()
        let (c, r) = size()
        send(Frame.json(Frame.ptyOpen, ch, ["mode": mode, "cols": c, "rows": r, "term": "xterm-256color", "colorterm": "truecolor"]))
    }

    func keys(_ d: Data) {
        lock.lock(); let ch = channel; lock.unlock()
        if ch != 0 { send(Frame.encode(Frame.ptyData, ch, d)) }
    }

    func resized() {
        lock.lock(); let ch = channel; lock.unlock()
        let (c, r) = size()
        if ch != 0 { send(Frame.json(Frame.ptyResize, ch, ["cols": c, "rows": r])) }
    }

    private func receive(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(.data(let d)) where d.count >= 5:
                self.frame(d)
                self.receive(t)
            case .success: self.receive(t)
            case .failure: self.dropped(t)
            }
        }
    }

    private func frame(_ d: Data) {
        let type = d[d.startIndex]
        let ch = d.dropFirst().prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        let payload = d.dropFirst(5)
        func object() -> [String: Any] { ((try? JSONSerialization.jsonObject(with: payload)) as? [String: Any]) ?? [:] }
        lock.lock(); let mine = channel; lock.unlock()
        if ch == 0 {
            switch type {
            case Frame.status:
                let s = object()
                if s["agentConnected"] as? Bool == true {
                    openTerminal()
                } else {
                    // the server starts a stopped sandbox when a tab attaches: say what it is doing meanwhile
                    let state = s["state"] as? String ?? ""
                    let reason = s["stateReason"] as? String ?? ""
                    switch state {
                    case "error": say("The sandbox couldn't start: \(reason)")
                    case "deleted", "missing": say("This sandbox no longer exists."); exit(0)
                    default: say(reason.isEmpty ? "Starting the sandbox…" : "Starting the sandbox: \(reason)")
                    }
                }
            case Frame.openURL:
                // a link the sandbox wants opened (signing in to Claude or GitHub) opens on this Mac
                if let url = object()["url"] as? String, url.hasPrefix("https://") || url.hasPrefix("http://") {
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                    p.arguments = [url]
                    try? p.run()
                }
            default: break
            }
            return
        }
        guard ch == mine else { return }
        switch type {
        case Frame.ptyData: FileHandle.standardOutput.write(Data(payload))
        case Frame.error: say(object()["message"] as? String ?? "The sandbox reported an error.")
        case Frame.close:
            // a shell that ended (`exit`) ends the tab, like a shell on this Mac; a new one would be a stranger
            if mode == "shell" { exit(0) }
            // the stream ended (the agent went away, or the session did): a later status opens it again
            lock.lock(); channel = 0; lock.unlock()
        default: break
        }
    }

    private func dropped(_ t: URLSessionWebSocketTask) {
        lock.lock()
        guard task === t else { lock.unlock(); return }
        isOpen = false; channel = 0
        pinger?.cancel(); pinger = nil
        lock.unlock()
        retries += 1
        if retries == 1 { say("Lost the connection to the sandbox; reconnecting…") }
        DispatchQueue.global().asyncAfter(deadline: .now() + min(Double(retries), 5)) { self.connect() }
    }
}

func runCloud(server: URL, sandbox: String, shell: Bool) -> Never {
    // raw mode: every key goes to the sandbox as typed
    var saved = termios()
    tcgetattr(STDIN_FILENO, &saved)
    var raw = saved
    cfmakeraw(&raw)
    tcsetattr(STDIN_FILENO, TCSANOW, &raw)
    cloudSavedTermios = saved
    atexit { var t = cloudSavedTermios; tcsetattr(STDIN_FILENO, TCSANOW, &t) }

    let link = CloudLink(server: server, sandbox: sandbox, shell: shell)
    link.connect()

    signal(SIGWINCH, SIG_IGN)
    let winch = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: .global())
    winch.setEventHandler { link.resized() }
    winch.resume()
    for s in [SIGTERM, SIGHUP, SIGINT] {
        signal(s) { _ in var t = cloudSavedTermios; tcsetattr(STDIN_FILENO, TCSANOW, &t); exit(0) }
    }
    DispatchQueue.global().async {
        var buf = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = read(STDIN_FILENO, &buf, buf.count)
            if n <= 0 { exit(0) }
            link.keys(Data(buf[0..<n]))
        }
    }
    dispatchMain()
}

nonisolated(unsafe) private var cloudSavedTermios = termios()
