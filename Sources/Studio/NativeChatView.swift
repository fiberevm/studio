import SwiftUI
import AppKit

/// The native view's colors, taken from the theme (its foreground, background and ANSI palette) so it follows
/// theme changes.
@MainActor enum TUIColor {
    private static func ansi(_ i: Int) -> SwiftUI.Color { SwiftUI.Color(nsColor: Theme.current.ansi[i]) }
    static var fg: SwiftUI.Color { SwiftUI.Color(nsColor: Theme.foreground) }
    static var dim: SwiftUI.Color { fg.opacity(0.6) }                 // secondary text
    static var success: SwiftUI.Color { ansi(10) }
    static var error: SwiftUI.Color { ansi(9) }
    static var warning: SwiftUI.Color { ansi(11) }
    static var code: SwiftUI.Color { ansi(12) }                       // `inline code`
    static var claude: SwiftUI.Color { ClaudeSpinner.orange }
    /// A quiet fill: your message's bubble, code blocks, a tool's output.
    static var tint: SwiftUI.Color { fg.opacity(Theme.current.isLight ? 0.06 : 0.08) }
    /// The prompt bar: the background lifted a step toward the text color, opaque so the conversation
    /// scrolling under it doesn't show through.
    static var card: SwiftUI.Color {
        SwiftUI.Color(nsColor: Theme.background.blended(withFraction: Theme.current.isLight ? 0.0 : 0.07, of: Theme.foreground) ?? Theme.background)
    }
    static var cardBorder: SwiftUI.Color { fg.opacity(Theme.current.isLight ? 0.14 : 0.12) }
}

/// The widest the conversation and the prompt bar get: a readable line length, centered in a wide pane.
private let chatColumn: CGFloat = 780

/// Opens an image full size (a modal over the window).
private struct ZoomImageKey: EnvironmentKey { static let defaultValue: (ChatImage) -> Void = { _ in } }
extension EnvironmentValues {
    var zoomImage: (ChatImage) -> Void {
        get { self[ZoomImageKey.self] }
        set { self[ZoomImageKey.self] = newValue }
    }
}

/// Studio's own rendering of a conversation, as a chat: a centered column in the system font, your messages
/// in bubbles on the right, the agent's answers as plain prose on the left, and the tool calls in between
/// folded into a work log that collapses to one line once the answer is in. Approvals sit inline; images
/// show as thumbnails that open full size. The prompt bar floats over the bottom of the conversation: a
/// rounded card with the text on top and the permission mode, model and Send underneath.
struct NativeChatView: View {
    @ObservedObject var chat: NativeChat
    @EnvironmentObject var model: ProjectModel
    @State private var draft = ""
    @State private var inputHeight: CGFloat = 20
    @State private var zoomed: ChatImage?

