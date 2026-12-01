import AppKit
import Combine

/// The menu bar item: how many of Studio's sessions are working, and how many are waiting for you (blocked on
/// a permission or question, or finished while you were looking elsewhere: the ⌘J queue). Its menu lists them;
/// picking one opens it. Settings → Appearance turns it off.
@MainActor
final class MenuBarStatus: NSObject, NSMenuDelegate {
    static let shared = MenuBarStatus()
    static let pref = "menuBarStatus"   // Bool, default true

    private weak var store: SessionStore?
    private var item: NSStatusItem?
    private var bag = Set<AnyCancellable>()
    private var updateQueued = false
    private var shown: [Int]?

    func start(store: SessionStore) {
        self.store = store
        store.objectWillChange.sink { [weak self] _ in self?.queueUpdate() }.store(in: &bag)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .sink { [weak self] _ in DispatchQueue.main.async { self?.queueUpdate() } }.store(in: &bag)
        queueUpdate()
    }

    /// The store announces a change before it happens, often several times in a row: read it once, afterwards.
    private func queueUpdate() {
        guard !updateQueued else { return }
        updateQueued = true
        DispatchQueue.main.async { [weak self] in
            self?.updateQueued = false
            self?.update()
        }
    }

    private var working: [ActiveItem] {
        (store?.allActiveItems ?? []).filter { $0.inApp && ($0.status == .working || $0.status == .shell) }
    }
    private var waiting: [ActiveItem] { store?.nextUp ?? [] }

    private func update() {
        guard Pref.bool(Self.pref, default: true) else {
            if let item { NSStatusBar.system.removeStatusItem(item) }
            item = nil; shown = nil
            return
        }
        if item == nil {
            let i = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            let menu = NSMenu()
            menu.delegate = self
            i.menu = menu
            item = i
        }
        let counts = [working.count, waiting.count]
        guard counts != shown, let button = item?.button else { return }
        shown = counts
        button.image = Self.image(working: counts[0], waiting: counts[1])
        let w = counts[0] == 1 ? "1 session working" : "\(counts[0]) sessions working"
        button.toolTip = "Studio: \(w), \(counts[1]) waiting for you"
        button.setAccessibilityLabel(button.toolTip)
    }

    /// Sparkles and a count for working, a raised hand and a count for waiting; a part at zero is left out,
    /// and with nothing going on it is just the sparkles. A template image, so the menu bar colors it.
    private static func image(working: Int, waiting: Int) -> NSImage {
        var parts: [(symbol: String, count: Int?)] = []
        if working > 0 { parts.append(("sparkles", working)) }
        if waiting > 0 { parts.append(("hand.raised.fill", waiting)) }
        if parts.isEmpty { parts = [("sparkles", nil)] }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .medium), .foregroundColor: NSColor.black]
        let config = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .medium)
        let drawn = parts.map { p -> (NSImage?, NSAttributedString?) in
            (NSImage(systemSymbolName: p.symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config),
             p.count.map { NSAttributedString(string: "\($0)", attributes: attrs) })
        }
        let (gap, partGap, height): (CGFloat, CGFloat, CGFloat) = (3, 8, 18)
        var width: CGFloat = 0
        for (i, d) in drawn.enumerated() {
            if i > 0 { width += partGap }
            width += d.0?.size.width ?? 0
            if let t = d.1 { width += gap + ceil(t.size().width) }
        }
        let image = NSImage(size: NSSize(width: ceil(width), height: height), flipped: false) { _ in
            var x: CGFloat = 0
            for (i, d) in drawn.enumerated() {
                if i > 0 { x += partGap }
                if let s = d.0 {
                    s.draw(in: NSRect(x: x, y: ((height - s.size.height) / 2).rounded(), width: s.size.width, height: s.size.height))
                    x += s.size.width
                }
                if let t = d.1 {
                    let size = t.size()
                    t.draw(at: NSPoint(x: x + gap, y: ((height - size.height) / 2).rounded()))
                    x += gap + ceil(size.width)
                }
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let (waiting, working) = (waiting, working)
        if !waiting.isEmpty {
            menu.addItem(.sectionHeader(title: "Waiting for you"))
            for s in waiting { menu.addItem(row(s, symbol: s.status == .waiting ? "hand.raised.fill" : "checkmark.circle")) }
        }
        if !working.isEmpty {
            menu.addItem(.sectionHeader(title: "Working"))
            for s in working { menu.addItem(row(s, symbol: s.activity?.symbol ?? "sparkles")) }
        }
        if waiting.isEmpty && working.isEmpty {
            let none = NSMenuItem(title: "No sessions working or waiting", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        menu.addItem(.separator())
        let open = NSMenuItem(title: "Open Studio", action: #selector(openStudio), keyEquivalent: "")
        open.target = self
        menu.addItem(open)
        menu.addItem(NSMenuItem(title: "Quit Studio", action: #selector(NSApplication.terminate(_:)), keyEquivalent: ""))
    }

    private func row(_ s: ActiveItem, symbol: String) -> NSMenuItem {
        let title = s.title.replacingOccurrences(of: "\n", with: " ")
        let short = title.count > 60 ? title.prefix(60) + "…" : title
        let i = NSMenuItem(title: "\(short)  ·  \(projectName(for: s.cwd))", action: #selector(openSession(_:)), keyEquivalent: "")
        i.target = self
        i.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        i.representedObject = s
        return i
    }

    @objc private func openSession(_ sender: NSMenuItem) {
        NSApp.activate(ignoringOtherApps: true)
        guard let s = sender.representedObject as? ActiveItem else { return }
        if let sid = s.sessionId { store?.reveal(sessionId: sid, cwd: s.cwd) }
        else { StudioControl.shared.openWindow?(projectRoot(s.cwd)) }   // a worker's session: its project window
    }

    @objc private func openStudio() { NSApp.activate(ignoringOtherApps: true) }
}
