import AppKit
import Combine
import Network
import SwiftUI

// Saving conversations to the Studio account, so they can be read on the account's other devices.
//
// Nothing is sent unless all of these hold: someone is signed in, they have agreed to the current terms (the
// server keeps that, and refuses anything sent without it), the server says it keeps conversations, and the
// switch in Settings → Account is on. What is sent is the transcript of each Claude Code and Codex
// conversation Studio shows (its tabs, and the sidebar's sessions in open projects), as it grows:
// ConversationUpload.swift does the sending. Antigravity conversations (a database, not lines), sessions on
// workers and in cloud sandboxes (their transcripts aren't on this Mac) and subagents' side conversations
// are not sent.

@MainActor
final class ConversationSync: ObservableObject {
    static let shared = ConversationSync()

    /// The switch in Settings → Account. On unless turned off: agreeing to the terms is the consent.
    static let pref = "account.saveConversations"
    /// "user/version" for each time Studio has asked by itself, so it asks once.
    private static let askedKey = "account.termsAsked"

    enum Terms: Equatable {
        /// Not signed in, or the server hasn't been asked yet (or couldn't be reached).
        case unknown
        /// The server keeps no conversations: there is nothing to agree to.
        case unavailable
        case required(version: String, url: URL?)
        case accepted
    }

    @Published private(set) var terms: Terms = .unknown
    /// Why conversations aren't being saved right now, when that is a failure (not a choice).
    @Published private(set) var error: String?
    @Published private(set) var busy = false

    private var uploader: ConversationUploader?
    private var user: String?
    private var watches: Set<AnyCancellable> = []
    private let network = NWPathMonitor()
    private var lastOffer: [ConversationFile] = []
    private var asking = false
    private var windowWatch: AnyCancellable?

    private init() {}

    private var enabled: Bool { Pref.bool(Self.pref, default: true) }