    /// Proportional text reads a little smaller than the terminal font at the same size.
    private var size: CGFloat { model.store.fontSize + 1 }
    private var background: SwiftUI.Color { SwiftUI.Color(nsColor: Theme.background) }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 26) {
                    ForEach(turns) { turn in
                        TurnView(turn: turn, chat: chat, size: size, live: turn.id == turns.last?.id && chat.busy)
                            .id(turn.id)
                    }
                    SwiftUI.Color.clear.frame(height: 1).id("bottom")
                }
                .frame(maxWidth: chatColumn, alignment: .leading)
                .padding(.horizontal, 24).padding(.top, 22).padding(.bottom, 4)
                .frame(maxWidth: .infinity)
            }
            .background(ChatAnchor(chat: chat))   // so a selection in here is known to be this conversation's
            // the prompt bar floats: the conversation scrolls under it and ends above it
            .safeAreaInset(edge: .bottom, spacing: 0) { composer }
            .onChange(of: chat.items.count) { _, _ in withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo("bottom", anchor: .bottom) } }
            .onChange(of: chat.streaming) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
        }
        .font(.system(size: size))
        .foregroundStyle(TUIColor.fg)
        .background(background)
        .environment(\.zoomImage) { zoomed = $0 }
        .overlay {
            // An image at full size, over the conversation: a click anywhere outside it (or esc) puts it away.
            if let image = zoomed {
                ZStack {
                    SwiftUI.Color.black.opacity(0.6)
                        .contentShape(Rectangle())
                        .onTapGesture { zoomed = nil }
                    ImageModal(image: image, all: chat.items.flatMap(\.images), show: { zoomed = $0 }) { zoomed = nil }
                        .shadow(color: .black.opacity(0.4), radius: 24, y: 8)
                        .padding(24)
                }
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: zoomed?.id)
    }

    // MARK: Turns

    /// A prompt and everything Claude did for it.
    struct Turn: Identifiable {
        let id: String
        var prompt: ChatItem?
        var work: [ChatItem] = []        // tool calls, permissions and in-between remarks
        var answer: [ChatItem] = []      // the text after the last tool call: the summary
        var end: ChatItem?               // the result note (duration)
    }

    private var turns: [Turn] {
        var out: [Turn] = []
        var cur = Turn(id: "start")
        func flush() {
            // the answer is the trailing run of text; earlier text is part of the work
            if let lastWork = cur.work.lastIndex(where: { if case .text = $0.kind { return false }; return true }) {
                cur.answer = Array(cur.work[(lastWork + 1)...])
                cur.work = Array(cur.work[...lastWork])
            } else {
                cur.answer = cur.work
                cur.work = []
            }
            if cur.prompt != nil || !cur.answer.isEmpty || !cur.work.isEmpty { out.append(cur) }
        }
        for item in chat.items {
            switch item.kind {
            case .user:
                flush()
                cur = Turn(id: item.id, prompt: item)
            case .note:
                cur.end = item
            default:
                cur.work.append(item)
            }
        }
        flush()
        return out
    }

    // MARK: Prompt bar

    /// A rounded card floating over the bottom of the conversation: comments waiting to be sent, the text
    /// (growing to more lines as you type), then a row with the permission mode and model on the left and
    /// the elapsed time and Send (Stop while the agent works) on the right.
    private var composer: some View {
        let font = NSFont.systemFont(ofSize: size)
        let line = ceil(NSLayoutManager().defaultLineHeight(for: font)) + 2   // + the text view's 1pt insets
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        return VStack(alignment: .leading, spacing: 0) {
            if !chat.comments.isEmpty { PendingComments(chat: chat, size: size) }
            ChatInput(text: $draft, height: $inputHeight, fontSize: size,
                      placeholder: chat.exited ? "Session ended — ⌘/ to switch back to the terminal"
                                               : chat.busy ? "Queue a follow-up…" : "Ask \(chat.agent == .claude ? "Claude" : chat.agent.name) anything…",
                      onSubmit: send, onEscape: { chat.interrupt() }, register: { chat.inputView = $0 })
                .frame(height: min(max(inputHeight, line), 240))
                .padding(.horizontal, 16).padding(.top, 14)
            HStack(spacing: 12) {
                Menu {
                    ForEach(chat.modes, id: \.id) { m in
                        Button { chat.setPermissionMode(m.id) } label: { Label(m.label, systemImage: m.icon) }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: modeIcon)
                        Text(modeLabel)
                        Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                    }
                    .foregroundStyle(TUIColor.dim)
                    .contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .help("Permission mode")
                if let m = chat.model { Text(prettyModel(m)).lineLimit(1).help("Model: \(m)") }
                Spacer(minLength: 8)
                if chat.busy, let start = chat.turnStartedAt {
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        Text(elapsed(ctx.date.timeIntervalSince(start))).monospacedDigit()
                    }
                }
                Button(action: { chat.busy && !canSend ? chat.interrupt() : send() }) {
                    Image(systemName: chat.busy && !canSend ? "stop.fill" : "arrow.up")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(background)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(TUIColor.fg.opacity(!canSend && !chat.busy ? 0.25 : 0.92)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(chat.busy && !canSend ? "Stop (esc)" : "Send (↵)")
            }
            .font(.system(size: size - 1.5))
            .foregroundStyle(TUIColor.dim)
            .padding(.leading, 14).padding(.trailing, 10).padding(.top, 10).padding(.bottom, 10)
        }
        .background(shape.fill(TUIColor.card))
        .overlay(shape.strokeBorder(TUIColor.cardBorder))
        .shadow(color: .black.opacity(Theme.current.isLight ? 0.10 : 0.32), radius: 16, y: 6)
        .contentShape(shape)
        .onTapGesture { chat.inputView?.window?.makeFirstResponder(chat.inputView) }   // anywhere on the card types
        .frame(maxWidth: chatColumn)
        .padding(.horizontal, 24).padding(.top, 28).padding(.bottom, 16)
        .frame(maxWidth: .infinity)
        // the conversation fades out as it goes under the bar
        .background(LinearGradient(stops: [.init(color: background.opacity(0), location: 0),
                                           .init(color: background, location: 0.55)],
                                   startPoint: .top, endPoint: .bottom).allowsHitTesting(false))
    }

    /// There is something to send: text, or comments on a reply.
    private var canSend: Bool { !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !chat.comments.isEmpty }

    private func send() {
        guard canSend else { return }
        // comments go under the message, each with the text it is about
        var text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !chat.comments.isEmpty {
            text += (text.isEmpty ? "" : "\n\n") + "My comments on what you wrote:\n\n" + chat.comments.asPrompt
            chat.comments = []
        }
        chat.send(text)
        draft = ""
    }

    private var modeLabel: String {
        chat.modes.first { $0.id == chat.permissionMode }?.label ?? (chat.permissionMode == "auto" ? "Auto" : "Supervised")
    }
    private var modeIcon: String {
        chat.modes.first { $0.id == chat.permissionMode }?.icon ?? "hand.raised"
    }
}

