import AppKit
import Combine
import SwiftUI

/// State for one project window: its folder, the split layout of editor groups, and which group is active.
/// Selection keys: "t:<terminal uuid>" for an in-app tab, "s:<session id>" for a session running elsewhere.
@MainActor
final class ProjectModel: ObservableObject {
    let windowId = UUID()
    let folder: String
    let store: SessionStore
    @Published private(set) var root: LayoutNode
    @Published private(set) var activeGroupId: UUID
    /// Command palette: nil when closed, otherwise the text it opened with ("" for sessions, ">" for commands).
    @Published var palette: String?
    /// ⌘K: the palette as a quick switcher over open sessions only.
    @Published var paletteSwitcher = false
    /// Sidebar visibility and width (⌘B, drag its edge, or the Studio MCP). Shared by all windows.
    private var sidebarPref: Any?
    @Published var sidebarVisible: Bool = UserDefaults.standard.object(forKey: "sidebarVisible.v2") as? Bool ?? false {
        didSet { UserDefaults.standard.set(sidebarVisible, forKey: "sidebarVisible.v2") }
    }
    @Published var sidebarWidth: CGFloat = UserDefaults.standard.object(forKey: "sidebarWidth") as? CGFloat ?? 250 {
        didSet { UserDefaults.standard.set(sidebarWidth, forKey: "sidebarWidth") }
    }
    /// Where a tab being dragged would land (drives the shaded snap preview). One per window, so a preview can
    /// never linger in a group the drag already left.
    @Published private(set) var dropTarget: (group: UUID, zone: DropZone)?
    private var dropWatch: Timer?
    private var bag: Set<AnyCancellable> = []
    private var clickMonitor: Any?

