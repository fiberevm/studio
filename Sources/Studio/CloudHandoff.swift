import AppKit
import SwiftUI

// ⌘I: send a session to the cloud.
//
// The session's repository (uncommitted work included) and its conversation move to a sandbox in the user's
// own provider account, Claude resumes there, and the tab becomes a terminal on it. While that happens the
// session's pane shows the steps, one after another.
//
// The work is done by `studio-cloud handoff` (studio-server's command-line client), which signs in through
// this app (StudioControl's cloud_token) and reports each step as a line of JSON.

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
    /// Why it stopped, when it did.
    @Published private(set) var error: String?
    /// The error is that nobody is signed in: the panel offers Settings → Account.
    @Published private(set) var needsSignIn = false
    private var process: Process?
    private var cancelled = false

    /// Where `studio-cloud` is: next to the app's own binaries once it is bundled, else where `go install`
    /// and the install script put it.
    static var executable: String? {
        let home = NSHomeDirectory()
        let candidates: [String?] = [
            Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("studio-cloud").path,
            home + "/.local/bin/studio-cloud", home + "/go/bin/studio-cloud", "/usr/local/bin/studio-cloud", "/opt/homebrew/bin/studio-cloud",
        ]
        return candidates.compactMap { $0 }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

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
        process?.terminate()
    }

    /// Runs the handoff for a session. Returns the sandbox's name once Claude is running there, or nil
    /// (and `error` says why, unless it was cancelled).
    func run(sessionId: String, cwd: String) async -> String? {
        guard Account.shared.user != nil else {
            needsSignIn = true
            fail("Sign in to Studio first: sandboxes are part of your Studio account.")
            return nil
        }
        guard let exe = Self.executable else {
            fail("studio-cloud isn't installed. It comes with Studio's server for now: go install ./cmd/studio-cloud in studio-server.")
            return nil
        }
        begin("sandbox", detail: "")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = ["handoff", "--session", sessionId, "--progress", "json"]
        p.currentDirectoryURL = URL(fileURLWithPath: cwd)
        var env = LaunchEnv.environment(tab: nil) ?? ProcessInfo.processInfo.environment
        env["STUDIO_CONTROL_FILE"] = StudioControl.controlFilePath   // sign in as this app
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        process = p

        var sandbox: String?
        var failure: String?
        do {
            try p.run()
            // one JSON object per line: {"step","text"} as it goes, then {"done", "sandbox"|"error"}
            for try await line in out.fileHandleForReading.bytes.lines {
                guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { continue }
                if let step = obj["step"] as? String {
                    begin(step, detail: Self.tidy(obj["text"] as? String ?? ""))
                } else if obj["done"] as? Bool == true {
                    sandbox = (obj["sandbox"] as? [String: Any])?["name"] as? String
                } else if let e = obj["error"] as? String {
                    failure = e
                }
            }
            p.waitUntilExit()
        } catch {
            failure = error.localizedDescription
        }
        process = nil
        if cancelled { return nil }
        guard let sandbox, failure == nil else {
            fail(failure ?? "The handoff stopped without saying why.")
            return nil
        }
        begin("connect", detail: sandbox)
        return sandbox
    }

    func connected() { set("connect", .done, detail: "") }

    /// The client's progress lines start with the sandbox's name or a verb; as a step's detail the shorter the better.
    private static func tidy(_ text: String) -> String {
        var t = text
        for prefix in ["Sending session ", "Syncing the repository…", "Uploading the conversation…"] where t.hasPrefix(prefix) { t = "" }
        return t
    }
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
        .foregroundStyle(SwiftUI.Color(nsColor: Theme.foreground))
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
        guard let t = t ?? selectedTerminal, t.isClaude, !t.isWorker else { showToast("Select a Claude session to send to the cloud"); return }
        guard let sessionId = t.sessionId else { showToast("Send a message first: there's no conversation to move yet"); return }
        guard t.cloud == nil else { return }
        let handoff = CloudHandoff()
        t.cloud = handoff
        Task { @MainActor in
            guard let sandbox = await handoff.run(sessionId: sessionId, cwd: t.cwd) else {
                if handoff.error == nil { t.cloud = nil }   // cancelled: nothing to show
                return
            }
            // The conversation lives in the sandbox now. A terminal on it takes this tab's place.
            let cloud = store.newShell(in: t.cwd)
            place(cloud, beside: group(containing: t.id) ?? activeGroup, zone: .center)
            let exe = CloudHandoff.executable ?? "studio-cloud"
            try? await Task.sleep(for: .milliseconds(600))   // the shell needs a moment before it reads input
            cloud.type("clear; exec '\(exe)' attach \(sandbox)\r")
            handoff.connected()
            try? await Task.sleep(for: .milliseconds(700))   // let the last tick be seen
            t.cloud = nil
            endSession(t)
            select(cloud)
            focusTerminal()
        }
    }
}
