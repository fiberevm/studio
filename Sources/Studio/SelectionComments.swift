import AppKit
import SwiftUI

// Commenting on part of a reply, in the native view.
//
// Select some of what the agent wrote and a Comment button appears over the selection (right-click offers
// the same, and so does Session → Comment on Selection). It opens a small box at the selection, and what you
// write there is kept with the quote at the top of the prompt bar. The next message you send carries every
// comment, each under the text it is about, so "this part is wrong" doesn't need retyping what "this part" was.
//
// SwiftUI's selectable text is a text field whose selection lives in the window's field editor (an
// NSTextView), with the field as its delegate. That is where the selected text and its place on screen are
// read from. The button and the box are small borderless windows attached to the session's window, drawn in
// the theme like the prompt bar.

struct ChatComment: Identifiable, Equatable {
    let id = UUID()
    /// The text of the reply the comment is about.
    let quote: String
    var note: String
}

extension Array where Element == ChatComment {
    /// The comments as they are sent: each quote, then what was said about it.
    var asPrompt: String {
        map { c in
            c.quote.split(separator: "\n", omittingEmptySubsequences: false).map { "> " + $0 }.joined(separator: "\n") + "\n" + c.note
        }.joined(separator: "\n\n")
    }
}

/// Marks a native view's transcript in the window, so a selection can be traced back to its conversation.
struct ChatAnchor: NSViewRepresentable {
    let chat: NativeChat
    final class View: NSView { weak var chat: NativeChat? }
    func makeNSView(context: Context) -> View { let v = View(); v.chat = chat; return v }
    func updateNSView(_ v: View, context: Context) { v.chat = chat }
}

@MainActor
final class SelectionComments: NSObject {
    static let shared = SelectionComments()
    /// The Comment button over a selection, and the selection it is for.
    private var button: FloatingPanel?
    private var buttonSelection: Selection?
    /// The box a comment is written in.
    private var editor: FloatingPanel?
    private var refreshQueued = false

    /// What is selected in a native view's transcript right now.
    struct Selection {
        let text: String
        let chat: NativeChat
        let window: NSWindow
        /// Where the selection's first line and its last character are, and the transcript they are in
        /// (all in screen coordinates): the button and the box are placed against these.
        let start: NSRect
        let end: NSRect
        let pane: NSRect
    }

    func start() {
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(menuOpening(_:)), name: NSMenu.didBeginTrackingNotification, object: nil)
        nc.addObserver(self, selector: #selector(selectionChanged(_:)), name: NSTextView.didChangeSelectionNotification, object: nil)
        nc.addObserver(self, selector: #selector(windowChanged(_:)), name: NSWindow.didResizeNotification, object: nil)
        nc.addObserver(self, selector: #selector(windowChanged(_:)), name: NSWindow.willCloseNotification, object: nil)
        NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .leftMouseUp, .scrollWheel, .keyDown]) { [weak self] e in
            MainActor.assumeIsolated { self?.saw(e) }
            return e
        }
    }

    func selection(in window: NSWindow?) -> Selection? {
        guard let window, let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
              let field = editor.delegate as? NSView, !(field is NSSearchField) else { return nil }
        let range = editor.selectedRange()
        guard range.length > 0, let text = (editor.string as NSString?)?.substring(with: range),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        // the conversation whose transcript the field is in
        let center = field.convert(NSPoint(x: field.bounds.midX, y: field.bounds.midY), to: nil)
        guard let anchor = anchors(in: window.contentView).first(where: { $0.convert($0.bounds, to: nil).contains(center) }),
              let chat = anchor.chat else { return nil }
        let onScreen = window.convertToScreen(field.convert(field.bounds, to: nil))
        var start = editor.firstRect(forCharacterRange: range, actualRange: nil)
        var end = editor.firstRect(forCharacterRange: NSRange(location: NSMaxRange(range) - 1, length: 1), actualRange: nil)
        if start.isEmpty { start = onScreen }
        if end.isEmpty { end = start }
        return Selection(text: text, chat: chat, window: window, start: start, end: end,
                         pane: window.convertToScreen(anchor.convert(anchor.bounds, to: nil)))
    }

