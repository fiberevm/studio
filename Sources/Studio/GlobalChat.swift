import AppKit
import Combine
import SwiftUI

// The global chat: one room that everyone using Studio is in, shown as a panel on the right of the window
// (⌥⌘C). Anyone can read it; saying something needs a Studio account. A message is one line of plain text:
// *bold* and _underline_ are drawn, nothing else is (no links, no images). studio-server's internal/chat is
// the other end, and has every line read by a moderator before the room sees it.
//
// Studio is connected to the room only while the panel is showing in some window.

@MainActor
final class GlobalChat: ObservableObject {
    static let shared = GlobalChat()

    /// Whether the panel shows (every window). On until the user closes it, so a new install opens with it.
    static let visibleKey = "chat.visible"
    static let widthKey = "chat.width"
    static let maxLength = 280
    static func toggle() {
        UserDefaults.standard.set(!Pref.bool(visibleKey, default: true), forKey: visibleKey)
    }

    struct Line: Identifiable, Equatable {
        let id: Int64
        let name: String
        /// Tells two people with the same name apart: it picks the name's color.
        let tag: String
        let text: String
        let at: Date
    }

    enum Status { case connecting, connected, offline }

    @Published private(set) var lines: [Line] = []
    @Published private(set) var status: Status = .connecting
    /// Everyone with the chat open, and how many of them are signed in.
    @Published private(set) var online = 0
    @Published private(set) var members = 0
    /// The name the server has us talk under; empty for a guest.
    @Published private(set) var name = ""

    private var viewers = 0
    private var run: Task<Void, Never>?
    private var socket: URLSessionWebSocketTask?
    private var waiting: [Int64: CheckedContinuation<String?, Never>] = [:]
    private var nextRef: Int64 = 1
    private var accountWatch: AnyCancellable?