func elapsed(_ s: Double) -> String {
    let t = Int(s)
    return t < 60 ? "\(t)s" : "\(t / 60)m \(t % 60)s"
}

// MARK: - One turn

private struct TurnView: View {
    let turn: NativeChatView.Turn
    @ObservedObject var chat: NativeChat
    let size: CGFloat
    let live: Bool
    @State private var showWork = false

    private var hasPending: Bool { turn.work.contains { if case .permission = $0.kind { return $0.decided == nil }; return false } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let p = turn.prompt, case .user(let text) = p.kind {
                // your message: a bubble on the right, its images above it
                VStack(alignment: .trailing, spacing: 8) {
                    if !p.images.isEmpty { ImageStrip(images: p.images) }
                    if !text.isEmpty {
                        Text(text).lineSpacing(size * 0.22)
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 14).padding(.vertical, 9)
                            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(TUIColor.tint))
                    }
                }
                .padding(.leading, 64)
                .frame(maxWidth: .infinity, alignment: .trailing)
            }

            if !turn.work.isEmpty {
                // While the agent works (or needs you), the log is open; once the answer is out it folds away.
                let open = live || hasPending || showWork
                VStack(alignment: .leading, spacing: 8) {
                    Button { withAnimation(.easeInOut(duration: 0.18)) { showWork.toggle() } } label: {
                        HStack(spacing: 6) {
                            if live && !hasPending { ClaudeSpinner(size: 11) }
                            Text(workSummary)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 8.5, weight: .semibold))
                                .rotationEffect(.degrees(open ? 90 : 0))
                                .opacity(live || hasPending ? 0 : 1)
                        }
                        .font(.system(size: size - 1))
                        .foregroundStyle(TUIColor.dim)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(live || hasPending)

                    if open {
                        VStack(alignment: .leading, spacing: 7) {
                            ForEach(turn.work) { item in workRow(item) }
                        }
                        .padding(.leading, 12)
                        .overlay(alignment: .leading) { TUIColor.fg.opacity(0.12).frame(width: 1).padding(.vertical, 2) }
                        .transition(.opacity)
                    } else if !workImages.isEmpty {
                        // screenshots and other images stay in view when the log folds away
                        ImageStrip(images: workImages)
                    }
                }
            }

            ForEach(turn.answer) { item in
                if case .text(let t) = item.kind { MarkdownView(text: t, size: size) }
            }
            if live && !chat.streaming.isEmpty {
                MarkdownView(text: chat.streaming, size: size)
            } else if live && turn.answer.isEmpty && turn.work.isEmpty {
                HStack(spacing: 8) { ClaudeSpinner(); Text("Thinking…").foregroundStyle(TUIColor.dim) }
            }
        }
    }

    private var workImages: [ChatImage] { turn.work.flatMap(\.images) }

    private var workSummary: String {
        let steps = turn.work.filter { if case .tool = $0.kind { return true }; return false }.count
        if live { return hasPending ? "Waiting for your approval" : "Working · \(steps) step\(steps == 1 ? "" : "s")" }
        let time = turn.end?.duration.map { "Worked for " + elapsed($0) } ?? "Worked"
        return "\(time) · \(steps) step\(steps == 1 ? "" : "s")"
    }

    @ViewBuilder
    private func workRow(_ item: ChatItem) -> some View {
        switch item.kind {
        case .tool(_, let name, let summary):
            ToolRow(name: name, summary: summary, output: item.output, isError: item.isError, images: item.images, size: size)
        case .permission(_, let tool, let summary, let input):
            PermissionRow(item: item, tool: tool, summary: summary, input: input, chat: chat, size: size)
        case .text(let t):
            // what the agent said between steps
            Text(t.replacingOccurrences(of: "\n", with: " "))
                .font(.system(size: size - 1))
                .foregroundStyle(TUIColor.dim).lineLimit(2)
        default:
            EmptyView()
        }
    }
}