    private func anchors(in view: NSView?) -> [ChatAnchor.View] {
        guard let view else { return [] }
        return (view as? ChatAnchor.View).map { [$0] } ?? view.subviews.flatMap(anchors(in:))
    }

    // MARK: The Comment button

    /// The selection in some text view changed. While the mouse is down it is still being dragged out: the
    /// button waits for the drag to end (the run loop leaving its tracking mode, or the mouse coming up).
    @objc private func selectionChanged(_ n: Notification) {
        guard let tv = n.object as? NSTextView, tv.isFieldEditor, tv.window !== editor else { return }
        if NSEvent.pressedMouseButtons == 0 { refreshButton(in: tv.window); return }
        hideButton()
        guard !refreshQueued else { return }
        refreshQueued = true
        let window = tv.window
        RunLoop.main.perform(inModes: [.default]) {
            MainActor.assumeIsolated {
                self.refreshQueued = false
                if NSEvent.pressedMouseButtons == 0 { self.refreshButton(in: window) }
            }
        }
    }

    private func saw(_ e: NSEvent) {
        switch e.type {
        case .leftMouseDown, .rightMouseDown:
            // a click outside the comment box puts it away
            if let ed = editor, e.window !== ed { closeEditor() }
        case .leftMouseUp:
            guard e.window !== button, e.window !== editor else { return }
            let window = e.window
            DispatchQueue.main.async { self.refreshButton(in: window) }   // once the click has been handled
        case .scrollWheel:
            hideButton()   // the text moved out from under it
        case .keyDown:
            if button != nil, e.window !== editor { DispatchQueue.main.async { self.refreshButton(in: e.window) } }
        default: break
        }
    }

    @objc private func windowChanged(_ n: Notification) {
        guard let w = n.object as? NSWindow else { return }
        if w === button?.parent { hideButton() }
        if w === editor?.parent { closeEditor() }
    }

    /// Show the button over what is selected in `window`'s transcript, or take it away when nothing is.
    private func refreshButton(in window: NSWindow?) {
        guard editor == nil, let sel = selection(in: window) else { hideButton(); return }
        if let b = button, let old = buttonSelection, old.text == sel.text, old.start == sel.start, b.parent === sel.window { return }
        hideButton()
        let p = FloatingPanel(keyable: false, CommentButton { [weak self] in
            guard let self, let sel = self.buttonSelection else { return }
            self.open(sel)
        })
        let size = p.frame.size, gap: CGFloat = 6
        // above the first line of the selection; below its end when that line is at (or past) the top of the pane
        var y = sel.start.maxY + gap
        if y + size.height > sel.pane.maxY { y = sel.end.minY - gap - size.height }
        y = min(max(y, sel.pane.minY + gap), sel.pane.maxY - size.height - gap)
        let x = min(max(sel.start.minX, sel.pane.minX + gap), sel.pane.maxX - size.width - gap)
        p.setFrameOrigin(NSPoint(x: x, y: y))
        sel.window.addChildWindow(p, ordered: .above)
        button = p
        buttonSelection = sel
    }

    private func hideButton() {
        guard let b = button else { return }
        b.parent?.removeChildWindow(b)
        b.orderOut(nil)
        button = nil
        buttonSelection = nil
    }

    // MARK: The context menu

