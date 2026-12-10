import AppKit
import SwiftUI

// ⌘I: send a session to the cloud.
//
// The session's repository (uncommitted work included) and its conversation move to a sandbox in the user's
// own provider account, Claude resumes there, and the tab becomes a terminal on it. While that happens the
// session's pane shows the steps, one after another.
//
// The app does this itself, against Studio's server (CloudClient.swift has the calls and the sync). The
// terminal that ends up in the tab is studio-attach --cloud, the same helper worker tabs use.

@MainActor
final class CloudHandoff: ObservableObject {
    enum StepState { case waiting, running, done, failed }
    struct Step: Identifiable {
        let id: String
        let title: String
        var state: StepState = .waiting
        /// What is happening inside the step right now ("Sending a snapshot: 12.4 MiB · 30 MiB/s").
        var detail = ""
    }

    @Published private(set) var steps: [Step] = [
        Step(id: "sandbox", title: "Start a sandbox"),
        Step(id: "sync", title: "Sync the repository"),
        Step(id: "conversation", title: "Move the conversation"),
        Step(id: "connect", title: "Connect"),
    ]
    typealias Server = CloudMCPServer
    /// Set while the panel asks which MCP servers to take along; nil once the sending has begun.
    @Published var servers: [Server]?
    private var decision: CheckedContinuation<[String]?, Never>?

    /// Something to settle before anything is sent: nobody is signed in (the browser is open for it), or the
    /// account has no sandbox provider yet.
    enum Blocker { case signingIn, noProvider }
    @Published private(set) var blocker: Blocker?

    /// Why it stopped, when it did.
    @Published private(set) var error: String?
    /// The error is that nobody is signed in: the panel offers Settings → Account.
    @Published private(set) var needsSignIn = false
    private var work: Task<CloudAPI.Sandbox, Error>?
    private var cancelled = false

    private func set(_ id: String, _ state: StepState, detail: String? = nil) {
        guard let i = steps.firstIndex(where: { $0.id == id }) else { return }
        withAnimation(.easeOut(duration: 0.25)) {
            steps[i].state = state
            if let detail { steps[i].detail = detail }
        }
    }

    /// A step has begun: the ones before it are done.
    private func begin(_ id: String, detail: String) {
        guard let i = steps.firstIndex(where: { $0.id == id }) else { return }
        for j in steps.indices where j < i && steps[j].state != .done { set(steps[j].id, .done, detail: "") }
        set(id, .running, detail: detail)
    }

    private func fail(_ message: String) {
        let at = steps.first { $0.state == .running }?.id ?? steps.first { $0.state == .waiting }?.id ?? "sandbox"
        set(at, .failed)
        withAnimation(.easeOut(duration: 0.25)) { error = message }
    }

    func cancel() {
        cancelled = true
        work?.cancel()
        decide(nil)
    }

    /// The user's answer to the MCP question: the names to take, or nil to call the whole thing off.
    func decide(_ names: [String]?) {
        decision?.resume(returning: names)
        decision = nil
    }

    /// Makes sure there is an account to send to and somewhere to run: signs in if nobody is (the browser
    /// opens, and this waits for it), and stops with a pointer to the dashboard when no sandbox provider is
    /// connected. False means the panel is showing what to do, or the user cancelled.
    func ready() async -> Bool {
        let account = Account.shared
        if account.user == nil {
            withAnimation(.easeOut(duration: 0.2)) { blocker = .signingIn }
            account.signIn()
            while account.user == nil && account.signingIn && !cancelled { try? await Task.sleep(for: .milliseconds(250)) }
            if cancelled { account.cancelSignIn(); return false }
            guard account.user != nil else {
                withAnimation(.easeOut(duration: 0.2)) { blocker = nil }
                needsSignIn = true
                fail(account.error ?? "Sign-in didn't finish, so the session stayed here.")
                return false
            }
        }
        // an answer of "none" stops here; no answer (offline) goes on, and the handoff says what is wrong
        if let providers = await account.connectedProviders(), providers.isEmpty {
            withAnimation(.easeOut(duration: 0.2)) { blocker = .noProvider }
            return false
        }
        withAnimation(.easeOut(duration: 0.2)) { blocker = nil }
        return !cancelled
    }

    /// Asks which MCP servers go along, when there are any to ask about. Returns the chosen ones, an empty
    /// list for none, or nil when the user cancelled.
    func chooseServers(cwd: String) async -> [Server]? {
        // no list (offline, say) is no question: sending goes on and says what is wrong
        let found = (try? await CloudMCP.choices(cwd: cwd)) ?? []
        guard !cancelled else { return nil }
        guard !found.isEmpty else { return [] }
        withAnimation(.easeOut(duration: 0.2)) { servers = found }
        let names = await withCheckedContinuation { decision = $0 }
        withAnimation(.easeOut(duration: 0.2)) { servers = nil }
        guard let names else { return nil }
        return (servers ?? found).filter { names.contains($0.name) }
    }