    private init() {
        // Signing in or out changes who we are in the room: connect again as that.
        accountWatch = Account.shared.$user.map { $0?.id }.removeDuplicates().dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.reconnect() }
            }
    }

    // MARK: Panels

    /// A panel appeared: the first one connects.
    func panelOpened() {
        viewers += 1
        if viewers == 1 { start() }
    }

    /// A panel went away: the last one disconnects.
    func panelClosed() {
        viewers = max(viewers - 1, 0)
        if viewers == 0 { stop() }
    }

    /// Says a line. Returns nil once the room has it, or why it wasn't sent.
    func send(_ text: String) async -> String? {
        guard let socket, status == .connected else { return "Not connected to the chat." }
        let ref = nextRef
        nextRef += 1
        guard let data = try? JSONSerialization.data(withJSONObject: ["type": "say", "ref": ref, "text": text]),
              let frame = String(data: data, encoding: .utf8) else { return "Couldn't send that." }
        return await withCheckedContinuation { cont in
            waiting[ref] = cont
            socket.send(.string(frame)) { [weak self] error in
                guard error != nil else { return }
                Task { @MainActor in self?.answer(ref, "Not connected to the chat.") }
            }
        }
    }

    // MARK: The connection

    private func start() {
        guard run == nil else { return }
        status = .connecting
        run = Task { [weak self] in
            var delay = 1.0
            while !Task.isCancelled {
                guard let self else { return }
                if await self.session() { delay = 1 }
                if Task.isCancelled { return }
                self.status = .offline
                try? await Task.sleep(for: .seconds(delay + Double.random(in: 0...0.5)))
                delay = min(delay * 2, 30)
            }
        }
    }

    private func stop() {
        run?.cancel()
        run = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        dropWaiting()
        online = 0
        members = 0
    }

    private func reconnect() {
        guard run != nil else { return }
        stop()
        start()
    }

    private static var url: URL {
        var c = URLComponents(url: Account.serverURL.appendingPathComponent("v1/chat"), resolvingAgainstBaseURL: false)!
        c.scheme = c.scheme == "http" ? "ws" : "wss"
        return c.url!
    }

    /// One connection, until it ends. True when it got as far as the room.
    private func session() async -> Bool {
        var request = URLRequest(url: Self.url)
        request.timeoutInterval = 20
        // Signed in: say who we are. A session that has ended leaves us a guest (and Account says so).
        if Account.shared.user != nil, let token = try? await Account.shared.accessToken() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if Task.isCancelled { return false }
        let task = URLSession.shared.webSocketTask(with: request)
        socket = task
        task.resume()
        // The server pings; this notices from our side when the connection has silently gone.
        let keepalive = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(40))
                if Task.isCancelled { return }
                task.sendPing { error in if error != nil { task.cancel(with: .abnormalClosure, reason: nil) } }
            }
        }
        defer {
            keepalive.cancel()
            task.cancel(with: .goingAway, reason: nil)
            if socket === task { socket = nil }
            dropWaiting()
        }
        var joined = false
        while !Task.isCancelled {
            guard let message = try? await task.receive() else { break }
            guard socket === task else { break }   // replaced while this was waiting
            guard case .string(let raw) = message,
                  let frame = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
                  let type = frame["type"] as? String else { continue }
            switch type {
            case "hello":
                joined = true
                status = .connected
                name = frame["name"] as? String ?? ""
                count(frame)
                lines = (frame["messages"] as? [[String: Any]] ?? []).compactMap(Self.line)
            case "msg":
                guard let l = Self.line(frame), !lines.contains(where: { $0.id == l.id }) else { break }
                lines.append(l)
                if lines.count > 500 { lines.removeFirst(lines.count - 500) }
            case "online":
                count(frame)
            case "ok":
                if let ref = (frame["ref"] as? NSNumber)?.int64Value { answer(ref, nil) }
            case "no":
                if let ref = (frame["ref"] as? NSNumber)?.int64Value { answer(ref, frame["reason"] as? String ?? "Not sent.") }
            default:
                break
            }
        }
        return joined
    }

    private func count(_ frame: [String: Any]) {
        online = (frame["online"] as? NSNumber)?.intValue ?? online
        members = (frame["members"] as? NSNumber)?.intValue ?? members
    }

    private func answer(_ ref: Int64, _ reason: String?) {
        waiting.removeValue(forKey: ref)?.resume(returning: reason)
    }

    private func dropWaiting() {
        let all = waiting
        waiting = [:]
        all.values.forEach { $0.resume(returning: "Not connected to the chat.") }
    }

    private static let stamp = ISO8601DateFormatter()

    private static func line(_ m: [String: Any]) -> Line? {
        guard let id = (m["id"] as? NSNumber)?.int64Value, let name = m["name"] as? String, let text = m["text"] as? String else { return nil }
        return Line(id: id, name: name, tag: m["tag"] as? String ?? "", text: text,
                    at: (m["at"] as? String).flatMap { stamp.date(from: $0) } ?? Date())
    }
}

// MARK: - *bold* and _underline_

/// A message's text as runs: `*bold*` and `_underline_`, which may sit inside each other. Everything else is
/// drawn as typed. A marker only counts at the edge of a word, so snake_case and 2*3*4 stay as they are.
enum ChatMarkup {
    struct Run: Equatable {
        var text: String
        var bold = false
        var underline = false
    }

