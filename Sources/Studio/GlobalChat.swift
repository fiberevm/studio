import AppKit
import Combine
import SwiftUI
import UserNotifications

// The global chat: one room that everyone using Studio is in, split into a few channels the server names
// (#general, #help…). It is a kind of tab (+ → Global Chat, ⌃⌘G), any number can be open, and each shows
// one channel. Anyone can read it; saying something needs a Studio account. A message is one line of plain text:
// *bold* and _underline_ are drawn, nothing else is (no links, no images). studio-server's internal/chat is
// the other end, and has every line read by a moderator before the room sees it.
//
// Studio is connected to the room only while a chat tab is open in some window.
//
// What you haven't read: a channel is read up to its newest line while a chat tab shows it in the window in
// front. Lines others said since then are unread: a red dot on every chat tab and beside the channel's name,
// and, while Studio isn't the app in front, a notification (Settings → Appearance → Chat notifications).
// How far each channel was read is kept across launches.

@MainActor
final class GlobalChat: ObservableObject {
    static let shared = GlobalChat()

    /// Set once Studio has opened a chat tab by itself, the first time it ran with the chat in it.
    static let introducedKey = "chat.introduced"
    /// Settings → Appearance → Chat notifications: "" (every line), "mentions" (lines that name you) or "off".
    static let notifyKey = "chat.notify"
    /// Channel → the id of the newest line read in it.
    static let readKey = "chat.read"
    static let maxLength = 280
    static let general = "general"

    struct Channel: Identifiable, Equatable {
        let id: String
        let topic: String
    }

    struct Line: Identifiable, Equatable {
        let id: Int64
        let channel: String
        let name: String
        /// Tells two people with the same name apart: it picks the name's color.
        let tag: String
        let text: String
        let at: Date
    }

    enum Status { case connecting, connected, offline }

    /// Every channel's lines, oldest first.
    @Published private(set) var lines: [Line] = []
    /// A server from before channels has only #general.
    @Published private(set) var channels: [Channel] = [Channel(id: general, topic: "")]
    /// Channel → how many lines others said there that you haven't seen.
    @Published private(set) var unread: [String: Int] = [:]
    @Published private(set) var status: Status = .connecting
    /// Everyone with the chat open, and how many of them are signed in.
    @Published private(set) var online = 0
    @Published private(set) var members = 0
    /// The name the server has us talk under; empty for a guest.
    @Published private(set) var name = ""
    /// Our tag (see Line.tag), so our own lines are never unread; empty for a guest.
    private var tag = ""

    var totalUnread: Int { unread.values.reduce(0, +) }

    func lines(in channel: String) -> [Line] { lines.filter { $0.channel == channel } }
    func channel(_ id: String) -> Channel? { channels.first { $0.id == id } }

    /// Chat tab → the channel it shows, for each one on screen in the window in front.
    private var looking: [UUID: String] = [:]
    private var read: [String: Int64] = UserDefaults.standard.dictionary(forKey: readKey)?
        .compactMapValues { ($0 as? NSNumber)?.int64Value } ?? [:]
    /// Notification ids delivered for each channel, taken back once the channel is read.
    private var notified: [String: [String]] = [:]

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

    // MARK: Tabs

    /// A chat tab opened: the first one connects.
    func tabOpened() {
        viewers += 1
        if viewers == 1 { start() }
    }

    /// A chat tab closed: the last one disconnects.
    func tabClosed() {
        viewers = max(viewers - 1, 0)
        if viewers == 0 { stop() }
    }

    /// A chat tab is on screen in the window in front showing `channel`, or (nil) no longer is.
    func looking(_ tab: UUID, at channel: String?) {
        looking[tab] = channel
        if let channel { markRead(channel) }
    }