    /// Sends a session: a sandbox (the one this repository went to last time, or a new one), the repository,
    /// then the conversation, which Claude resumes there. Returns the sandbox once Claude is running in it,
    /// or nil (and `error` says why, unless it was cancelled).
    func run(sessionId: String, cwd: String, mcp: [Server]) async -> CloudAPI.Sandbox? {
        begin("sandbox", detail: "")
        let step: @Sendable (String, String) -> Void = { id, text in Task { @MainActor [weak self] in self?.begin(id, detail: text) } }
        let detail: @Sendable (String) -> Void = { text in
            Task { @MainActor [weak self] in
                guard let self, let running = self.steps.first(where: { $0.state == .running }) else { return }
                self.set(running.id, .running, detail: text)
            }
        }
        let task = Task.detached { () throws -> CloudAPI.Sandbox in
            let repo = try CloudRepo.at(cwd)
            let transcript = try await CloudConversation.transcript(of: sessionId)

            // this Mac's chosen servers join the account, so the sandbox can be given them by name
            try await CloudMCP.upload(mcp)
            let names = mcp.map(\.name)
            var sandbox: CloudAPI.Sandbox?
            if let linked = repo.linkedSandbox { sandbox = try await CloudAPI.sandbox(linked) }   // nil when deleted since
            if let existing = sandbox {
                // an existing sandbox takes them the next time it starts
                _ = try? await CloudAPI.call("PUT", "v1/boxes/\(existing.id)/mcp", ["mcp": names])
            } else {
                detail("Creating a sandbox…")
                let suffix = String(UUID().uuidString.prefix(6)).lowercased()
                let name = String("\(repo.name)-\(suffix)".lowercased().replacingOccurrences(of: "[^a-z0-9-]", with: "-", options: .regularExpression).prefix(60))
                sandbox = CloudAPI.Sandbox(try await CloudAPI.call("POST", "v1/boxes", ["name": name, "mcp": names]))
            }
            guard var s = sandbox else { throw CloudError("The server didn't return the new sandbox.") }
            s = try await CloudAPI.waitRunning(s, say: detail)
            try Task.checkCancellation()

            let conn = try await CloudConn(sandbox: s.id)
            do {
                try await conn.waitAgent()
                step("sync", "")
                let sent = try await CloudSync.push(repo, over: conn, say: detail)
                repo.link(to: s.id)
                try Task.checkCancellation()

                step("conversation", "")
                // the session's folder, as it is called in the sandbox
                let inside = cwd.hasPrefix(repo.root + "/") ? String(cwd.dropFirst(repo.root.count)) : ""
                let tar = try CloudConversation.tar(session: sessionId, transcript: transcript, localRoot: repo.root, sandboxRoot: sent.dest)
                let received = try await conn.exec(["sandboxd", "handoff-receive", "--session", sessionId, "--cwd", sent.dest + inside], data: tar)
                guard received.code == 0 else { throw CloudError("The handoff failed: \(received.text)") }
            } catch {
                await conn.close()
                throw error
            }
            await conn.close()
            // the saved copy of the conversation (Settings → Account) is marked as in this sandbox, so the
            // dashboard lists it as Cloud; one that isn't saved (saving off, not sent yet) is a 404, left at that
            _ = try? await CloudAPI.call("PUT", "v1/conversations/claude/\(sessionId)/sandbox", ["sandbox": s.id])
            return s
        }
        work = task
        let result = await task.result
        work = nil
        if cancelled { return nil }
        switch result {
        case .success(let sandbox):
            begin("connect", detail: sandbox.name)
            return sandbox
        case .failure(let e):
            fail(e.localizedDescription)
            return nil
        }
    }

    func connected() { set("connect", .done, detail: "") }
}

/// The panel over a session while it moves to the cloud: a bar that fills, and the steps ticking off.
struct CloudHandoffView: View {
    @ObservedObject var handoff: CloudHandoff
    let onClose: () -> Void
    @ObservedObject private var theme = ThemeChanges.shared

    private var progress: Double {
        let done = handoff.steps.filter { $0.state == .done }.count
        let running = handoff.steps.contains { $0.state == .running } ? 0.5 : 0
        return (Double(done) + running) / Double(handoff.steps.count)
    }