    static func runs(_ s: String, bold: Bool = false, underline: Bool = false) -> [Run] {
        let chars = Array(s)
        var out: [Run] = []
        var plain = ""
        func flush() {
            if !plain.isEmpty { out.append(Run(text: plain, bold: bold, underline: underline)); plain = "" }
        }
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "*" || c == "_", !(c == "*" && bold), !(c == "_" && underline),
               i == 0 || !wordy(chars[i - 1]), i + 1 < chars.count, !chars[i + 1].isWhitespace, chars[i + 1] != c,
               let end = close(chars, marker: c, from: i + 1) {
                flush()
                out += runs(String(chars[(i + 1)..<end]), bold: bold || c == "*", underline: underline || c == "_")
                i = end + 1
                continue
            }
            plain.append(c)
            i += 1
        }
        flush()
        return out
    }

    /// The marker that closes the one before `from`: after a non-space, and not followed by a letter or digit.
    private static func close(_ chars: [Character], marker: Character, from: Int) -> Int? {
        var j = from + 1
        while j < chars.count {
            if chars[j] == marker, !chars[j - 1].isWhitespace, j + 1 == chars.count || !wordy(chars[j + 1]) { return j }
            j += 1
        }
        return nil
    }

    private static func wordy(_ c: Character) -> Bool { c.isLetter || c.isNumber }

    @MainActor static func text(_ s: String, size: CGFloat) -> Text {
        runs(s).reduce(Text("")) { acc, r in
            var t = Text(verbatim: r.text)   // verbatim: no Markdown, so nothing becomes a link
            if r.bold { t = t.font(.system(size: size, weight: .bold, design: .monospaced)) }
            if r.underline { t = t.underline() }
            return acc + t
        }
    }
}

// MARK: - The panel

/// The right-hand panel. Drawn like a terminal: the theme's background, monospaced, one line per message.
struct ChatPanel: View {
    @ObservedObject private var chat = GlobalChat.shared
    @ObservedObject private var account = Account.shared
    @ObservedObject private var theme = ThemeChanges.shared
    @EnvironmentObject var store: SessionStore
    @AppStorage(GlobalChat.visibleKey) private var visible = true
    @State private var draft = ""
    @State private var notice: String?
    @State private var sending = false
    @FocusState private var typing: Bool

    private var size: CGFloat { max(store.fontSize - 1, 10) }
    private var mono: Font { .system(size: size, design: .monospaced) }