// MARK: - Work log rows

/// One line per tool call: an icon for the kind of tool (a spinner while it runs, red when it failed), its
/// name, and what it was called on in the code font. Click to see its output; images it returned
/// (screenshots) show underneath.
private struct ToolRow: View {
    let name: String
    let summary: String
    let output: String?
    let isError: Bool
    let images: [ChatImage]
    let size: CGFloat
    @State private var expanded = false

    private var icon: String {
        switch name {
        case "Bash": return "terminal"
        case "Read": return "doc.text"
        case "Write", "Edit", "NotebookEdit": return "pencil"
        case "Grep", "Glob": return "magnifyingglass"
        case "WebFetch", "WebSearch": return "globe"
        case "Task", "Agent": return "person.2"
        case "TodoWrite": return "checklist"
        default: return name.hasPrefix("mcp__") ? "puzzlepiece.extension" : "wrench.and.screwdriver"
        }
    }
    /// `mcp__studio__open_url` reads better as `studio · open_url`.
    private var title: String {
        guard name.hasPrefix("mcp__") else { return name }
        return name.dropFirst(5).components(separatedBy: "__").joined(separator: " · ")
    }
    private var canExpand: Bool { output?.isEmpty == false }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Group {
                    if output == nil { ClaudeSpinner(size: 10) }
                    else {
                        Image(systemName: isError ? "exclamationmark.circle.fill" : icon)
                            .font(.system(size: size - 2.5))
                            .foregroundStyle(isError ? TUIColor.error : TUIColor.dim)
                    }
                }
                .frame(width: 16)
                (Text(title).fontWeight(.medium)
                 + Text(summary.isEmpty ? "" : "  " + summary.replacingOccurrences(of: "\n", with: " "))
                    .font(.system(size: size - 2, design: .monospaced)).foregroundColor(TUIColor.dim))
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .font(.system(size: size - 1))
            .contentShape(Rectangle())
            .onTapGesture { if canExpand { expanded.toggle() } }
            .modifier(HandWhen(canExpand))
            .help(canExpand ? (expanded ? "Hide the output" : "Show the output") : "")

            if expanded, let out = output {
                ScrollView {
                    Text(out).font(.system(size: size - 2, design: .monospaced))
                        .foregroundStyle(isError ? TUIColor.error : TUIColor.dim)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(maxHeight: 220)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(TUIColor.tint))
                .padding(.leading, 24)
            }
            if !images.isEmpty { ImageStrip(images: images).padding(.leading, 24) }
        }
    }
}

/// The pointing hand over something that can be clicked, and nothing over something that can't.
private struct HandWhen: ViewModifier {
    let on: Bool
    init(_ on: Bool) { self.on = on }
    func body(content: Content) -> some View {
        if on { content.modifier(PointingHandCursor()) } else { content }
    }
}

/// Thumbnails of a message's images; click one to see it full size.
private struct ImageStrip: View {
    let images: [ChatImage]
    @Environment(\.zoomImage) private var zoom
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(images) { img in
                    if let ns = img.image {
                        Image(nsImage: ns).resizable().interpolation(.high).scaledToFit()
                            .frame(maxWidth: 320, maxHeight: 180)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(SwiftUI.Color(nsColor: Theme.paneDivider)))
                            .contentShape(Rectangle())
                            .onTapGesture { zoom(img) }
                            .modifier(PointingHandCursor())
                            .help("Click to enlarge")
                    }
                }
            }
        }
    }
}