    var body: some View {
        ZStack(alignment: .top) {
            SwiftUI.Color(nsColor: Theme.background).opacity(0.94)
            // the loading indicator across the top of the pane
            GeometryReader { geo in
                Rectangle()
                    .fill(SwiftUI.Color(nsColor: handoff.error == nil ? Theme.accent : Theme.current.ansi[9]))
                    .frame(width: geo.size.width * progress, height: 2)
                    .animation(.easeInOut(duration: 0.5), value: progress)
            }
            .frame(height: 2)

            if let blocker = handoff.blocker {
                BlockerPanel(blocker: blocker, onCancel: { handoff.cancel(); onClose() })
            } else if handoff.servers != nil {
                ServerChoice(handoff: handoff, onClose: onClose)
            } else {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "cloud").font(.system(size: 15, weight: .medium))
                    Text(handoff.error == nil ? "Sending this session to the cloud" : "The session stayed here")
                        .font(.system(size: 15, weight: .semibold))
                }
                .padding(.bottom, 14)

                ForEach(handoff.steps) { step in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        StepMark(state: step.state).frame(width: 16, height: 16).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3 }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(step.title)
                                .font(.system(size: 13, weight: step.state == .running ? .semibold : .regular))
                                .foregroundStyle(step.state == .waiting ? .secondary : .primary)
                            if !step.detail.isEmpty && step.state == .running {
                                Text(step.detail).font(.system(size: 11.5)).foregroundStyle(.secondary)
                                    .lineLimit(2).transition(.opacity)
                            }
                        }
                    }
                    .padding(.vertical, 5)
                    .transition(.opacity)
                }

                if let error = handoff.error {
                    Text(error).font(.system(size: 12)).foregroundStyle(TUIColor.error)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        .padding(.top, 12)
                    HStack(spacing: 8) {
                        if handoff.needsSignIn {
                            Button("Open Account Settings") {
                                SettingsNav.pending = "account"
                                NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
                                NotificationCenter.default.post(name: SettingsNav.show, object: "account")
                                onClose()
                            }
                        }
                        Button("Close") { onClose() }.keyboardShortcut(.cancelAction)
                    }
                    .padding(.top, 12)
                } else {
                    Button("Cancel") { handoff.cancel(); onClose() }
                        .buttonStyle(.link).font(.system(size: 12)).padding(.top, 14)
                }
            }
            .padding(22)
            .frame(width: 360, alignment: .leading)
            .background(SwiftUI.Color(nsColor: Theme.chrome))
            .overlay(Rectangle().stroke(SwiftUI.Color(nsColor: Theme.border)))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .foregroundStyle(SwiftUI.Color(nsColor: Theme.foreground))
    }
}

/// What stands between ⌘I and sending: signing in (in the browser, now open), or connecting a provider.
private struct BlockerPanel: View {
    let blocker: CloudHandoff.Blocker
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: blocker == .signingIn ? "person.crop.circle" : "shippingbox").font(.system(size: 15, weight: .medium))
                Text(blocker == .signingIn ? "Sign in to Studio" : "Connect a sandbox provider").font(.system(size: 15, weight: .semibold))
            }
            Text(blocker == .signingIn
                 ? "Sending a session to the cloud needs your Studio account. Your browser has opened: finish signing in there and this carries on by itself."
                 : "A sandbox runs in your own provider account (E2B, Daytona or Boat), and none is connected yet. Add a provider's API key in the dashboard, then press ⌘I again.")
                .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
            HStack(spacing: 8) {
                if blocker == .signingIn {
                    ProgressView().controlSize(.small)
                    Text("Waiting for your browser…").font(.system(size: 12)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Open Page Again") { Account.shared.signIn() }
                    Button("Cancel") { onCancel() }.keyboardShortcut(.cancelAction)
                } else {
                    Spacer()
                    Button("Close") { onCancel() }.keyboardShortcut(.cancelAction)
                    Button("Open Provider Settings") {
                        NSWorkspace.shared.open(URL(string: Account.dashboardURL.absoluteString + "/#settings/providers")!)
                        onCancel()
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(.top, 16)
        }
        .padding(22)
        .frame(width: 420, alignment: .leading)
        .background(SwiftUI.Color(nsColor: Theme.chrome))
        .overlay(Rectangle().stroke(SwiftUI.Color(nsColor: Theme.border)))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Before the session goes: which MCP servers Claude should have in the sandbox. The ones that can go are
/// ticked; the ones that are programs on this Mac are listed, greyed, with why they stay.
private struct ServerChoice: View {
    @ObservedObject var handoff: CloudHandoff
    let onClose: () -> Void

    var body: some View {
        let servers = handoff.servers ?? []
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "cloud").font(.system(size: 15, weight: .medium))
                Text("Send this session to the cloud").font(.system(size: 15, weight: .semibold))
            }
            Text("MCP servers to give Claude in the sandbox. The ones from this Mac are added to your Studio account.")
                .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6).padding(.bottom, 10)

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(servers) { server in
                        Toggle(isOn: Binding(
                            get: { handoff.servers?.first { $0.id == server.id }?.chosen ?? false },
                            set: { on in if let i = handoff.servers?.firstIndex(where: { $0.id == server.id }) { handoff.servers?[i].chosen = on } })) {
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 6) {
                                    Text(server.name).font(.system(size: 13, design: .monospaced))
                                    Text(server.onMac ? "this Mac" : "account").font(.system(size: 10.5)).foregroundStyle(.secondary)
                                }
                                Text(server.pushable ? server.summary : "Stays here: \(server.reason)")
                                    .font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                        }
                        .toggleStyle(.checkbox)
                        .disabled(!server.pushable)
                        .padding(.vertical, 4)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 260)

            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { handoff.cancel(); onClose() }.keyboardShortcut(.cancelAction)
                Button("Send to Cloud") { handoff.decide(servers.filter { $0.chosen && $0.pushable }.map(\.name)) }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 14)
        }
        .padding(22)
        .frame(width: 420, alignment: .leading)
        .background(SwiftUI.Color(nsColor: Theme.chrome))
        .overlay(Rectangle().stroke(SwiftUI.Color(nsColor: Theme.border)))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A step's mark: an empty ring while it waits, a spinner while it runs, a tick that draws itself when done.