    /// Says a line in a channel. Returns nil once the room has it, or why it wasn't sent.
    func send(_ text: String, in channel: String) async -> String? {
        guard let socket, status == .connected else { return "Not connected to the chat." }
        let ref = nextRef
        nextRef += 1
        guard let data = try? JSONSerialization.data(withJSONObject: ["type": "say", "ref": ref, "channel": channel, "text": text]),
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
        c.queryItems = [URLQueryItem(name: "channels", value: "1")]   // every channel's lines, not only #general's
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
                tag = frame["tag"] as? String ?? ""
                count(frame)
                let list = (frame["channels"] as? [[String: Any]] ?? []).compactMap { c -> Channel? in
                    guard let id = c["id"] as? String else { return nil }
                    return Channel(id: id, topic: c["topic"] as? String ?? "")
                }
                channels = list.isEmpty ? [Channel(id: Self.general, topic: "")] : list
                lines = (frame["messages"] as? [[String: Any]] ?? []).compactMap(Self.line)
                countUnread()
            case "msg":
                guard let l = Self.line(frame), !lines.contains(where: { $0.id == l.id }) else { break }
                lines.append(l)
                if lines.count > 2000 { lines.removeFirst(lines.count - 2000) }
                arrived(l)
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

    // MARK: Unread

    private func mine(_ l: Line) -> Bool { !tag.isEmpty && l.tag == tag }

    /// Everything in `channel` so far has been seen.
    private func markRead(_ channel: String) {
        if let last = lines.last(where: { $0.channel == channel })?.id, last > read[channel] ?? 0 {
            read[channel] = last
            UserDefaults.standard.set(read.mapValues { NSNumber(value: $0) }, forKey: Self.readKey)
        }
        if unread[channel] != nil { unread[channel] = nil }
        // what a notification said about this channel has now been seen here
        if let ids = notified.removeValue(forKey: channel), SessionStore.canNotify {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
        }
    }

    /// On joining: lines others said past where each channel was read. A channel never read before (the
    /// first time Studio joins, or a channel that is new) starts read up to now, not with its whole history.
    private func countUnread() {
        var counts: [String: Int] = [:]
        for c in channels {
            guard let mark = read[c.id] else {
                read[c.id] = lines.last(where: { $0.channel == c.id })?.id ?? 0
                UserDefaults.standard.set(read.mapValues { NSNumber(value: $0) }, forKey: Self.readKey)
                continue
            }
            let n = lines.filter { $0.channel == c.id && $0.id > mark && !mine($0) }.count
            if n > 0 { counts[c.id] = n }
        }
        unread = counts
        for c in Set(looking.values) { markRead(c) }
    }

    /// A line arrived while connected.
    private func arrived(_ l: Line) {
        if mine(l) || looking.values.contains(l.channel) { markRead(l.channel); return }
        unread[l.channel, default: 0] += 1
        notify(l)
    }

    /// A line that names you: "@ada" or "ada" as a word.
    func mentions(_ l: Line) -> Bool {
        guard !name.isEmpty, !mine(l) else { return false }
        return l.text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains { $0 == Substring(name) }
    }

    /// Only while you're in another app: inside Studio the tab's red dot already says it.
    private func notify(_ l: Line) {
        guard SessionStore.canNotify, !NSApp.isActive else { return }
        switch UserDefaults.standard.string(forKey: Self.notifyKey) ?? "" {
        case "off": return
        case "mentions": if !mentions(l) { return }
        default: break
        }
        let content = UNMutableNotificationContent()
        content.title = "\(l.name) in #\(l.channel)"
        content.body = ChatMarkup.runs(l.text).map(\.text).joined()
        content.sound = .default
        content.threadIdentifier = "chat." + l.channel
        content.userInfo = ["chat": l.channel]
        let id = "chat.\(l.id)"
        notified[l.channel, default: []].append(id)
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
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
        return Line(id: id, channel: m["channel"] as? String ?? general, name: name, tag: m["tag"] as? String ?? "", text: text,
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

// MARK: - The tab

/// A chat tab's pane. Drawn like a terminal: the theme's background, monospaced, one line per message.
struct ChatPane: View {
    let tab: TerminalSession
    @ObservedObject private var chat = GlobalChat.shared
    @ObservedObject private var account = Account.shared
    @ObservedObject private var theme = ThemeChanges.shared
    @EnvironmentObject var model: ProjectModel
    @State private var draft = ""
    @State private var notice: String?
    @State private var sending = false
    @FocusState private var typing: Bool
    /// Whether this tab's window is the one in front (and Studio the app in front).
    @Environment(\.controlActiveState) private var windowState

    private var size: CGFloat { model.store.fontSize }
    private var mono: Font { .system(size: size, design: .monospaced) }
    private var channel: String { tab.chatChannel }

    var body: some View {
        let lines = chat.lines(in: channel)
        VStack(spacing: 0) {
            channelBar
            Hairline()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        system("this is the global chat: everyone using Studio is in this room")
                        if let topic = chat.channel(channel)?.topic, !topic.isEmpty {
                            system("#\(channel): \(topic)")
                        }
                        system("one line per message. *bold* and _underline_ work; links don't")
                        ForEach(Array(lines.enumerated()), id: \.element.id) { i, line in
                            if i == 0 || !Calendar.current.isDate(line.at, inSameDayAs: lines[i - 1].at) {
                                DayDivider(day: line.at, size: size)
                            }
                            row(line).id(line.id)
                        }
                        SwiftUI.Color.clear.frame(height: 1).id("end")
                    }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                }
                .defaultScrollAnchor(.bottom)
                .onChange(of: lines.last?.id) { proxy.scrollTo("end", anchor: .bottom) }
                .onChange(of: channel) { proxy.scrollTo("end", anchor: .bottom) }
            }
            if let notice {
                Text(verbatim: "! " + notice).font(mono).foregroundStyle(TUIColor.error)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12).padding(.bottom, 6)
            }
            Hairline()
            if account.user == nil { guest } else { prompt }
        }
        .background(SwiftUI.Color(nsColor: Theme.background))
        .onAppear { focus(); look() }
        .onDisappear { chat.looking(tab.id, at: nil) }
        .onChange(of: windowState) { look() }
        .onChange(of: channel) { look(); focus() }
        .onChange(of: model.selectedTerminal?.id) { focus() }
    }