/// An image full size, as large as the screen allows; esc, click or Close dismisses it.
/// ← and → step through the conversation's images in order.
private struct ImageModal: View {
    let image: ChatImage
    /// Every image in the conversation, in order.
    let all: [ChatImage]
    let show: (ChatImage) -> Void
    let dismiss: () -> Void

    private func step(_ by: Int) -> ChatImage? {
        guard let i = all.firstIndex(of: image), all.indices.contains(i + by) else { return nil }
        return all[i + by]
    }

    private func arrow(_ icon: String, key: KeyEquivalent, to: ChatImage?, help: String) -> some View {
        Button { if let to { show(to) } } label: {
            Image(systemName: icon).font(.system(size: 11, weight: .semibold)).frame(width: 22, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(key, modifiers: [])
        .disabled(to == nil)
        .opacity(to == nil ? 0.3 : 1)
        .help(help)
    }

    var body: some View {
        let ns = image.image
        // it sits over the conversation now, so it is sized to the window it is in
        let screen = NSApp.keyWindow?.contentLayoutRect.size ?? NSScreen.main?.visibleFrame.size ?? CGSize(width: 1400, height: 900)
        let natural = ns?.size ?? .zero
        let scale = min(1, (screen.width * 0.85) / max(natural.width, 1), (screen.height * 0.8) / max(natural.height, 1))
        VStack(spacing: 0) {
            if let ns {
                Image(nsImage: ns).resizable().interpolation(.high).scaledToFit()
                    .frame(width: max(natural.width * scale, 200), height: max(natural.height * scale, 120))
                    .onTapGesture { dismiss() }
            }
            HStack {
                if all.count > 1 {
                    arrow("chevron.left", key: .leftArrow, to: step(-1), help: "Previous image (←)")
                    Text("\((all.firstIndex(of: image) ?? 0) + 1) of \(all.count)").font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                    arrow("chevron.right", key: .rightArrow, to: step(1), help: "Next image (→)")
                }
                Text("\(Int(natural.width)) × \(Int(natural.height))").font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    if let ns { NSPasteboard.general.writeObjects([ns]) }
                }
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(10)
        }
        .background(SwiftUI.Color(nsColor: Theme.background))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(SwiftUI.Color(nsColor: Theme.border)))
    }
}

/// Inline approval, a card under the step it's about: what wants to run, then Decline / Approve.
private struct PermissionRow: View {
    let item: ChatItem
    let tool: String
    let summary: String
    let input: String
    @ObservedObject var chat: NativeChat
    let size: CGFloat
    @State private var details = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "hand.raised.fill").foregroundStyle(NeedsYouDot.red).font(.system(size: size - 2.5))
                Text("\(tool) wants to run").fontWeight(.medium)
            }
            Text(summary).font(.system(size: size - 1.5, design: .monospaced))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(TUIColor.tint))
            if details {
                Text(input).foregroundStyle(TUIColor.dim).font(.system(size: size - 2, design: .monospaced)).textSelection(.enabled)
            }
            if let d = item.decided {
                Label(d ? "Approved" : "Declined", systemImage: d ? "checkmark" : "xmark")
                    .foregroundStyle(d ? TUIColor.success : NeedsYouDot.red)
            } else {
                HStack(spacing: 8) {
                    Button("Decline") { chat.answer(item, allow: false) }
                    Button("Approve") { chat.answer(item, allow: true) }.keyboardShortcut(.defaultAction)
                    Button(details ? "Hide details" : "Details") { details.toggle() }.buttonStyle(.link)
                }
            }
        }
        .font(.system(size: size - 1))
        .padding(12)
        .background(shape.fill(TUIColor.card))
        .overlay(shape.strokeBorder(item.decided == nil ? NeedsYouDot.red.opacity(0.55) : TUIColor.cardBorder))
    }
}

// MARK: - Markdown

/// Block-level markdown: headings, lists, quotes and fenced code; inline styles via AttributedString.
struct MarkdownView: View {
    let text: String
    let size: CGFloat

    enum Block: Hashable { case para(String), heading(String, Int), code(String, String),
                           bullet(marker: String, text: String, indent: Int), rule,
                           table(header: [String], rows: [[String]]) }
    /// A block and whether a blank line came before it in the source. Blocks are set apart only where the
    /// text has a blank line; lines that follow each other (a bold line and its list, list items) stay together.
    struct Entry: Hashable { let block: Block; let gap: Bool }