private struct StepMark: View {
    let state: CloudHandoff.StepState
    @State private var drawn: CGFloat = 0

    var body: some View {
        switch state {
        case .waiting:
            Circle().stroke(SwiftUI.Color.secondary.opacity(0.5), lineWidth: 1.2).padding(2)
        case .running:
            ProgressView().controlSize(.small).scaleEffect(0.7)
        case .done:
            ZStack {
                Circle().fill(TUIColor.success.opacity(0.18))
                Path { p in
                    p.move(to: CGPoint(x: 4.6, y: 8.4)); p.addLine(to: CGPoint(x: 7.1, y: 10.8)); p.addLine(to: CGPoint(x: 11.4, y: 5.6))
                }
                .trim(from: 0, to: drawn)
                .stroke(TUIColor.success, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
            }
            .onAppear { withAnimation(.easeOut(duration: 0.3)) { drawn = 1 } }
        case .failed:
            Image(systemName: "xmark.circle.fill").font(.system(size: 14)).foregroundStyle(TUIColor.error)
        }
    }
}

extension ProjectModel {
    /// ⌘I: move the selected Claude session to a cloud sandbox, and put a terminal on it in its place.
    func sendToCloud(_ t: TerminalSession? = nil) {
        guard let t = t ?? selectedTerminal, t.isClaude else { showToast("Select a Claude session to send to the cloud"); return }
        guard let sessionId = t.sessionId else { showToast("Send a message first: there's no conversation to move yet"); return }
        guard t.cloud == nil else { return }
        let handoff = CloudHandoff()
        t.cloud = handoff
        Task { @MainActor in
            // signed in, and a provider to run on? (signs in here if not; a missing provider is explained and stays up)
            guard await handoff.ready() else {
                if handoff.blocker == nil && handoff.error == nil { t.cloud = nil }
                return
            }
            // then the one question: which MCP servers go along (skipped when there are none to offer)
            guard let mcp = await handoff.chooseServers(cwd: t.cwd) else { t.cloud = nil; return }
            guard let sandbox = await handoff.run(sessionId: sessionId, cwd: t.cwd, mcp: mcp) else {
                if handoff.error == nil { t.cloud = nil }   // cancelled: nothing to show
                return
            }
            // The conversation lives in the sandbox now. A terminal on it takes this tab's place.
            // It shows in the sidebar under this folder from now on, tab or no tab.
            CloudSessions.shared.note(sandbox.id, folder: t.cwd)
            let cloud = store.newCloudTab(sandbox: sandbox.id, name: sandbox.name, cwd: t.cwd)
            place(cloud, beside: group(containing: t.id) ?? activeGroup, zone: .center)
            Task { await CloudSessions.shared.refresh() }
            handoff.connected()
            try? await Task.sleep(for: .milliseconds(700))   // let the last tick be seen
            t.cloud = nil
            endSession(t)
            select(cloud)
            focusTerminal()
        }
    }
}