    var body: some View {
        VStack(spacing: 0) {
            header
            Hairline()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        system("this is #global: everyone using Studio is in this room")
                        system("one line per message. *bold* and _underline_ work; links don't")
                        ForEach(chat.lines) { line in
                            row(line).id(line.id)
                        }
                        SwiftUI.Color.clear.frame(height: 1).id("end")
                    }
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                }
                .defaultScrollAnchor(.bottom)
                .onChange(of: chat.lines.last?.id) { proxy.scrollTo("end", anchor: .bottom) }
            }
            if let notice {
                Text(verbatim: "! " + notice).font(mono).foregroundStyle(TUIColor.error)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10).padding(.bottom, 6)
            }
            Hairline()
            if account.user == nil { guest } else { prompt }
        }
        .background(SwiftUI.Color(nsColor: Theme.background))
        .onAppear { chat.panelOpened() }
        .onDisappear { chat.panelClosed() }
    }

    // "# global   ● 12 online            ×"
    private var header: some View {
        HStack(spacing: 8) {
            Text("#global").font(.system(size: 12, weight: .semibold, design: .monospaced))
            HStack(spacing: 5) {
                Circle().fill(chat.status == .connected ? TUIColor.success : TUIColor.dim).frame(width: 6, height: 6)
                Text(statusText).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
            }
            .help(chat.status == .connected
                  ? "\(chat.online) with the chat open: \(chat.members) signed in, \(chat.online - chat.members) not"
                  : "The global chat of everyone using Studio")
            Spacer(minLength: 0)
            Button { visible = false } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                    .frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Hide the chat (⌥⌘C brings it back)")
        }
        .padding(.leading, 10).padding(.trailing, 6)
        .frame(height: 35)
        .background(SwiftUI.Color(nsColor: Theme.chrome))
    }

    private var statusText: String {
        switch chat.status {
        case .connected: return "\(chat.online) online"
        case .connecting: return "connecting…"
        case .offline: return "offline, retrying…"
        }
    }

    private func system(_ text: String) -> some View {
        (Text(verbatim: "*** ").foregroundColor(TUIColor.dim) + ChatMarkup.text(text, size: size).foregroundColor(TUIColor.dim))
            .font(mono)
            .fixedSize(horizontal: false, vertical: true)
    }

    // "14:02 ada: the message"
    private func row(_ line: GlobalChat.Line) -> some View {
        (Text(verbatim: Self.clock.string(from: line.at) + " ").foregroundColor(TUIColor.dim)
            + Text(verbatim: line.name).foregroundColor(color(for: line.tag)).font(.system(size: size, weight: .semibold, design: .monospaced))
            + Text(verbatim: ": ").foregroundColor(TUIColor.dim)
            + ChatMarkup.text(line.text, size: size).foregroundColor(TUIColor.fg))
            .font(mono)
            .fixedSize(horizontal: false, vertical: true)
            .help(line.at.formatted(date: .abbreviated, time: .shortened))
    }

    /// A name's color: one of the theme's six bright terminal colors, picked by the person's tag.
    private func color(for tag: String) -> SwiftUI.Color {
        let n = Int(tag.prefix(4), radix: 16) ?? 0
        return SwiftUI.Color(nsColor: Theme.current.ansi[9 + n % 6])
    }

    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    /// Not signed in: what this is, and how to join in.
    private var guest: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("This is Studio's global chat: one room shared by everyone using Studio. Anyone can read it. To say something, sign in.")
                .font(.system(size: 12)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if account.signingIn {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Waiting for your browser…").font(.system(size: 12)).foregroundStyle(.secondary)
                    Button("Cancel") { account.cancelSignIn() }.controlSize(.small)
                }
            } else {
                Button("Sign In to Talk…") { account.signIn() }.controlSize(.small)
            }
            if let error = account.error {
                Text(error).font(.system(size: 11)).foregroundStyle(TUIColor.error).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(SwiftUI.Color(nsColor: Theme.chrome))
    }

    // "ada> _"
    private var prompt: some View {
        HStack(spacing: 6) {
            Text(verbatim: (chat.name.isEmpty ? "you" : chat.name) + ">").font(mono).foregroundStyle(TUIColor.success)
            TextField("", text: $draft, prompt: Text("say something").foregroundColor(TUIColor.dim.opacity(0.7)))
                .textFieldStyle(.plain).font(mono).foregroundStyle(TUIColor.fg)
                .focused($typing)
                .disabled(sending)
                .onSubmit(say)
                .onChange(of: draft) {
                    // one line, 280 characters: what the server takes
                    let one = draft.replacingOccurrences(of: "\n", with: " ")
                    let cut = String(one.prefix(GlobalChat.maxLength))
                    if cut != draft { draft = cut }
                    if notice != nil, !sending { notice = nil }
                }
            if draft.count > GlobalChat.maxLength - 40 {
                Text("\(GlobalChat.maxLength - draft.count)").font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(SwiftUI.Color(nsColor: Theme.chrome))
        .contentShape(Rectangle())
        .onTapGesture { typing = true }
    }

    private func say() {
        let text = draft.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, !sending else { return }
        sending = true
        notice = nil
        Task { @MainActor in
            let reason = await chat.send(text)
            sending = false
            if let reason { notice = reason } else { draft = "" }
            typing = true
        }
    }
}

/// The chat panel's left edge, draggable to resize it.
struct ChatEdge: View {
    @AppStorage(GlobalChat.widthKey) private var width: Double = 300
    @State private var start: Double?

    var body: some View {
        PaneDivider(vertical: true)
            .overlay(
                SwiftUI.Color.clear.frame(width: 7).contentShape(Rectangle())
                    .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { v in
                            let s0 = start ?? width
                            if start == nil { start = s0 }
                            width = min(max(s0 - v.translation.width, 220), 560)
                        }
                        .onEnded { _ in start = nil })
            )
            .zIndex(1)
    }
}