    /// Tells the room what is on screen: this tab only exists while it is the one selected in its pane, so it
    /// is being looked at whenever its window is the key window of the app in front.
    private func look() {
        chat.looking(tab.id, at: windowState == .key ? channel : nil)
    }

    /// The channels across the top: the one this tab shows, and a red dot on any with lines you haven't seen.
    private var channelBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                ForEach(chat.channels) { c in
                    ChannelButton(channel: c, selected: c.id == channel, unread: chat.unread[c.id] ?? 0) {
                        model.show(c.id, in: tab)
                    }
                }
            }
            .padding(.horizontal, 8)
        }
        .frame(height: 28)
        .background(SwiftUI.Color(nsColor: Theme.chrome))
    }

    /// The cursor goes to the input when this tab is the one in front.
    private func focus() {
        guard model.selectedTerminal === tab, account.user != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { typing = true }
    }

    private func system(_ text: String) -> some View {
        (Text(verbatim: "*** ").foregroundColor(TUIColor.dim) + ChatMarkup.text(text, size: size).foregroundColor(TUIColor.dim))
            .font(mono)
            .fixedSize(horizontal: false, vertical: true)
    }

    // "14:02 ada: the message"; a line that names you is marked down its left edge
    private func row(_ line: GlobalChat.Line) -> some View {
        (Text(verbatim: Self.clock.string(from: line.at) + " ").foregroundColor(TUIColor.dim)
            + Text(verbatim: line.name).foregroundColor(color(for: line.tag)).font(.system(size: size, weight: .semibold, design: .monospaced))
            + Text(verbatim: ": ").foregroundColor(TUIColor.dim)
            + ChatMarkup.text(line.text, size: size).foregroundColor(TUIColor.fg))
            .font(mono)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 6)
            .overlay(alignment: .leading) {
                if chat.mentions(line) { SwiftUI.Color(nsColor: Theme.accent).frame(width: 2) }
            }
            .padding(.leading, -6)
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
        .padding(12)
        .background(SwiftUI.Color(nsColor: Theme.chrome))
    }

    // "ada> _"
    private var prompt: some View {
        HStack(spacing: 6) {
            Text(verbatim: (chat.name.isEmpty ? "you" : chat.name) + ">").font(mono).foregroundStyle(TUIColor.success)
            TextField("", text: $draft, prompt: Text("say something in #\(channel)").foregroundColor(TUIColor.dim.opacity(0.7)))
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
        .padding(.horizontal, 12)
        .frame(height: 32)
        .contentShape(Rectangle())
        .onTapGesture { typing = true }
    }

    private func say() {
        let text = draft.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, !sending else { return }
        sending = true
        notice = nil
        Task { @MainActor in
            let reason = await chat.send(text, in: channel)
            sending = false
            if let reason { notice = reason } else { draft = "" }
            typing = true
        }
    }
}

