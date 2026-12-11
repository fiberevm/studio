import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)   // needed when run as a bare SwiftPM executable
        // A background preview copy (--order-front, launched with `open -g`) must never take focus.
        if !CommandLine.arguments.contains("--order-front") { NSApp.activate(ignoringOtherApps: true) }
        else {
            // Background preview copies must never keep keyboard focus, even if macOS activates them on relaunch.
            // Start once launch has settled: deactivating during launch stops SwiftUI opening the first window.
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                if NSApp.isActive { NSApp.deactivate() }
                NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
                    NSApp.deactivate()
                }
            }
        }
        NSWindow.allowsAutomaticWindowTabbing = false
        MainActor.assumeIsolated { _ = Updater.shared }   // starts the background update check (release builds)
        Telemetry.capture("app_opened")
        MainActor.assumeIsolated { TokenMeter.shared.start() }
        MainActor.assumeIsolated { ConversationSync.shared.start() }   // saves conversations to the account while signed in
        MainActor.assumeIsolated { SelectionComments.shared.start()
                CloudSessions.shared.start() }   // Comment… on selected text in the native view
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Quit only once every session has actually exited. Otherwise a quick relaunch sees them still running,
    /// takes them for sessions running elsewhere, and doesn't reopen their tabs.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            SessionStore.terminating = true
            // the tokens processed since the last report, before Studio goes
            TokenMeter.shared.tick()
            TokenMeter.shared.flush(wait: true)
        }
        let pids = MainActor.assumeIsolated { SessionStore.current?.terminals.flatMap(\.livePids) ?? [] }
        guard !pids.isEmpty else { return .terminateNow }
        pids.forEach { kill($0, SIGHUP) }
        let deadline = Date().addingTimeInterval(6)
        func check() {
            let alive = pids.filter { kill($0, 0) == 0 }
            if alive.isEmpty || Date() > deadline {
                alive.forEach { kill($0, SIGKILL) }
                sender.reply(toApplicationShouldTerminate: true)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: check)
            }
        }
        check()
        return .terminateLater
    }
}

@main
struct StudioApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var store = SessionStore()

    init() { Self.migrateSettingsFromAICode(); LaunchEnv.capture() }

    /// The app used to be called AICode (bundle id dev.local.aicode). Carry over saved tabs, theme, recents, etc. once.
    static func migrateSettingsFromAICode() {
        let d = UserDefaults.standard
        // Only the real app: a preview copy must never inherit the user's saved tabs.
        guard Bundle.main.bundleIdentifier == "dev.local.studio",
              !d.bool(forKey: "migratedFromAICode"), let old = UserDefaults(suiteName: "dev.local.aicode") else { return }
        for key in ["openTerminals", "recentProjects", "theme", "fontSize", "busyExpanded"] {
            if d.object(forKey: key) == nil, let v = old.object(forKey: key) { d.set(v, forKey: key) }
        }
        d.set(true, forKey: "migratedFromAICode")
    }

    var body: some Scene {
        // One window per project folder. The folder is the window's value, so it survives relaunch,
        // and opening a folder that already has a window brings that window forward.
        WindowGroup("Studio", for: String.self) { $folder in
            ProjectWindow(folder: $folder)
                .environmentObject(store)
                .frame(minWidth: 820, minHeight: 520)
        }
        .defaultSize(width: 1400, height: 900)
        .commands { AppCommands(store: store) }

        // First launch (and Help → Welcome to Studio): what Studio is, a few features, what's installed.
        Window("Welcome to Studio", id: Onboarding.windowId) {
            OnboardingView().environmentObject(store)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        // ⌘, (Studio → Settings…)
        Settings {
            SettingsView().environmentObject(store)
        }
    }
}