    /// A menu is about to show. If it is the context menu of a selection in a transcript, it becomes Studio's
    /// own: Comment… and Copy, in place of the system's text-field menu.
    @objc private func menuOpening(_ n: Notification) {
        guard let menu = n.object as? NSMenu, menu.supermenu == nil, menu !== NSApp.mainMenu,
              let event = NSApp.currentEvent,
              event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)),
              !menu.items.contains(where: { $0.action == #selector(commentFromMenu(_:)) }),
              let sel = selection(in: event.window) else { return }
        hideButton()
        menu.removeAllItems()
        let item = NSMenuItem(title: "Comment…", action: #selector(commentFromMenu(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = Box(sel)
        item.image = NSImage(systemSymbolName: "text.bubble", accessibilityDescription: nil)
        menu.addItem(item)
        let copy = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "")   // the field editor's
        copy.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        menu.addItem(copy)
    }

    private final class Box: NSObject {
        let selection: Selection
        init(_ s: Selection) { selection = s }
    }

    @objc private func commentFromMenu(_ item: NSMenuItem) {
        guard let box = item.representedObject as? Box else { return }
        open(box.selection)
    }

    /// Session → Comment on Selection: the same box, for whatever is selected in the front window.
    /// False when nothing in a transcript is selected.
    @discardableResult
    func commentOnSelection() -> Bool {
        guard let sel = selection(in: NSApp.keyWindow) else { return false }
        open(sel)
        return true
    }

    // MARK: The comment box

    private func open(_ sel: Selection) {
        hideButton()
        closeEditor()
        let p = FloatingPanel(keyable: true, CommentEditor(quote: sel.text, onAdd: { [weak self, weak chat = sel.chat] note in
            chat?.comments.append(ChatComment(quote: sel.text, note: note))
            self?.closeEditor()
            // back to the input: the comment goes out with the next message
            if let input = chat?.inputView { input.window?.makeKeyAndOrderFront(nil); input.window?.makeFirstResponder(input) }
        }, onCancel: { [weak self] in
            self?.closeEditor()
            sel.window.makeKeyAndOrderFront(nil)
        }))
        let size = p.frame.size, gap: CGFloat = 8
        let screen = sel.window.screen?.visibleFrame ?? sel.pane
        // under the selection, growing down as the comment gets longer; above it when there is no room below
        var top = sel.end.minY - gap
        if top - size.height < screen.minY + gap { top = min(sel.start.maxY + gap + size.height, screen.maxY - gap) }
        let x = min(max(sel.start.minX, sel.pane.minX + gap), max(sel.pane.minX + gap, sel.pane.maxX - size.width - gap))
        p.setFrameTopLeftPoint(NSPoint(x: x, y: top))
        sel.window.addChildWindow(p, ordered: .above)
        p.makeKey()
        editor = p
    }

    private func closeEditor() {
        guard let e = editor else { return }
        editor = nil
        e.parent?.removeChildWindow(e)
        e.orderOut(nil)
    }
}

/// A small borderless window for a piece of SwiftUI, attached to a session's window: it is as large as its
/// content, and keeps its top left corner where it was put when the content grows.
private final class FloatingPanel: NSPanel {
    private let keyable: Bool
    override var canBecomeKey: Bool { keyable }
    override var canBecomeMain: Bool { false }

    init<V: View>(keyable: Bool, _ content: V) {
        self.keyable = keyable
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        let host = NSHostingView(rootView: content.fixedSize().background(SizeReader { [weak self] in self?.fit($0) }))
        setContentSize(host.fittingSize)
        contentView = host
    }

    private func fit(_ size: CGSize) {
        guard size.width > 0, size.height > 0, size != frame.size else { return }
        let topLeft = NSPoint(x: frame.minX, y: frame.maxY)
        setContentSize(size)
        setFrameTopLeftPoint(topLeft)
        invalidateShadow()
    }
}

/// Reports the size its view is laid out at, now and whenever it changes.
private struct SizeReader: View {
    let report: (CGSize) -> Void
    var body: some View {
        GeometryReader { g in
            SwiftUI.Color.clear.onChange(of: g.size, initial: true) { _, s in report(s) }
        }
    }
}