/// One channel in a chat tab's channel bar.
private struct ChannelButton: View {
    let channel: GlobalChat.Channel
    let selected: Bool
    let unread: Int
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(verbatim: "#" + channel.id)
                    .font(.system(size: 11.5, weight: selected || unread > 0 ? .semibold : .regular))
                    .foregroundStyle(selected ? .primary : unread > 0 ? .primary : .secondary)
                if unread > 0 && !selected {
                    Circle().fill(NeedsYouDot.red).frame(width: 6, height: 6)
                }
            }
            .padding(.horizontal, 8).frame(height: 22)
            .background(RoundedRectangle(cornerRadius: 5).fill(
                selected ? SwiftUI.Color.primary.opacity(0.1) : hovering ? SwiftUI.Color.primary.opacity(0.05) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(channel.topic.isEmpty ? "#" + channel.id
              : unread > 0 ? "\(channel.topic)\n\(unread) new" : channel.topic)
    }
}

/// Where one day's lines start: "── Today ──", "── Yesterday ──", "── Monday ──", "── Tue, Nov 24 ──".
private struct DayDivider: View {
    let day: Date
    let size: CGFloat

    var body: some View {
        HStack(spacing: 8) {
            Rectangle().fill(TUIColor.dim.opacity(0.35)).frame(height: 1)
            Text(verbatim: Self.label(day)).font(.system(size: size - 1, design: .monospaced)).foregroundStyle(TUIColor.dim)
                .fixedSize()
            Rectangle().fill(TUIColor.dim.opacity(0.35)).frame(height: 1)
        }
        .padding(.vertical, 6)
    }

    static func label(_ d: Date, now: Date = Date()) -> String {
        let cal = Calendar.current
        if cal.isDate(d, inSameDayAs: now) { return "Today" }
        if let y = cal.date(byAdding: .day, value: -1, to: now), cal.isDate(d, inSameDayAs: y) { return "Yesterday" }
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: d), to: cal.startOfDay(for: now)).day ?? 99
        if days < 7 { return d.formatted(.dateTime.weekday(.wide)) }
        if cal.isDate(d, equalTo: now, toGranularity: .year) { return d.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()) }
        return d.formatted(.dateTime.month(.abbreviated).day().year())
    }
}

/// A chat tab's icon: the bubbles, with a red dot while there are lines you haven't seen in any channel.
struct ChatTabIcon: View {
    @ObservedObject private var chat = GlobalChat.shared

    var body: some View {
        Image(systemName: "bubble.left.and.bubble.right").font(.system(size: 10)).foregroundStyle(.secondary).frame(width: 12)
            .overlay(alignment: .topTrailing) {
                if chat.totalUnread > 0 {
                    Circle().fill(NeedsYouDot.red).frame(width: 7, height: 7)
                        .overlay(Circle().stroke(SwiftUI.Color(nsColor: Theme.chrome), lineWidth: 1.5))
                        .offset(x: 3, y: -3)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .animation(.easeOut(duration: 0.15), value: chat.totalUnread > 0)
            .help(chat.totalUnread > 0 ? "\(chat.totalUnread) new in " + chat.unread.keys.sorted().map { "#" + $0 }.joined(separator: ", ") : "")
    }
}

/// A chat tab's part of the status bar: whether Studio is in the room, and how many people are.
struct ChatStatus: View {
    @ObservedObject private var chat = GlobalChat.shared

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(chat.status == .connected ? TUIColor.success : TUIColor.dim).frame(width: 6, height: 6)
            Text(text).font(.system(size: 11)).monospacedDigit().lineLimit(1)
        }
        .foregroundStyle(.secondary)
        .help(chat.status == .connected
              ? "\(chat.online) with the chat open: \(chat.members) signed in, \(chat.online - chat.members) not"
              : "The global chat of everyone using Studio")
    }

    private var text: String {
        switch chat.status {
        case .connected: return "\(chat.online) online"
        case .connecting: return "connecting…"
        case .offline: return "offline, retrying…"
        }
    }
}