    /// The space between the lines of a paragraph, and between two paragraphs.
    private var leading: CGFloat { size * 0.28 }
    private var paragraphGap: CGFloat { size * 0.85 }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(entries.enumerated()), id: \.offset) { i, e in
                block(e.block).padding(.top, i == 0 ? 0 : e.gap ? paragraphGap : leading + 2)
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func block(_ b: Block) -> some View {
        switch b {
        case .para(let s):
            Text(inline(s)).lineSpacing(leading).fixedSize(horizontal: false, vertical: true)
        case .heading(let s, let level):
            // titles sized by level, with a little more room above than a paragraph gets
            Text(inline(s))
                .font(.system(size: size + (level == 1 ? 7 : level == 2 ? 4 : level == 3 ? 2 : 0.5),
                              weight: level <= 2 ? .bold : .semibold))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, level <= 2 ? 8 : 4)
                .padding(.bottom, 2)
        case .code(let lang, let code):
            VStack(alignment: .leading, spacing: 0) {
                if !lang.isEmpty {
                    Text(lang).font(.system(size: size - 2.5)).foregroundStyle(TUIColor.dim).padding(.horizontal, 12).padding(.top, 8)
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(code).font(.system(size: size - 1.5, design: .monospaced)).lineSpacing(2).padding(12)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(TUIColor.tint))
        case .bullet(let marker, let s, let indent):
            // a dot for plain items, the number for ordered ones; wrapped lines hang under the text
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(marker).monospacedDigit().foregroundStyle(TUIColor.dim)
                    .frame(minWidth: size * 0.9, alignment: marker == "•" ? .center : .trailing)
                Text(inline(s)).lineSpacing(leading).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, CGFloat(indent) * size * 1.3)
        case .rule:
            SwiftUI.Color(nsColor: Theme.paneDivider).frame(height: 1)
        case .table(let header, let rows):
            let line = SwiftUI.Color(nsColor: Theme.paneDivider)
            let cols = max(header.count, rows.map(\.count).max() ?? 0)
            ScrollView(.horizontal, showsIndicators: false) {
                Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                    GridRow {
                        ForEach(0..<cols, id: \.self) { c in
                            Text(inline(c < header.count ? header[c] : "")).bold()
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(TUIColor.tint)
                        }
                    }
                    line.frame(height: 1).gridCellUnsizedAxes(.horizontal)
                    ForEach(Array(rows.enumerated()), id: \.offset) { i, row in
                        GridRow {
                            ForEach(0..<cols, id: \.self) { c in
                                Text(inline(c < row.count ? row[c] : ""))
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.horizontal, 10).padding(.vertical, 5)
                            }
                        }
                        if i < rows.count - 1 { line.opacity(0.6).frame(height: 1).gridCellUnsizedAxes(.horizontal) }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(line))
            }
        }
    }

    private func inline(_ s: String) -> AttributedString {
        // common inline HTML in READMEs: <kbd>⌘K</kbd> → `⌘K`, <br> → newline; other tags stay as text
        let t = s.replacingOccurrences(of: #"<kbd>(.*?)</kbd>"#, with: "`$1`", options: .regularExpression)
            .replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: .regularExpression)
        var a = (try? AttributedString(markdown: t, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(t)
        // inline code: the code font, in the theme's code color
        for run in a.runs where run.inlinePresentationIntent?.contains(.code) == true {
            a[run.range].foregroundColor = TUIColor.code
            a[run.range].font = .system(size: size - 1, design: .monospaced)
        }
        return a
    }

    private var entries: [Entry] {
        var out: [Entry] = []
        var gap = false   // a blank line since the last block
        func add(_ b: Block) { out.append(Entry(block: b, gap: gap)); gap = false }
        var para: [String] = []
        var code: [String]? = nil
        var lang = ""
        func flushPara() { if !para.isEmpty { add(.para(para.joined(separator: "\n"))); para = [] } }
        var tableRows: [[String]]? = nil
        func flushTable() {
            if let t = tableRows, let h = t.first { add(.table(header: h, rows: Array(t.dropFirst()))) }
            tableRows = nil
        }
        for raw in text.components(separatedBy: "\n") {
            let line = raw
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if let c = code { add(.code(lang, c.joined(separator: "\n"))); code = nil }
                else { flushPara(); code = []; lang = String(trimmed.dropFirst(3)) }
                continue
            }
            if code != nil { code!.append(line); continue }
            if trimmed.isEmpty { flushPara(); flushTable(); if !out.isEmpty { gap = true }; continue }
            // GitHub tables: | a | b |, then |---|---|, then rows
            if trimmed.hasPrefix("|") {
                flushPara()
                let cells = Self.cells(trimmed)
                if tableRows == nil { tableRows = [cells] }
                else if cells.allSatisfy({ $0.range(of: #"^:?-{2,}:?$"#, options: .regularExpression) != nil }) { continue }
                else { tableRows!.append(cells) }
                continue
            }
            flushTable()
            if trimmed.hasPrefix("#") {
                let level = trimmed.prefix(while: { $0 == "#" }).count
                flushPara(); add(.heading(trimmed.dropFirst(level).trimmingCharacters(in: .whitespaces), level)); continue
            }
            if trimmed == "---" || trimmed == "***" { flushPara(); add(.rule); continue }
            if let r = trimmed.range(of: #"^([-*+]|\d+\.)\s+"#, options: .regularExpression) {
                flushPara()
                let indent = (line.count - line.drop(while: { $0 == " " }).count) / 2
                let marker = trimmed[r].trimmingCharacters(in: .whitespaces)
                add(.bullet(marker: marker.hasSuffix(".") ? marker : "•", text: String(trimmed[r.upperBound...]), indent: indent))
                continue
            }
            para.append(line)
        }
        if let c = code { add(.code(lang, c.joined(separator: "\n"))) }
        flushPara()
        flushTable()
        return out
    }

    private static func cells(_ row: String) -> [String] {
        var r = row
        if r.hasPrefix("|") { r.removeFirst() }
        if r.hasSuffix("|") { r.removeLast() }
        return r.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }
}

// MARK: - Input

/// Multi-line input: Return sends, Shift-Return inserts a newline, Esc interrupts. Grows with its content.
struct ChatInput: NSViewRepresentable {
    @Binding var text: String
    @Binding var height: CGFloat
    let fontSize: CGFloat
    let placeholder: String
    let onSubmit: () -> Void
    let onEscape: () -> Void
    /// Hands over the text view (to focus it from outside).
    var register: ((NSTextView) -> Void)? = nil

    final class Box: NSTextView {
        var submit: (() -> Void)?
        var escape: (() -> Void)?
        var placeholder = ""
        override func keyDown(with e: NSEvent) {
            if e.keyCode == 36 || e.keyCode == 76 {
                if e.modifierFlags.contains(.shift) { insertNewline(nil) } else { submit?() }
                return
            }
            if e.keyCode == 53 { escape?(); return }
            super.keyDown(with: e)
        }
        override func draw(_ r: NSRect) {
            super.draw(r)
            if string.isEmpty, let f = font {
                (placeholder as NSString).draw(at: NSPoint(x: textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0), y: textContainerInset.height),
                                               withAttributes: [.font: f, .foregroundColor: Theme.foreground.withAlphaComponent(0.38)])
            }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ChatInput
        init(_ p: ChatInput) { parent = p }
        func textDidChange(_ n: Notification) {
            guard let tv = n.object as? NSTextView else { return }
            parent.text = tv.string
            measure(tv)
        }
        func measure(_ tv: NSTextView) {
            guard let lm = tv.layoutManager, let tc = tv.textContainer else { return }
            lm.ensureLayout(for: tc)
            let h = lm.usedRect(for: tc).height
            DispatchQueue.main.async { self.parent.height = h }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let tv = Box()
        tv.isRichText = false
        tv.allowsUndo = true
        tv.drawsBackground = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.textContainerInset = NSSize(width: 0, height: 1)
        tv.isVerticallyResizable = true
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.textContainer?.lineFragmentPadding = 0
        tv.delegate = context.coordinator
        scroll.documentView = tv
        register?(tv)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let tv = scroll.documentView as? Box else { return }
        tv.font = NSFont.systemFont(ofSize: fontSize)
        tv.textColor = Theme.foreground
        tv.insertionPointColor = Theme.accent
        tv.placeholder = placeholder
        tv.submit = onSubmit
        tv.escape = onEscape
        if tv.string != text {
            tv.string = text
            context.coordinator.measure(tv)
            tv.needsDisplay = true
        }
    }
}