    init(folder: String, store: SessionStore) {
        self.folder = folder
        self.store = store
        let first = GroupNode()
        root = .group(first)
        activeGroupId = first.id
        // Settings → Appearance → Show session sidebar applies to every open window, live.
        sidebarPref = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let v = UserDefaults.standard.object(forKey: "sidebarVisible.v2") as? Bool ?? false
                if v != self.sidebarVisible { self.sidebarVisible = v }
            }
        }
        RecentProjects.add(folder)
        // Re-render this window whenever global session state changes.
        // Delivered a run-loop turn later, never synchronously: the store changes while this window is being
        // built (restoring and reattaching tabs), and telling SwiftUI about it mid-build aborts the app.
        store.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                self?.objectWillChange.send()
                self?.consumePendingFocus()
                self?.saveLayoutSoon()   // new sessions learn their id later; save once they have it
            }.store(in: &bag)
        watchClicks()
        StudioControl.shared.register(self)
        launchObserver = NotificationCenter.default.addObserver(forName: .studioLaunchNewSession, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.consumeLaunchNewSession() }
        }
        // Restore after this window is built, not while SwiftUI is creating it: restoring adds sessions to the
        // shared store, and changing observed state in the middle of a view update aborts the app.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // tabs opened before this ran (--new, a session opened from another window) must survive the restore
            let opened = self.groups.flatMap(\.tabIds)
            let restored = self.store.restoreTerminals(in: folder)
            if !self.restoreLayout() {
                first.tabIds = opened + restored.map(\.id).filter { !opened.contains($0) }
                first.selection = first.selection ?? first.tabIds.first.map { "t:\($0)" }
            } else if !opened.isEmpty {
                let present = Set(self.groups.flatMap(\.tabIds))
                let missing = opened.filter { !present.contains($0) }
                if let g = self.groups.first, !missing.isEmpty {
                    g.tabIds += missing
                    g.selection = "t:\(missing.last!)"
                    self.activeGroupId = g.id
                }
            }
            self.objectWillChange.send()
            self.consumePendingFocus()   // opened from another window's palette
            self.restored = true
            self.consumeLaunchNewSession()
            self.focusTerminal()
        }
    }

    var name: String { projectName(for: folder) }
    var items: [ActiveItem] { store.activeItems(in: folder) }
    var groups: [GroupNode] { root.groups }
    var activeGroup: GroupNode { groups.first { $0.id == activeGroupId } ?? groups[0] }

    func terminal(_ id: UUID) -> TerminalSession? { store.terminals.first { $0.id == id } }
    func tabs(in g: GroupNode) -> [TerminalSession] { g.tabIds.compactMap(terminal) }
    func group(containing id: UUID) -> GroupNode? { groups.first { $0.tabIds.contains(id) } }
    func isOpen(_ t: TerminalSession) -> Bool { group(containing: t.id) != nil }

    /// Tabs of the active group (what ⇧⌘[ / ⇧⌘] / ⌘1-9 act on).
    var tabs: [TerminalSession] { tabs(in: activeGroup) }

    /// The active group's selection. Setting a terminal that isn't open anywhere opens it in the active group;
    /// setting one open in another group activates that group instead.
    var selection: String? {
        get { activeGroup.selection }
        set {
            if let sel = newValue, sel.hasPrefix("t:"), let id = UUID(uuidString: String(sel.dropFirst(2))) {
                if let g = group(containing: id) {
                    activeGroupId = g.id
                    g.selection = sel
                } else if terminal(id) != nil {
                    activeGroup.tabIds.append(id)
                    activeGroup.selection = sel
                }
            } else {
                activeGroup.selection = newValue
            }
            changed()
            focusTerminal()   // picking a session (⌘P, ⌘J, ⌘1…9, the sidebar) puts you in its input
        }
    }

    func selectedTerminal(in g: GroupNode) -> TerminalSession? {
        guard let sel = g.selection, sel.hasPrefix("t:"), let id = UUID(uuidString: String(sel.dropFirst(2))) else { return nil }
        return terminal(id)
    }
    var selectedTerminal: TerminalSession? { selectedTerminal(in: activeGroup) }

    var selectedSessionId: String? {
        guard let sel = selection else { return nil }
        if sel.hasPrefix("s:") { return String(sel.dropFirst(2)) }
        return selectedTerminal?.sessionId
    }

    func item(for t: TerminalSession) -> ActiveItem? { store.allActiveItems.first { $0.key == "t:\(t.id)" } }

    private func changed() {
        objectWillChange.send()
        saveLayout()
        StudioControl.shared.noteActive(self)
        store.setViewing(window: windowId, sessionId: selectedSessionId)
    }

    // MARK: Actions

    /// Show a session in this window: its tab if it runs here, the info pane if it runs elsewhere, else resume it.
    func open(sessionId sid: String) {
        if let t = store.terminals.first(where: { $0.sessionId == sid }) { select(t) }
        else if store.live[sid] != nil { selection = "s:\(sid)" }
        else { resume(sid) }
    }

    private func consumePendingFocus() {
        if let sid = store.takePendingFocus(for: folder) { open(sessionId: sid) }
    }

    func activate(_ g: GroupNode) {
        guard activeGroupId != g.id else { return }
        activeGroupId = g.id
        changed()
    }

    /// Put keyboard focus in the selected tab: its terminal, its page for a web panel, or the input of the
    /// native view. A tab that was just selected may not be in the window yet, so keep trying for a moment.
    func focusTerminal() {
        guard let t = selectedTerminal, !t.isChat else { return }   // a chat tab focuses its own input
        func attempt(_ left: Int) {
            guard selectedTerminal === t else { return }   // the selection moved on
            let v: NSView? = t.isNative ? t.native?.inputView : t.isWeb ? t.webView : t.isFile ? t.fileTextView : t.view
            if let v, let w = v.window { w.makeFirstResponder(v) }
            else if left > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { attempt(left - 1) } }
        }
        DispatchQueue.main.async { attempt(40) }   // up to 2s: a native view may still be starting
    }

    func newTab(_ agent: Agent? = nil) { select(store.newSession(in: folder, agent: agent)) }

    private var restored = false
    private var launchObserver: Any?
    /// `--new <dir>`: once this window has restored its tabs, add the fresh session (asked for from either side
    /// of the restore, since SwiftUI may bring the window up before or after the launch flag is read).
    func consumeLaunchNewSession() {
        guard restored, LaunchArgs.pendingNewSession == folder else { return }   // the restore pass calls this again
        LaunchArgs.pendingNewSession = nil
        newTab()
    }

    /// ⇧⌘K quick prompt is open.
    @Published var quickPrompt = false

    /// Sessions ⇧⌘K can message: the current one first, then this window's tabs, then other projects'.
    var quickTargets: [TerminalSession] {
        let claude = store.terminals.filter { $0.isAgent && $0.running }
        let mine = tabs.filter { $0.isAgent && $0.running }
        var out: [TerminalSession] = []
        if let cur = selectedTerminal, cur.isAgent, cur.running { out.append(cur) }
        for t in mine + claude where !out.contains(where: { $0 === t }) { out.append(t) }
        return out
    }

    func title(of t: TerminalSession) -> String { item(for: t)?.title ?? "New session" }

    /// Secrets sessions are asking the user for (secret_request), oldest first; the window shows the first.
    @Published var secretAsks: [SecretAsk] = []

    /// Short message shown at the bottom of the window ("All caught up").
    @Published var toast: String?
    /// Tab whose peek card is showing (hover).
    @Published var peekTab: UUID?

    /// ⌘J: jump to the session that has waited longest for you (blocked ones first), in any project.
    func goToNextUp() {
        let current = selectedSessionId
        guard let item = store.nextUp.first(where: { $0.sessionId != current }), let sid = item.sessionId else {
            showToast("All caught up")
            return
        }
        if isInside(item.cwd, folder) || isInside(projectRoot(item.cwd), folder) { open(sessionId: sid) }
        else { store.reveal(sessionId: sid, cwd: item.cwd) }
    }

    func showToast(_ text: String) {
        toast = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            if self?.toast == text { self?.toast = nil }
        }
    }

    /// ⌃` (+ → Terminal): a shell in the project folder, or, while a cloud sandbox's tab is in front (its
    /// Claude, or a shell already there), a shell in that sandbox.
    func newShellTab() {
        if let t = selectedTerminal, t.isCloud || t.isShell, let s = t.sandbox {
            select(store.newCloudShell(sandbox: s.id, name: s.name, cwd: t.cwd))
        } else {
            select(store.newShell(in: folder))
        }
    }

    /// Open a file in the editor (⌘K): its existing tab in this window if there is one, else a new tab here.
    func openFile(_ path: String) {
        if let t = groups.flatMap(tabs(in:)).first(where: { $0.isFile && $0.filePath == path }) {
            if let g = group(containing: t.id) { select(t, in: g) } else { select(t) }
            return
        }
        // an empty Files tab in front takes the file instead of sitting there empty
        if let t = selectedTerminal, t.isFile, t.filePath == nil { fill(t, with: path); return }
        recentFiles.removeAll { $0 == path }
        recentFiles.insert(path, at: 0)
        if recentFiles.count > 20 { recentFiles.removeLast() }
        select(store.newFile(path, cwd: folder))
    }
    /// The Files tab (+ → Files, ⇧⌘E): the project's file tree with nothing open yet. Reuses this window's
    /// empty Files tab if there is one.
    func openFiles() {
        if let t = groups.flatMap(tabs(in:)).first(where: { $0.isFile && $0.filePath == nil }) {
            if let g = group(containing: t.id) { select(t, in: g) } else { select(t) }
            return
        }
        select(store.newFiles(cwd: folder))
    }

    /// A new global chat tab (+ → Global Chat, ⌃⌘G).
    func openChat() { select(store.newChat(cwd: folder)) }

    /// A chat tab switches channel (its channel bar). The layout keeps which channel each chat tab shows.
    func show(_ channel: String, in t: TerminalSession) {
        guard t.isChat, t.chatChannel != channel else { return }
        t.chatChannel = channel
        changed()
    }

    /// The first time Studio runs with the chat in it, a chat tab opens on the right of what is there.
    func introduceChat() {
        guard !UserDefaults.standard.bool(forKey: GlobalChat.introducedKey) else { return }
        UserDefaults.standard.set(true, forKey: GlobalChat.introducedKey)
        let before = activeGroup
        let t = store.newChat(cwd: folder)
        select(t)
        if tabs(in: before).count > 1 { move(t.id, to: before, zone: .right) }
    }

    /// A file picked in `tab`'s tree. An empty Files tab becomes that file's tab; otherwise it opens like ⌘K
    /// (its existing tab, else a new one).
    func openFile(_ path: String, from tab: TerminalSession) {
        let open = groups.flatMap(tabs(in:)).contains { $0.isFile && $0.filePath == path }
        if tab.isFile, tab.filePath == nil, !open { fill(tab, with: path) } else { openFile(path) }
    }

    /// Turn an empty Files tab into `path`'s tab.
    private func fill(_ tab: TerminalSession, with path: String) {
        tab.filePath = path
        tab.fileDoc = FileDoc(path: path)
        tab.objectWillChange.send()
        objectWillChange.send()     // the tab strip shows the file's name
        recentFiles.removeAll { $0 == path }
        recentFiles.insert(path, at: 0)
        if recentFiles.count > 20 { recentFiles.removeLast() }
        saveLayout()
    }

    /// The tree of this project's files that file tabs show on their left (built the first time a file is opened).
    private var fileTrees: [String: FileTree] = [:]
    func fileTree(root: String) -> FileTree {
        if let t = fileTrees[root] { return t }
        let t = FileTree(root: root)
        fileTrees[root] = t
        return t
    }

    /// The folder a file tab's tree is rooted at: the checkout the user switched it to, else the worktree its
    /// file lives in, else the project folder.
    func explorerRoot(for tab: TerminalSession) -> String {
        if let r = tab.explorerRoot, FileManager.default.fileExists(atPath: r) { return r }
        let marker = folder + "/.claude/worktrees/"
        if let p = tab.filePath, p.hasPrefix(marker), let name = p.dropFirst(marker.count).split(separator: "/").first {
            return marker + name
        }
        return folder
    }

    /// Switch a file tab's tree to another checkout (the worktree menu above the tree).
    func setExplorerRoot(_ root: String, for tab: TerminalSession) {
        tab.explorerRoot = root
        tab.objectWillChange.send()
        objectWillChange.send()
        saveLayout()
    }

    /// Files opened in this window, newest first (⌘K shows them before you type).
    @Published var recentFiles: [String] = []

    /// ⌘S: save the file in the selected tab.
    func saveSelectedFile() {
        guard let t = selectedTerminal, t.isFile else { NSSound.beep(); return }
        t.fileDoc?.save()
    }

    /// Start a session on a worker and open it in a tab (beside `g` when given, else as a tab here).
    func newWorkerSession(_ w: Worker, agent: Agent? = nil, folder: String? = nil, prompt: String? = nil,
                          beside g: GroupNode? = nil, zone: DropZone? = nil) async throws -> TerminalSession {
        let reg = WorkerRegistry.shared
        // the default agent if the worker has it, else Claude Code
        let want = agent ?? Agent.preferred
        let has = reg.info[w.id]?.agents[want.rawValue]?.installed ?? true
        let s = try await reg.start(on: w, agent: has ? want : .claude, folder: folder, prompt: prompt)
        let t = store.newWorkerTab(worker: w.id, session: s.id, cwd: s.cwd, agent: s.agent, origin: .new)
        if let g { place(t, beside: g, zone: zone) } else { select(t) }
        return t
    }

    /// Show a cloud sandbox's session: its tab if one is open (in any window's layout it is selected), else a
    /// new tab on it here. A stopped sandbox starts when the tab connects.
    func openCloud(_ sandbox: String) {
        let cloud = CloudSessions.shared
        let name = cloud.sandbox(sandbox)?.name ?? "sandbox"
        select(store.newCloudTab(sandbox: sandbox, name: name, cwd: cloud.folders[sandbox] ?? folder))
        focusTerminal()
    }

    /// Open a tab for a session already running on a worker.
    func openWorkerSession(_ w: Worker, _ s: WorkerSession) {
        select(store.newWorkerTab(worker: w.id, session: s.id, cwd: s.cwd, agent: s.agent, origin: .resume))
    }

    /// Open a web panel: in a split beside the active pane (or as a tab with zone .center).
    @discardableResult
    func openWeb(_ url: URL?, beside g: GroupNode? = nil, zone: DropZone = .right) -> TerminalSession {
        let t = store.newWeb(url, cwd: folder)
        place(t, beside: g ?? activeGroup, zone: zone)
        return t
    }

    /// ⌘/: switch the session between Claude's terminal UI and Studio's native view.
    func toggleNative(_ t: TerminalSession? = nil) {
        guard let t = t ?? selectedTerminal, t.isAgent else { showToast("Select an agent session"); return }
        guard t.sessionId != nil else { showToast("Send a message first, then switch views"); return }
        let goingNative = !t.isNative
        t.toggleNative()
        showToast(goingNative ? "Native view" : "Terminal view")
        focusTerminal()   // into the new view's input once it's up
    }

    /// ⌘E: fork a session into a new pane beside it, so you can try another direction without losing this one.
    func fork(_ t: TerminalSession? = nil, zone: DropZone = .right) {
        guard let t = t ?? selectedTerminal, let agent = t.agent else { showToast("Select a session to fork"); return }
        guard agent.canFork else { showToast("\(agent.name) can't fork a conversation"); return }
        guard let sid = t.sessionId, store.hasConversation(t) else { showToast("Nothing to fork yet: send a message first"); return }
        let g = group(containing: t.id) ?? activeGroup
        place(store.fork(sid, cwd: t.cwd, agent: agent), beside: g, zone: zone)
    }

    func resume(_ sid: String) { select(store.resume(sid)) }

    func select(_ t: TerminalSession) { selection = "t:\(t.id)" }

    func select(_ t: TerminalSession, in g: GroupNode) {
        activeGroupId = g.id
        g.selection = "t:\(t.id)"
        changed()
        focusTerminal()
    }

    /// Close a tab. Without the sidebar there's nowhere for a hidden session to show up, so closing ends it
    /// (⌘P can still resume the conversation). With the sidebar visible, the session keeps running there.
    func close(_ t: TerminalSession) {
        if t.isFile, let doc = t.fileDoc, doc.dirty {
            let a = NSAlert()
            a.messageText = "Save changes to \(doc.name)?"
            a.informativeText = "Your changes will be lost if you don't save them."
            a.addButton(withTitle: "Save"); a.addButton(withTitle: "Don't Save"); a.addButton(withTitle: "Cancel")
            switch a.runModal() {
            case .alertFirstButtonReturn: guard doc.save() else { return }
            case .alertSecondButtonReturn: break
            default: return
            }
        }
        if !Pref.bool(Pref.closeTabEndsSession, default: true) && t.isAgent { closeKeepingRunning(t) } else { endSession(t) }
    }

    /// Close the tab only; a Claude session keeps running (find it with ⌘P). A terminal ends.
    func closeKeepingRunning(_ t: TerminalSession) {
        guard let g = group(containing: t.id) else { return }
        detach(t.id, from: g)   // an emptied pane closes (Settings → Sessions), else it shows its empty state
        if !t.isAgent { store.close(t) }   // terminals and web panels have nowhere else to live
        changed()
    }

    /// Stop the claude process for good (it can still be resumed later with `claude --resume`).
    func endSession(_ t: TerminalSession) {
        closeKeepingRunning(t)
        if t.isAgent { store.close(t); Worktrees.cleanUp(t.cwd) }   // a shell or web panel was already ended
    }

    func closeSelectedTab() { if let t = selectedTerminal { close(t) } }

    /// Remove a pane from the split (its tabs, if any, fold into a neighbour).
    func closePane(_ g: GroupNode) { merge(g) }

    func cycleTab(_ d: Int) {
        let list = tabs
        guard !list.isEmpty else { return }
        let idx = list.firstIndex { "t:\($0.id)" == selection } ?? (d > 0 ? -1 : 0)
        select(list[(idx + d + list.count) % list.count])
    }

    func selectTab(_ i: Int) {
        let list = tabs
        if i < list.count { select(list[i]) }
    }

    func windowClosed() {
        saveLayout()
        OpenWindows.closed(folder)   // closed by you: not reopened next launch (quitting keeps the list)
        // Plain terminals live only in this window's layout; end them rather than leave them running unreachable.
        // (Quitting is different: hosted terminals keep running and the next launch reattaches them.)
        if !SessionStore.terminating {
            for g in groups { for t in tabs(in: g) where !t.isAgent { store.close(t) } }
        }
        store.endViewing(window: windowId)
        StudioControl.shared.unregister(self)
        if let m = clickMonitor { NSEvent.removeMonitor(m); clickMonitor = nil }
    }

    // MARK: Drop preview

    func setDropTarget(_ g: GroupNode, _ zone: DropZone) {
        if dropTarget?.group != g.id || dropTarget?.zone != zone { dropTarget = (g.id, zone) }
        // SwiftUI doesn't always report a drag leaving (drop on another target, outside the window, Esc).
        // While a preview shows, check the mouse button; once it's up the drag is over.
        if dropWatch == nil {
            dropWatch = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    if NSEvent.pressedMouseButtons & 1 == 0 { self?.clearDropTarget() }
                }
            }
        }
    }

    func clearDropTarget(_ g: GroupNode? = nil) {
        if let g, dropTarget?.group != g.id { return }
        if dropTarget != nil { dropTarget = nil }
        dropWatch?.invalidate()
        dropWatch = nil
    }

    // MARK: Splits

    /// Move a tab into `target`: the middle drops it in as a tab, an edge splits `target` that way.
    func move(_ id: UUID, to target: GroupNode, zone: DropZone) {
        guard let source = group(containing: id) else {
            // a running session not open as a tab (dragged in some other way) — just place it
            if zone == .center { target.tabIds.append(id); target.selection = "t:\(id)"; activeGroupId = target.id }
            else { let g = GroupNode(tabIds: [id], selection: "t:\(id)"); insert(g, beside: target, zone: zone); activeGroupId = g.id }
            changed(); focusTerminal(); return
        }
        if zone == .center {
            guard source !== target else { return }
            detach(id, from: source)
            target.tabIds.append(id)
            target.selection = "t:\(id)"
            activeGroupId = target.id
        } else {
            // splitting a group off its own only tab would leave nothing behind
            if source === target && source.tabIds.count == 1 { return }
            detach(id, from: source)
            let g = GroupNode(tabIds: [id], selection: "t:\(id)")
            insert(g, beside: target, zone: zone)
            activeGroupId = g.id
        }
        if source.tabIds.isEmpty, groups.count > 1 { remove(source) }
        changed()
        focusTerminal()
    }

    /// Right-click "Split Right/Left/Up/Down": move the tab into a new group on that side.
    /// If it's the group's only tab, the new group gets a fresh session instead (like VS Code's split terminal).
    func split(_ t: TerminalSession, _ zone: DropZone) {
        guard let g = group(containing: t.id) else { return }
        if g.tabIds.count > 1 {
            move(t.id, to: g, zone: zone)
        } else {
            let fresh = store.newSession(in: folder)
            let ng = GroupNode(tabIds: [fresh.id], selection: "t:\(fresh.id)")
            insert(ng, beside: g, zone: zone)
            activeGroupId = ng.id
            changed()
            focusTerminal()
        }
    }

    /// Show a new terminal: as a tab in `g` (zone nil/center), or in a new group split off `g` on that side.
    func place(_ t: TerminalSession, beside g: GroupNode, zone: DropZone?) {
        if let zone, zone != .center {
            let ng = GroupNode(tabIds: [t.id], selection: "t:\(t.id)")
            insert(ng, beside: g, zone: zone)
            activeGroupId = ng.id
        } else {
            g.tabIds.append(t.id)
            g.selection = "t:\(t.id)"
            activeGroupId = g.id
        }
        changed()
        focusTerminal()
    }

    func resize(_ box: SplitBox, fractions: [CGFloat]) {
        box.fractions = fractions
        objectWillChange.send()
        saveLayoutSoon()
    }

    // MARK: Layout operations (menus + Studio MCP)

    func split(byId id: UUID) -> SplitBox? {
        func find(_ n: LayoutNode) -> SplitBox? {
            guard case .split(let b) = n else { return nil }
            if b.id == id { return b }
            for c in b.children { if let r = find(c) { return r } }
            return nil
        }
        return find(root)
    }

    var splits: [SplitBox] {
        func all(_ n: LayoutNode) -> [SplitBox] {
            guard case .split(let b) = n else { return [] }
            return [b] + b.children.flatMap(all)
        }
        return all(root)
    }

    /// Give a pane `share` (0–1) of its split; its siblings keep their proportions in the rest.
    @discardableResult
    func resize(_ g: GroupNode, share: CGFloat) -> Bool {
        guard let (box, i) = parent(of: g.id) else { return false }
        let share = min(max(share, 0.05), 0.95)
        let others = box.fractions.enumerated().filter { $0.offset != i }.map(\.element).reduce(0, +)
        box.fractions = box.fractions.enumerated().map { j, f in
            j == i ? share : (others > 0 ? f / others * (1 - share) : (1 - share) / CGFloat(box.fractions.count - 1))
        }
        changed()
        return true
    }

    func setSizes(_ box: SplitBox, _ sizes: [CGFloat]) {
        let total = sizes.reduce(0, +)
        guard sizes.count == box.children.count, total > 0 else { return }
        box.fractions = sizes.map { max($0 / total, 0.05) }
        let t2 = box.fractions.reduce(0, +)
        box.fractions = box.fractions.map { $0 / t2 }
        changed()
    }

    func equalize() {
        for b in splits { b.fractions = Array(repeating: 1 / CGFloat(b.children.count), count: b.children.count) }
        changed()
    }

    func focus(_ g: GroupNode) {
        activeGroupId = g.id
        changed()
        focusTerminal()
    }

    /// Fold a pane's tabs into a neighbouring pane and remove it.
    func merge(_ g: GroupNode) {
        guard groups.count > 1 else { return }
        let target = siblingGroup(of: g) ?? groups.first { $0 !== g }!
        target.tabIds += g.tabIds
        if target.selection == nil { target.selection = g.selection }
        g.tabIds = []
        remove(g)
        activeGroupId = target.id
        changed()
    }

    private func siblingGroup(of g: GroupNode) -> GroupNode? {
        guard let (box, i) = parent(of: g.id) else { return nil }
        let near = i > 0 ? box.children[i - 1] : box.children[min(i + 1, box.children.count - 1)]
        return near.groups.first
    }

    func reorder(_ t: TerminalSession, to index: Int) {
        guard let g = group(containing: t.id), let from = g.tabIds.firstIndex(of: t.id) else { return }
        g.tabIds.remove(at: from)
        g.tabIds.insert(t.id, at: min(max(index, 0), g.tabIds.count))
        changed()
    }

    enum Preset: String { case single, columns, rows, grid }

    /// Rearrange every open tab: one pane, N columns, N rows, or a 2×2 grid. Tabs keep their order.
    func applyPreset(_ preset: Preset, panes requested: Int = 2) {
        let all = groups.flatMap(\.tabIds)
        let selected = Set(groups.compactMap { selectedTerminal(in: $0)?.id })
        let activeTab = selectedTerminal?.id
        let n: Int
        switch preset {
        case .single: n = 1
        case .grid: n = 4
        case .columns, .rows: n = max(1, min(requested, 6))
        }
        let count = max(1, min(n, all.count))
        // contiguous chunks, as even as possible
        var chunks: [[UUID]] = []
        var start = 0
        for k in 0..<count {
            let size = all.count / count + (k < all.count % count ? 1 : 0)
            chunks.append(Array(all[start..<start + size]))
            start += size
        }
        let gs = chunks.map { ids -> GroupNode in
            let sel = ids.first { selected.contains($0) } ?? ids.first
            return GroupNode(tabIds: ids, selection: sel.map { "t:\($0)" })
        }
        if gs.count == 1 {
            root = .group(gs[0])
        } else if preset == .grid && gs.count == 4 {
            let top = SplitBox(axis: .horizontal, children: [.group(gs[0]), .group(gs[1])])
            let bottom = SplitBox(axis: .horizontal, children: [.group(gs[2]), .group(gs[3])])
            root = .split(SplitBox(axis: .vertical, children: [.split(top), .split(bottom)]))
        } else {
            root = .split(SplitBox(axis: preset == .rows ? .vertical : .horizontal, children: gs.map { .group($0) }))
        }
        activeGroupId = (activeTab.flatMap { id in gs.first { $0.tabIds.contains(id) } } ?? gs[0]).id
        changed()
        focusTerminal()
    }

    // MARK: Layout persistence

    private var saveWork: DispatchWorkItem?

    /// Divider drags fire continuously; save once they settle.
    private func saveLayoutSoon() {
        saveWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.saveLayout() }
        saveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: w)
    }

    func saveLayout() {
        func encode(_ n: LayoutNode) -> SavedLayout? {
            switch n {
            case .group(let g):
                // Claude tabs are saved by session id; plain terminals as "shell:<cwd>" and reopened fresh.
                func token(_ t: TerminalSession?) -> String? {
                    guard let t else { return nil }
                    if t.isWeb { return "web:" + (t.url?.absoluteString ?? "about:blank") }
                    if t.isChat { return "chat:" + t.chatChannel }
                    if t.isFile { return t.filePath.map { "file:" + $0 } ?? "files:" + (t.explorerRoot ?? "") }
                    if t.isWorker, let r = t.remote { return "worker:\(r.worker)|\(r.session)|\(t.cwd)" }
                    if t.isCloud, let s = t.sandbox { return "cloud:\(s.id)|\(s.name)|\(t.cwd)" }
                    if t.isShell, let s = t.sandbox { return "cloudsh:\(s.id)|\(s.name)|\(t.cwd)" }   // a new shell there next launch
                    if t.isAgent, !t.isClaude, let sid = t.sessionId { return sid }   // restored like a Claude tab, by session id
                    if t.isAgy { return "agy:" + t.cwd }   // not prompted yet: a fresh agy there
                    if t.isCodex {
                        // not prompted yet: like terminals: "codexh:<tab>|<host>|<cwd>", else "codex:<cwd>" (continues its last conversation)
                        if let h = t.hostName { return "codexh:\(t.id.uuidString)|\(h)|\(t.cwd)" }
                        return "codex:" + t.cwd
                    }
                    if t.isShell {
                        // hosted terminals reattach next launch: "shellh:<tab>|<host>|<cwd>"
                        if let h = t.hostName { return "shellh:\(t.id.uuidString)|\(h)|\(t.cwd)" }
                        return "shell:" + t.cwd
                    }
                    return t.sessionId
                }
                let sids = g.tabIds.compactMap { token(terminal($0)) }
                let sel = token(selectedTerminal(in: g))
                return .group(tabs: sids, selected: sel, active: g.id == activeGroupId)
            case .split(let box):
                let kids = zip(box.children, box.fractions).compactMap { c, f in encode(c).map { ($0, Double(f)) } }
                guard !kids.isEmpty else { return nil }
                return .split(horizontal: box.axis == .horizontal, fractions: kids.map(\.1), children: kids.map(\.0))
            }
        }
        // Don't overwrite a saved layout while restored sessions are still learning their ids.
        guard groups.flatMap(\.tabIds).allSatisfy({ terminal($0)?.isClaude == false || terminal($0)?.sessionId != nil })
        else { return }
        guard let layout = encode(root), let data = try? JSONEncoder().encode(layout), data != lastSavedLayout else { return }
        lastSavedLayout = data
        layout.save(folder)
    }

    private var lastSavedLayout: Data?

    /// Rebuild the saved split layout from this folder's restored sessions. Returns false if there was nothing to restore.
    private func restoreLayout() -> Bool {
        guard let saved = SavedLayout.load(folder) else { return false }
        // Match by session id across all terminals: a session listed in this layout belongs here even if
        // Claude recorded it under another folder (e.g. one first started in ~).
        let mine = store.terminals
        var used = Set<UUID>()
        var active: UUID?

        func build(_ s: SavedLayout) -> LayoutNode? {
            switch s {
            case .group(let sids, let sel, let isActive):
                var selected: TerminalSession?
                let ts: [TerminalSession] = sids.compactMap { sid in
                    let t: TerminalSession?
                    if sid.hasPrefix("web:") {
                        t = store.newWeb(URL(string: String(sid.dropFirst(4))), cwd: folder)
                    } else if sid.hasPrefix("chat:") {
                        t = store.newChat(cwd: folder)
                        let channel = String(sid.dropFirst(5))
                        if !channel.isEmpty { t?.chatChannel = channel }
                    } else if sid.hasPrefix("files:") {
                        t = store.newFiles(cwd: folder)
                        let root = String(sid.dropFirst(6))
                        if !root.isEmpty { t?.explorerRoot = root }
                    } else if sid.hasPrefix("file:") {
                        let p = String(sid.dropFirst(5))
                        t = FileManager.default.fileExists(atPath: p) ? store.newFile(p, cwd: folder) : nil
                    } else if sid.hasPrefix("shellh:") {
                        let parts = sid.dropFirst(7).split(separator: "|", maxSplits: 2).map(String.init)
                        if parts.count == 3, let tab = UUID(uuidString: parts[0]) {
                            t = store.reattachShell(tab: tab, host: parts[1], cwd: parts[2])
                        } else { t = nil }
                    } else if sid.hasPrefix("codexh:") {
                        let parts = sid.dropFirst(7).split(separator: "|", maxSplits: 2).map(String.init)
                        if parts.count == 3, let tab = UUID(uuidString: parts[0]) {
                            t = store.reattachCodex(tab: tab, host: parts[1], cwd: parts[2])
                        } else { t = nil }
                    } else if sid.hasPrefix("worker:") {
                        // a session on a worker: reattach (if it has ended, the tab says so)
                        let parts = sid.dropFirst(7).split(separator: "|", maxSplits: 2).map(String.init)
                        t = parts.count == 3 ? store.newWorkerTab(worker: parts[0], session: parts[1], cwd: parts[2]) : nil
                    } else if sid.hasPrefix("cloudsh:") {
                        // a shell in a cloud sandbox: a new one there
                        let parts = sid.dropFirst(8).split(separator: "|", maxSplits: 2).map(String.init)
                        t = parts.count == 3 ? store.newCloudShell(sandbox: parts[0], name: parts[1], cwd: parts[2]) : nil
                    } else if sid.hasPrefix("cloud:") {
                        // a cloud sandbox's terminal: reconnect (if the sandbox is gone, the tab says so)
                        let parts = sid.dropFirst(6).split(separator: "|", maxSplits: 2).map(String.init)
                        t = parts.count == 3 ? store.newCloudTab(sandbox: parts[0], name: parts[1], cwd: parts[2]) : nil
                    } else if sid.hasPrefix("agy:") {
                        let cwd = String(sid.dropFirst(4))
                        t = store.newAgy(in: FileManager.default.fileExists(atPath: cwd) ? cwd : folder, origin: .restore)
                    } else if sid.hasPrefix("codex:") {
                        let cwd = String(sid.dropFirst(6))
                        t = store.newCodex(in: FileManager.default.fileExists(atPath: cwd) ? cwd : folder, resumeLast: true, origin: .restore)
                    } else if sid.hasPrefix("shell:") {
                        let cwd = String(sid.dropFirst(6))
                        t = store.newShell(in: FileManager.default.fileExists(atPath: cwd) ? cwd : folder)
                    } else {
                        // never a session another window already shows: a tab lives in one window
                        t = mine.first { $0.sessionId == sid && !used.contains($0.id) && !StudioControl.shared.isOpen($0.id, elsewhereThan: self) }
                    }
                    if let t, sid == sel, selected == nil { selected = t }
                    return t
                }
                ts.forEach { used.insert($0.id) }
                // an empty pane comes back empty only when empty panes are kept (Settings → Sessions); otherwise
                // it is dropped, and the panes beside it take the room
                if ts.isEmpty, Pref.bool(Pref.autoCloseEmptyPanes, default: true) { return nil }
                let g = GroupNode(tabIds: ts.map(\.id), selection: (selected ?? ts.first).map { "t:\($0.id)" })
                if isActive { active = g.id }
                return .group(g)
            case .split(let horizontal, let fractions, let children):
                let built = zip(children, fractions).compactMap { c, f in build(c).map { ($0, CGFloat(f)) } }
                if built.isEmpty { return nil }
                if built.count == 1 { return built[0].0 }
                let box = SplitBox(axis: horizontal ? .horizontal : .vertical, children: built.map(\.0))
                let total = built.map(\.1).reduce(0, +)
                box.fractions = built.map { total > 0 ? $0.1 / total : 1 / CGFloat(built.count) }
                return .split(box)
            }
        }

        // every pane empty (all its sessions gone): start from one pane, which the leftovers below fill
        guard let node = build(saved) ?? (Pref.bool(Pref.autoCloseEmptyPanes, default: true) ? .group(GroupNode(tabIds: [], selection: nil)) : nil)
        else { return false }
        root = node
        // this project's sessions that were restored but missing from the saved layout go into the first group
        // (only this project's: a window on ~ must not take every project's sessions, nor another window's tabs)
        let leftovers = store.terminals(in: folder).filter {
            !used.contains($0.id) && $0.sessionId != nil && $0.isAgent && projectRoot($0.cwd) == folder
                && !StudioControl.shared.isOpen($0.id, elsewhereThan: self)
        }
        if let g = root.groups.first {
            g.tabIds += leftovers.map(\.id)
            if g.selection == nil, let first = g.tabIds.first { g.selection = "t:\(first)" }
        }
        activeGroupId = active ?? root.groups.first?.id ?? activeGroupId
        return true
    }

    private func detach(_ id: UUID, from g: GroupNode) {
        let idx = g.tabIds.firstIndex(of: id) ?? 0
        g.tabIds.removeAll { $0 == id }
        if g.selection == "t:\(id)" {
            g.selection = g.tabIds.isEmpty ? nil : "t:\(g.tabIds[min(idx, g.tabIds.count - 1)])"
        }
        // A pane left with no tabs closes by itself (Settings → Sessions, on by default) and the pane beside it
        // becomes the active one. The window's last pane always stays.
        if g.tabIds.isEmpty, groups.count > 1, Pref.bool(Pref.autoCloseEmptyPanes, default: true) {
            let near = siblingGroup(of: g)
            let wasActive = activeGroupId == g.id
            remove(g)
            if wasActive, let near { activeGroupId = near.id }
        }
    }

    /// Put `g` next to `target` on the `zone` side, reusing the parent split when it runs the same way.
    private func insert(_ g: GroupNode, beside target: GroupNode, zone: DropZone) {
        guard let axis = zone.axis else { return }
        let new = LayoutNode.group(g)
        if let (parent, i) = parent(of: target.id), parent.axis == axis {
            let half = parent.fractions[i] / 2
            parent.fractions[i] = half
            let at = zone.before ? i : i + 1
            parent.children.insert(new, at: at)
            parent.fractions.insert(half, at: at)
        } else {
            let box = SplitBox(axis: axis, children: zone.before ? [new, .group(target)] : [.group(target), new])
            replace(target.id, with: .split(box))
        }
    }

    private func remove(_ g: GroupNode) {
        guard let (parent, i) = parent(of: g.id) else { return }
        parent.children.remove(at: i)
        let removed = parent.fractions.remove(at: i)
        let rest = parent.fractions.reduce(0, +)
        parent.fractions = parent.fractions.map { rest > 0 ? $0 / rest : 1 / CGFloat(parent.fractions.count) }
        _ = removed
        if parent.children.count == 1 { replace(parent.id, with: parent.children[0]) }
        if activeGroupId == g.id { activeGroupId = groups.first?.id ?? activeGroupId }
    }

    private func parent(of id: UUID) -> (SplitBox, Int)? {
        func search(_ n: LayoutNode) -> (SplitBox, Int)? {
            guard case .split(let box) = n else { return nil }
            if let i = box.children.firstIndex(where: { $0.id == id }) { return (box, i) }
            for c in box.children { if let r = search(c) { return r } }
            return nil
        }
        return search(root)
    }

    private func replace(_ id: UUID, with node: LayoutNode) {
        if root.id == id { root = node; return }
        if let (parent, i) = parent(of: id) { parent.children[i] = node }
    }

    // MARK: Focus follows clicks

    /// Clicking into a group's terminal makes that group active (the terminal view eats the click otherwise).
    private func watchClicks() {
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            guard let self else { return event }
            for g in self.groups {
                guard let v = self.selectedTerminal(in: g)?.view, v.window === event.window else { continue }
                if v.bounds.contains(v.convert(event.locationInWindow, from: nil)) {
                    self.activate(g)
                    break
                }
            }
            return event
        }
    }
}

func pickFolder(prompt: String, startingAt: String? = nil) -> String? {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.prompt = prompt
    if let s = startingAt { panel.directoryURL = URL(fileURLWithPath: s) }
    return panel.runModal() == .OK ? panel.url?.path : nil
}