    func start() {
        var first = true
        Account.shared.$user.map { $0?.id }.removeDuplicates().receive(on: DispatchQueue.main)
            .sink { [weak self] id in
                // the first value is who was already signed in when Studio opened
                self?.accountChanged(id, signedInNow: !first)
                first = false
            }.store(in: &watches)
        // the switch, from Settings or `defaults write`
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).receive(on: DispatchQueue.main)
            .map { _ in Pref.bool(Self.pref, default: true) }.removeDuplicates()
            .sink { [weak self] _ in self?.apply() }.store(in: &watches)
        // back online: ask the server what couldn't be asked, and send what couldn't be sent
        network.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in self?.networkIsBack() }
        }
        network.start(queue: .global(qos: .utility))
    }

    /// The conversations Studio shows, each time it has looked at their transcripts.
    func offer(_ files: [ConversationFile]) {
        lastOffer = files
        guard let uploader else { return }
        Task { await uploader.offer(files) }
    }

    // MARK: The account and the terms

    private func accountChanged(_ id: String?, signedInNow: Bool) {
        user = id
        terms = .unknown
        error = nil
        apply()
        guard id != nil else { return }
        Task { await refresh(ask: signedInNow) }
    }

    private func networkIsBack() {
        if user != nil, terms == .unknown { Task { await refresh(ask: false) } }
        if let uploader {
            let files = lastOffer
            Task { await uploader.retry(); await uploader.offer(files) }
        }
    }

    /// Ask the server whether this person has agreed to the terms. `ask`: they just signed in, so put the
    /// question to them now if they haven't; otherwise Studio asks by itself only once per version.
    func refresh(ask: Bool) async {
        guard let asked = user else { return }
        do {
            let (status, json) = try await call("GET", "v1/terms")
            guard user == asked else { return }   // signed out, or in as someone else, meanwhile
            guard status == 200, json["saving"] as? Bool == true, let version = json["version"] as? String else {
                terms = .unavailable   // a server from before this (404), or one with nowhere to keep them
                apply()
                return
            }
            if json["accepted"] as? Bool == true {
                terms = .accepted
            } else {
                terms = .required(version: version, url: (json["url"] as? String).flatMap { URL(string: $0) })
            }
            apply()
            if case .required = terms, enabled {
                let mark = asked + "/" + version
                var marks = UserDefaults.standard.stringArray(forKey: Self.askedKey) ?? []
                if ask || !marks.contains(mark) {
                    if !marks.contains(mark) { marks.append(mark); UserDefaults.standard.set(marks, forKey: Self.askedKey) }
                    self.ask()
                }
            }
        } catch {
            // not reachable: asked again when the network is back
        }
    }

    /// Put the question: save conversations to the account, under the terms? In Settings → Account it is
    /// the Review… button; Studio also asks once by itself after a sign-in.
    func ask() {
        guard case .required(let version, let url) = terms, !asking else { return }
        asking = true
        let alert = NSAlert()
        alert.messageText = "Save your conversations to your Studio account?"
        alert.informativeText = """
            Studio can keep a copy of the Claude Code and Codex conversations you open here in your account, \
            so you can read them on your other devices. They include everything in the conversation: your \
            prompts, the answers, the commands that ran and what they printed. They are sent to Studio's \
            server as they grow and stored encrypted, for your account only.

            You can turn this off, or delete what was saved, in Settings → Account.

            By choosing Agree you accept Studio's Terms.
            """
        alert.addButton(withTitle: "Agree")
        alert.addButton(withTitle: "Not Now")
        if url != nil { alert.addButton(withTitle: "Read the Terms") }
        let answered: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            self.asking = false
            switch response {
            case .alertFirstButtonReturn: Task { await self.agree(to: version) }
            case .alertThirdButtonReturn:
                if let url { NSWorkspace.shared.open(url) }
                self.ask()   // reading them is not an answer: the question stays
            default: break
            }
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            alert.beginSheetModal(for: window, completionHandler: answered)
        } else {
            // no window yet (Studio is still opening): ask on the first one, not over an empty screen
            windowWatch = NotificationCenter.default.publisher(for: NSWindow.didBecomeMainNotification).first()
                .receive(on: DispatchQueue.main).sink { [weak self] _ in
                    self?.asking = false
                    self?.ask()
                }
        }
    }

    private func agree(to version: String) async {
        busy = true
        defer { busy = false }
        do {
            let (status, json) = try await call("POST", "v1/terms", ["version": version])
            if status == 200, json["accepted"] as? Bool == true {
                terms = .accepted
                error = nil
                apply()
            } else if status == 409 {
                await refresh(ask: true)   // the terms changed while the question was open: ask about the new ones
            } else {
                error = (json["message"] as? String) ?? "The Studio server answered \(status)."
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    // MARK: Sending

    /// Start or stop sending, to match who is signed in, what they agreed to and the switch.
    private func apply() {
        let want = user != nil && terms == .accepted && enabled
        if !want {
            if let old = uploader { Task { await old.stop() } }
            uploader = nil
            return
        }
        guard uploader == nil, let user else { return }
        let state = URL(fileURLWithPath: StudioControl.supportDirPath).appendingPathComponent("conversations-\(StudioControl.bundleKey).json")
        uploader = ConversationUploader(
            server: Account.serverURL, user: user, device: Host.current().localizedName ?? "Mac", stateURL: state,
            token: { try await Account.shared.accessToken() },
            onStop: { why in Task { @MainActor in ConversationSync.shared.stopped(why, for: user) } },
            onError: { message in Task { @MainActor in ConversationSync.shared.error = message } })
        offer(lastOffer)
    }

    /// The server refused: the terms changed since they were agreed to, or it keeps nothing any more.
    private func stopped(_ why: ConversationStop, for who: String) {
        guard user == who else { return }
        uploader = nil
        terms = .unknown
        Task { await refresh(ask: false) }
    }

    /// Delete everything saved for this account on the server, and stop saving (the switch goes off).
    func deleteAll() async {
        busy = true
        defer { busy = false }
        // stop sending first, so nothing arrives after the delete
        let old = uploader
        UserDefaults.standard.set(false, forKey: Self.pref)
        apply()
        await old?.stop()
        do {
            let (status, json) = try await call("DELETE", "v1/conversations")
            guard (200..<300).contains(status) else {
                error = (json["message"] as? String) ?? "The Studio server answered \(status)."
                return
            }
            // what was remembered goes too, or turning the switch back on would carry on from where the
            // deleted copies ended
            await old?.forgetAll()
            let state = URL(fileURLWithPath: StudioControl.supportDirPath).appendingPathComponent("conversations-\(StudioControl.bundleKey).json")
            try? FileManager.default.removeItem(at: state)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func call(_ method: String, _ path: String, _ body: [String: String]? = nil) async throws -> (Int, [String: Any]) {
        var req = URLRequest(url: Account.serverURL.appendingPathComponent(path))
        req.httpMethod = method
        req.timeoutInterval = 30
        req.setValue("Bearer \(try await Account.shared.accessToken())", forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await URLSession.shared.data(for: req)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, json)
    }
}

// MARK: - Settings → Account

/// The rows about saved conversations, shown to someone signed in when the server keeps conversations.
struct ConversationSettings: View {
    @ObservedObject private var sync = ConversationSync.shared
    @AppStorage(ConversationSync.pref) private var enabled = true
    @State private var confirmingDelete = false

    private static let what = "Keeps a copy of the Claude Code and Codex conversations you open in Studio in your account, so you can read them on your other devices. Everything in a conversation is saved: prompts, answers, commands and their output."

    var body: some View {
        switch sync.terms {
        case .unknown, .unavailable:
            EmptyView()
        case .required:
            Group_(title: "Conversations")
            Row(title: "Save conversations", detail: Self.what + " Nothing is saved until you agree to the Terms.") {
                Button("Review…") { sync.ask() }.disabled(sync.busy)
            }
            failure
        case .accepted:
            Group_(title: "Conversations")
            ToggleRow(title: "Save conversations", detail: Self.what, isOn: $enabled) {
                Button("Delete Saved Conversations…") { confirmingDelete = true }.disabled(sync.busy)
            }
            .confirmationDialog("Delete every conversation saved in your account?", isPresented: $confirmingDelete) {
                Button("Delete", role: .destructive) { Task { await sync.deleteAll() } }
            } message: {
                Text("The copies on Studio's server are deleted and saving is turned off. The conversations on this Mac are not touched.")
            }
            failure
        }
    }

    @ViewBuilder private var failure: some View {
        if let error = sync.error {
            Text("Not saving right now: \(error)").font(.system(size: 12)).foregroundStyle(TUIColor.error)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled).padding(.top, 10)
        }
    }
}
