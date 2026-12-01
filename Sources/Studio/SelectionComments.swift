import AppKit
import SwiftUI

// Commenting on part of a reply, in the native view.
//
// Select some of what the agent wrote, right-click, Comment…: a small box opens at the selection, and what
// you write there is kept with the quote above the input. The next message you send carries every comment,
// each under the text it is about, so "this part is wrong" doesn't need retyping what "this part" was.
//
// SwiftUI's selectable text is a text field whose selection lives in the window's field editor (an
// NSTextView), with the field as its delegate. That is where the selected text and its place on screen are
// read from, and its context menu is the one the Comment… item is added to as it opens.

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
    private var popover: NSPopover?

    /// What is selected in a native view's transcript right now.
    struct Selection {
        let text: String
        let chat: NativeChat
        /// The field the text is in, and where in it the selection is: the comment box points there.
        let view: NSView
        let rect: NSRect
    }

    func start() {
        NotificationCenter.default.addObserver(self, selector: #selector(menuOpening(_:)), name: NSMenu.didBeginTrackingNotification, object: nil)
    }

    func selection(in window: NSWindow?) -> Selection? {
        guard let window, let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
              let field = editor.delegate as? NSView, !(field is NSSearchField) else { return nil }
        let range = editor.selectedRange()
        guard range.length > 0, let text = (editor.string as NSString?)?.substring(with: range),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        // the conversation whose transcript the field is in
        let center = field.convert(NSPoint(x: field.bounds.midX, y: field.bounds.midY), to: nil)
        guard let chat = anchors(in: window.contentView).first(where: { $0.convert($0.bounds, to: nil).contains(center) })?.chat else { return nil }
        var rect = window.convertFromScreen(editor.firstRect(forCharacterRange: range, actualRange: nil))
        rect = field.convert(rect, from: nil)
        if rect.isEmpty || !field.bounds.intersects(rect) { rect = field.bounds }
        return Selection(text: text, chat: chat, view: field, rect: rect)
    }

    private func anchors(in view: NSView?) -> [ChatAnchor.View] {
        guard let view else { return [] }
        return (view as? ChatAnchor.View).map { [$0] } ?? view.subviews.flatMap(anchors(in:))
    }

    /// A menu is about to show. If it is the context menu of a selection in a transcript, Comment… goes first.
    @objc private func menuOpening(_ n: Notification) {
        guard let menu = n.object as? NSMenu, menu.supermenu == nil, menu !== NSApp.mainMenu,
              let event = NSApp.currentEvent,
              event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)),
              !menu.items.contains(where: { $0.action == #selector(commentFromMenu(_:)) }),
              let sel = selection(in: event.window) else { return }
        let item = NSMenuItem(title: "Comment…", action: #selector(commentFromMenu(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = Box(sel)
        item.image = NSImage(systemSymbolName: "text.bubble", accessibilityDescription: nil)
        menu.insertItem(item, at: 0)
        menu.insertItem(.separator(), at: 1)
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

    private func open(_ sel: Selection) {
        popover?.close()
        let p = NSPopover()
        p.behavior = .transient   // a click elsewhere puts it away
        p.animates = true
        p.contentViewController = NSHostingController(rootView: CommentEditor(quote: sel.text, onAdd: { [weak self, weak chat = sel.chat] note in
            chat?.comments.append(ChatComment(quote: sel.text, note: note))
            self?.popover?.close()
            // back to the input: the comment goes out with the next message
            if let input = chat?.inputView { input.window?.makeFirstResponder(input) }
        }, onCancel: { [weak self] in self?.popover?.close() }))
        popover = p
        p.show(relativeTo: sel.rect, of: sel.view, preferredEdge: .maxY)
    }
}

/// The floating box: the quoted text, and room to say something about it.
private struct CommentEditor: View {
    let quote: String
    let onAdd: (String) -> Void
    let onCancel: () -> Void
    @State private var note = ""
    @FocusState private var focused: Bool

    private var trimmed: String { note.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 1).fill(SwiftUI.Color(nsColor: Theme.accent)).frame(width: 2)
                Text(quote).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .fixedSize(horizontal: false, vertical: true)
            TextField("Comment on this…", text: $note, axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 13)).lineLimit(1...8)
                .focused($focused)
                .onSubmit { if !trimmed.isEmpty { onAdd(trimmed) } }
            HStack(spacing: 8) {
                Text("Sent with your next message").font(.system(size: 11)).foregroundStyle(.tertiary)
                Spacer()
                Button("Cancel") { onCancel() }.keyboardShortcut(.cancelAction)
                Button("Add Comment") { onAdd(trimmed) }.keyboardShortcut(.defaultAction).disabled(trimmed.isEmpty)
            }
        }
        .padding(14)
        .frame(width: 340)
        .onAppear { focused = true }
    }
}

/// The comments waiting to be sent, above the input: the quote, what was said, and a way to drop one.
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
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(TUIColor.promptBand)
            }
        }
        .font(.system(size: size - 1, design: .monospaced))
        .padding(.horizontal, 16).padding(.top, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