struct AppCommands: Commands {
    @ObservedObject var store: SessionStore
    /// SwiftUI's idea of the focused window: kept for enabling menu items (it redraws them).
    @FocusedObject private var focused: ProjectModel?
    /// The window the command acts on, read when it runs: the key window, as AppKit sees it.
    private var project: ProjectModel? { StudioControl.shared.frontProject ?? focused }
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var updater = Updater.shared

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { updater.checkForUpdates() }
            if let r = updater.ready { Button("Restart to Update to \(r.version)") { updater.restartToUpdate() } }
        }
        CommandGroup(replacing: .newItem) {
            Button("New Session") { project?.newTab() }
                .keyboardShortcut("n")
                .disabled(project == nil)
            Button("New Tab") { if let p = project { NewTabKind.forNewTab.open(in: p) } }
                .keyboardShortcut("t")
                .disabled(project == nil)
            Button("Fork Session to the Right") { project?.fork() }
                .keyboardShortcut("e")
                .disabled(project == nil)
            Button("Toggle Native View") { project?.toggleNative() }
                .keyboardShortcut("/")
                .disabled(project == nil)
            Button("Send Session to the Cloud") { project?.sendToCloud() }
                .keyboardShortcut("i")
                .disabled(project == nil)
            Button("Comment on Selection") {
                if !SelectionComments.shared.commentOnSelection() { project?.showToast("Select part of a reply in the native view first") }
            }
            .keyboardShortcut("m", modifiers: [.command, .shift])
            .disabled(project == nil)
            Menu("New") {
                ForEach(Agent.allCases) { a in
                    Button("\(a.name) Session") { project?.newTab(a) }
                        .keyboardShortcut(NewTabKind.agent(a).shortcut)
                        .disabled(project == nil || !AgentChecker.shared.isInstalled(a))
                }
                Divider()
                Button("Terminal") { project?.newShellTab() }
                    .keyboardShortcut(NewTabKind.terminal.shortcut)
                    .disabled(project == nil)
                Button("Web Browser") { project?.openWeb(nil, zone: .center) }
                    .keyboardShortcut(NewTabKind.browser.shortcut)
                    .disabled(project == nil)
                Button("Files") { project?.openFiles() }
                    .keyboardShortcut(NewTabKind.files.shortcut)
                    .disabled(project == nil)
                Button("Global Chat") { project?.openChat() }
                    .keyboardShortcut(NewTabKind.chat.shortcut)
                    .disabled(project == nil)
            }
            Button("Open Project…") {
                if let f = pickFolder(prompt: "Open", startingAt: project.map { ($0.folder as NSString).deletingLastPathComponent }) {
                    openWindow(value: f)
                }
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            Menu("Open Recent Project") {
                ForEach(RecentProjects.list(), id: \.self) { f in
                    Button(abbreviatePath(f)) { openWindow(value: f) }
                }
            }

            Button("End Session") { if let t = project?.selectedTerminal { project?.endSession(t) } }
                .disabled(project?.selectedTerminal == nil)
        }
        // ⌘W closes the tab (the session keeps running); with no tab open it closes the window, like VS Code.
        CommandGroup(replacing: .saveItem) {
            Button("Save File") { project?.saveSelectedFile() }
                .keyboardShortcut("s")
                .disabled(project?.selectedTerminal?.isFile != true)
            Button("Close Tab") {
                if let p = project, p.selectedTerminal != nil { p.closeSelectedTab() }
                else if let p = project, p.groups.count > 1 { p.closePane(p.activeGroup) }
                else { NSApp.keyWindow?.performClose(nil) }
            }
            .keyboardShortcut("w")
            Button("Close Window") { NSApp.keyWindow?.performClose(nil) }
                .keyboardShortcut("w", modifiers: [.command, .shift])
        }
        // Edit → Find: the file editor's find bar (⌘F). Not SwiftUI's TextEditingCommands, whose
        // "Use Selection for Find" takes ⌘E from Fork. Without these items ⌘F reached nothing and beeped.
        CommandGroup(after: .pasteboard) {
            Divider()
            Menu("Find") {
                Button("Find…") { Self.find(.showFindInterface) }
                    .keyboardShortcut("f")
                Button("Find and Replace…") { Self.find(.showReplaceInterface) }
                    .keyboardShortcut("f", modifiers: [.command, .option])
                Button("Find Next") { Self.find(.nextMatch) }
                    .keyboardShortcut("g")
                Button("Find Previous") { Self.find(.previousMatch) }
                    .keyboardShortcut("g", modifiers: [.command, .shift])
            }
        }
        CommandGroup(before: .sidebar) {
            Button("Toggle Sidebar") { project?.sidebarVisible.toggle() }
                .keyboardShortcut("b")
                .disabled(project == nil)
            Button("Equalize Pane Sizes") { project?.equalize() }
                .disabled(project == nil)
            Button("Single Pane") { project?.applyPreset(.single) }
                .disabled(project == nil)
        }
        CommandGroup(after: .toolbar) {
            Button("Bigger Text") { store.fontSize = min(store.fontSize + 1, 24) }
                .keyboardShortcut("+")
            Button("Smaller Text") { store.fontSize = max(store.fontSize - 1, 9) }
                .keyboardShortcut("-")
            Button("Default Text Size") { store.fontSize = 12 }
                .keyboardShortcut("0")
        }
        CommandGroup(before: .toolbar) {
            Button("Go to Session…") { project?.paletteSwitcher = false; project?.palette = "" }
                .keyboardShortcut("p")
                .disabled(project == nil)
            Button("Next Up: Session Waiting for You") { project?.goToNextUp() }
                .keyboardShortcut("j")
                .disabled(project == nil)
            Button("Switch to Open Session…") { project?.quickPrompt = false; project?.paletteSwitcher = true; project?.palette = "" }
                .keyboardShortcut("k")
                .disabled(project == nil)
            Button("Quick Prompt…") { project?.palette = nil; project?.quickPrompt = true }
                .keyboardShortcut("k", modifiers: [.command, .shift])
                .disabled(project == nil)
            Button("Command Palette…") { project?.paletteSwitcher = false; project?.palette = ">" }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(project == nil)
            Divider()
        }
        CommandGroup(replacing: .help) {
            Button("Welcome to Studio") { openWindow(id: Onboarding.windowId) }
            Button("Studio on GitHub") { NSWorkspace.shared.open(URL(string: "https://github.com/fiberevm/studio")!) }
        }
        CommandMenu("Tab") {
            Button("Previous Tab") { project?.cycleTab(-1) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
            Button("Next Tab") { project?.cycleTab(1) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
            Divider()
            ForEach(Array((project?.tabs ?? []).prefix(9).enumerated()), id: \.offset) { i, t in
                Button(project?.item(for: t)?.title ?? "New session") { project?.selectTab(i) }
                    .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command)
            }
        }
    }

    /// Send a find action to the key window's focused view, the way AppKit's standard Find menu items do: the
    /// action is the sender's tag. A file's editor answers with its find bar; anything else beeps, as before.
    private static func find(_ action: NSTextFinder.Action) {
        let item = NSMenuItem()
        item.tag = action.rawValue
        if !NSApp.sendAction(#selector(NSTextView.performFindPanelAction(_:)), to: nil, from: item) { NSSound.beep() }
    }
}