/// The button over a selection.
private struct CommentButton: View {
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Label("Comment", systemImage: "text.bubble")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(TUIColor.fg)
                .padding(.horizontal, 11).padding(.vertical, 6)
                .background(Capsule().fill(TUIColor.card))
                .background(Capsule().fill(TUIColor.fg.opacity(hover ? 0.10 : 0)))
                .overlay(Capsule().strokeBorder(TUIColor.cardBorder))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("Comment on the selected text")
    }
}

/// The box a comment is written in, drawn like the prompt bar: the quoted text, and room to say something
/// about it. ↵ adds the comment, ⌥↵ starts a new line, esc puts the box away.
private struct CommentEditor: View {
    let quote: String
    let onAdd: (String) -> Void
    let onCancel: () -> Void
    @State private var note = ""
    @FocusState private var focused: Bool

    private var trimmed: String { note.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 9) {
                RoundedRectangle(cornerRadius: 1).fill(SwiftUI.Color(nsColor: Theme.accent)).frame(width: 2)
                Text(quote).font(.system(size: 12)).foregroundStyle(TUIColor.dim).lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .fixedSize(horizontal: false, vertical: true)
            TextField("", text: $note, axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 13)).lineLimit(1...8)
                .foregroundStyle(TUIColor.fg)
                .tint(SwiftUI.Color(nsColor: Theme.accent))
                .focused($focused)
                .onSubmit { if !trimmed.isEmpty { onAdd(trimmed) } }
                // the placeholder in the theme's own dim text (the system's is drawn for the system's colors)
                .overlay(alignment: .topLeading) {
                    if note.isEmpty {
                        Text("Comment on this…").font(.system(size: 13)).foregroundStyle(TUIColor.fg.opacity(0.38)).allowsHitTesting(false)
                    }
                }
            HStack(spacing: 6) {
                Text("Sent with your next message").font(.system(size: 11)).foregroundStyle(TUIColor.fg.opacity(0.4))
                Spacer(minLength: 12)
                Button("Cancel") { onCancel() }
                    .buttonStyle(CommentBoxButton(filled: false))
                    .keyboardShortcut(.cancelAction)
                Button("Comment") { onAdd(trimmed) }
                    .buttonStyle(CommentBoxButton(filled: true))
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmed.isEmpty)
            }
        }
        .padding(14)
        .frame(width: 360)
        .background(shape.fill(TUIColor.card))
        .overlay(shape.strokeBorder(TUIColor.cardBorder))
        .onAppear { focused = true }
    }
}

/// The comment box's buttons, in the theme: the main one filled like Send, the other plain.
private struct CommentBoxButton: ButtonStyle {
    let filled: Bool
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        let bg = SwiftUI.Color(nsColor: Theme.background)
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(filled ? bg : TUIColor.fg.opacity(0.75))
            .padding(.horizontal, 11).padding(.vertical, 5)
            .background(Capsule().fill(filled ? TUIColor.fg.opacity(enabled ? (configuration.isPressed ? 0.75 : 0.92) : 0.25)
                                              : TUIColor.fg.opacity(configuration.isPressed ? 0.14 : 0.07)))
            .contentShape(Capsule())
    }
}

/// The comments waiting to be sent, at the top of the prompt bar: the quote, what was said, and a way to drop one.
struct PendingComments: View {
    @ObservedObject var chat: NativeChat
    let size: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(chat.comments) { c in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "text.bubble").font(.system(size: size - 2)).foregroundStyle(TUIColor.dim).padding(.top, 2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(c.quote.replacingOccurrences(of: "\n", with: " ")).lineLimit(1).truncationMode(.tail).foregroundStyle(TUIColor.dim)
                        Text(c.note).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Button { chat.comments.removeAll { $0.id == c.id } } label: {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).foregroundStyle(TUIColor.dim)
                            .frame(width: 16, height: 16).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).help("Remove this comment")
                }
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(TUIColor.tint))
            }
        }
        .font(.system(size: size - 1))
        .padding(.horizontal, 10).padding(.top, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
