import AppKit
import Combine
import Network
import SwiftUI

// Saving conversations to the Studio account, so they can be read on the account's other devices.
//
// Nothing is sent unless all of these hold: someone is signed in, the server says it keeps conversations,
// and the switch in Settings → Account is on (it is, until turned off). What is sent is the transcript of
// each Claude Code and Codex conversation Studio shows (its tabs, and the sidebar's sessions in open
// projects), as it grows: ConversationUpload.swift does the sending. Antigravity conversations (a database,
// not lines), sessions on workers and in cloud sandboxes (their transcripts aren't on this Mac) and
// subagents' side conversations are not sent.
//
// Agreeing to terms first is not asked for yet. When it is, this is where the question goes: the server
// already records agreements (GET and POST /v1/terms) and the uploader already stops on its
// 403 terms_required.

@MainActor
final class ConversationSync: ObservableObject {
    static let shared = ConversationSync()

    /// The switch in Settings → Account. On unless turned off.
    static let pref = "account.saveConversations"

    enum Server: Equatable {
        /// Not signed in, or the server hasn't been asked yet (or couldn't be reached).
        case unknown
        /// It keeps no conversations (or is from before it did).
        case unavailable
        case saves
    }

    @Published private(set) var server: Server = .unknown
    /// Why conversations aren't being saved right now, when that is a failure (not a choice).
    @Published private(set) var error: String?
    @Published private(set) var busy = false

    private var uploader: ConversationUploader?
    private var user: String?
    private var watches: Set<AnyCancellable> = []
    private let network = NWPathMonitor()
    private var lastOffer: [ConversationFile] = []

    private init() {}

    private var enabled: Bool { Pref.bool(Self.pref, default: true) }

    func start() {
        Account.shared.$user.map { $0?.id }.removeDuplicates().receive(on: DispatchQueue.main)
            .sink { [weak self] id in self?.accountChanged(id) }.store(in: &watches)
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

    // MARK: The account and the server

    private func accountChanged(_ id: String?) {
        user = id
        server = .unknown
        error = nil
        apply()
        guard id != nil else { return }
        Task { await refresh() }
    }

    private func networkIsBack() {
        if user != nil, server == .unknown { Task { await refresh() } }
        if let uploader {
            let files = lastOffer
            Task { await uploader.retry(); await uploader.offer(files) }
        }
    }

    /// Ask the server whether it keeps conversations.
    private func refresh() async {
        guard let asked = user else { return }
        do {
            let (status, json) = try await call("GET", "v1/terms")
            guard user == asked else { return }   // signed out, or in as someone else, meanwhile
            // anything else: a server from before this (404), or one with nowhere to keep them
            server = status == 200 && json["saving"] as? Bool == true ? .saves : .unavailable
            apply()
        } catch {
            // not reachable: asked again when the network is back
        }
    }

    // MARK: Sending

    /// Start or stop sending, to match who is signed in, what the server does and the switch.
    private func apply() {
        let want = user != nil && server == .saves && enabled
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

    /// The server refused everything: it keeps nothing any more, or wants an agreement Studio doesn't ask for yet.
    private func stopped(_ why: ConversationStop, for who: String) {
        guard user == who else { return }
        server = .unavailable
        apply()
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
        if sync.server == .saves {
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
