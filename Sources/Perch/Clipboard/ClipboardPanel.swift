import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

/// Keyboard-driven clipboard history window.
final class ClipboardPanelController {
    static let shared = ClipboardPanelController()

    private var panel: FloatingPanel?
    private var monitor: Any?
    private var activation: NSObjectProtocol?
    let model = ClipboardPanelModel()
    /// Where a picked clip goes: the app that was in front before this window.
    private var previousApp: NSRunningApplication?

    var isOpen: Bool { panel != nil }

    func toggle() { isOpen ? close() : open() }

    func open() {
        close()
        let own = ProcessInfo.processInfo.processIdentifier
        previousApp = NSWorkspace.shared.frontmostApplication
        if previousApp?.processIdentifier == own {
            // Opened from Perch's own panel, which remembers who was in front.
            previousApp = WindowManager.shared.panelTargetPID.flatMap { NSRunningApplication(processIdentifier: $0) }
        }
        model.reset()

        let p = FloatingPanel(size: CGSize(width: 680, height: 440)) { [model] in
            ClipboardView(model: model, perform: { [weak self] in self?.perform($0) })
        }
        p.showCentered()
        panel = p
        // SwiftUI drops a focus request made before the window has the
        // keyboard, so this waits for the view to exist and asks AppKit.
        DispatchQueue.main.async { [weak self] in self?.focusSearch() }

        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            self?.handle(event) == true ? nil : event
        }
        // Clicking into another app is a way of saying "done", but never at the
        // price of an edit that has not been saved.
        activation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                guard let self, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.processIdentifier != own else { return }
                self.previousApp = app
                if self.model.draft == nil { self.close() }
            }
    }

    func close() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) }
        activation = nil
        panel?.close()
        panel = nil
        model.draft = nil
    }

    // MARK: - Actions

    func perform(_ action: ClipAction) {
        let store = ClipboardStore.shared
        let picked = model.picked
        switch action {
        case .close: close()
        case .paste(let style): paste(picked, style: style)
        case .pasteItem(let item): paste([item], style: .original)
        case .copy:
            guard !picked.isEmpty else { return }
            finish()
            store.copy(picked)
            Notifier.show(picked.count == 1 ? "Copied" : "Copied \(picked.count) clips", duration: 1.2)
        case .pasteInTurn:
            guard picked.count > 1 else { return }
            let app = previousApp
            finish()
            PasteQueue.shared.start(picked, returningTo: app)
        case .transform(let change):
            guard let item = picked.first, let text = change.apply(item.plainText) else { return }
            let app = previousApp
            finish()
            store.copy(text: text)
            Paster.paste(into: app)
        case .pin: store.togglePin(picked)
        case .delete:
            let next = model.neighbour(of: picked)
            store.delete(picked)
            model.select(next)
        case .undo: store.undoRemove()
        case .clear: store.clearAll(keepPinned: true)
        case .edit: model.beginEditing()
        case .saveEdit: model.saveEdit()
        case .cancelEdit: model.draft = nil
        case .snippet:
            guard let item = picked.first, !item.plainText.isEmpty else { return }
            let trigger = SnippetStore.shared.add(text: item.plainText)
            Notifier.show("Saved as \(trigger)",
                          Prefs.shared.snippetsEnabled
                              ? "Type \(trigger) anywhere to insert it. Rename it in Settings."
                              : "Turn on snippets in Settings to use it.", duration: 4)
        case .open:
            guard let item = picked.first else { return }
            if item.kind == .url, let url = URL(string: item.text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                NSWorkspace.shared.open(url)
            } else if item.kind == .file {
                NSWorkspace.shared.activateFileViewerSelecting(
                    ClipboardStore.pastePaths(item).map { URL(fileURLWithPath: $0) })
            } else { return }
            close()
        }
    }

    private func finish() {
        close()
        PasteQueue.shared.stop()
    }

    private func paste(_ items: [ClipItem], style: ClipboardStore.Style) {
        guard !items.isEmpty else { return }
        // An image with no words in it has nothing to paste as plain text.
        if style == .plain, ClipboardStore.joined(items).isEmpty { NSSound.beep(); return }
        let app = previousApp
        finish()
        ClipboardStore.shared.copy(items, style: style)
        Paster.paste(into: app)
    }

    // MARK: - Keyboard

    private func focusSearch() {
        func field(in view: NSView?) -> NSTextField? {
            guard let view else { return nil }
            if let f = view as? NSTextField, f.isEditable { return f }
            return view.subviews.lazy.compactMap(field(in:)).first
        }
        guard let panel, model.draft == nil, !(panel.firstResponder is NSTextView),
              let search = field(in: panel.contentView) else { return }
        panel.makeFirstResponder(search)
        // Focusing selects everything; the next key should add, not replace.
        (panel.firstResponder as? NSTextView)?.moveToEndOfDocument(nil)
    }

    /// ⌘1 to ⌘9 by position: on some layouts the digits need Shift.
    private static let digits = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
                                 kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]

    /// Handles only what the search field should not. Everything else,
    /// including text editing and composing accents, reaches the field.
    private func handle(_ event: NSEvent) -> Bool {
        guard let panel, event.window === panel else { return false }
        let field = panel.firstResponder as? NSTextView
        if field?.hasMarkedText() == true { return false }

        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let code = Int(event.keyCode)
        let letter = event.charactersIgnoringModifiers?.lowercased()

        if model.draft != nil {
            if code == kVK_Escape { perform(.cancelEdit); return true }
            if code == kVK_Return, mods == .command { perform(.saveEdit); return true }
            return false
        }

        if mods == .command {
            if let n = Self.digits.firstIndex(of: code) {
                if model.visible.indices.contains(n) { perform(.pasteItem(model.visible[n])) }
                return true
            }
            switch letter {
            case "p": perform(.pin); return true
            case "e": perform(.edit); return true
            case "c" where (field?.selectedRange().length ?? 0) == 0: perform(.copy); return true
            case "z" where !ClipboardStore.shared.removed.isEmpty: perform(.undo); return true
            default: break
            }
            if code == kVK_Delete { perform(.delete); return true }
            return false
        }

        switch code {
        case kVK_Escape: close()
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if mods == .option { perform(model.picked.count > 1 ? .pasteInTurn : .paste(.plain)) }
            else { perform(.paste(mods == .shift ? .plain : .original)) }
        case kVK_DownArrow where mods.isSubset(of: .shift): model.move(by: 1, extending: mods == .shift)
        case kVK_UpArrow where mods.isSubset(of: .shift): model.move(by: -1, extending: mods == .shift)
        case kVK_PageDown: model.move(by: 10, wrapping: false)
        case kVK_PageUp: model.move(by: -10, wrapping: false)
        case kVK_Tab where mods.isSubset(of: .shift): model.filter = model.filter.moved(by: mods == .shift ? -1 : 1)
        default:
            // Typing always searches, even if something else had the focus.
            if mods.isSubset(of: [.shift, .option]) { focusSearch() }
            return false
        }
        return true
    }
}

enum ClipAction {
    case close, paste(ClipboardStore.Style), pasteItem(ClipItem), copy, pasteInTurn, transform(ClipTransform)
    case pin, delete, undo, clear, edit, saveEdit, cancelEdit, snippet, open
}

// MARK: - Model

final class ClipboardPanelModel: ObservableObject {
    @Published var query = "" { didSet { if query != oldValue { refresh(resetting: true) } } }
    @Published var filter = ClipFilter.all { didSet { if filter != oldValue { refresh(resetting: true) } } }
    @Published private(set) var visible: [ClipItem] = []
    /// Selected clips in the order they were picked, which is the order they paste in.
    @Published private(set) var selection: [UUID] = []
    /// Text being edited, nil when not editing.
    @Published var draft: String?

    private(set) var cursor: UUID?
    private var anchor: UUID?
    private var items: [ClipItem] = []
    private var haystacks: [UUID: (key: Int, text: String)] = [:]
    private var subscription: AnyCancellable?

    init(items: [ClipItem]? = nil) {
        if let items {
            self.items = items
            refresh(resetting: true)
        } else {
            subscription = ClipboardStore.shared.$items.sink { [weak self] in
                self?.items = $0
                self?.refresh(resetting: false)
            }
        }
    }

    var picked: [ClipItem] { selection.compactMap { id in visible.first { $0.id == id } } }
    var focused: ClipItem? { cursor.flatMap { id in visible.first { $0.id == id } } }

    func reset() {
        query = ""
        filter = .all
        draft = nil
        refresh(resetting: true)
    }

    private func refresh(resetting: Bool) {
        let matching = items.filter { filter.includes($0) }
        visible = query.isEmpty ? matching : matching.filter { ClipSearch.matches(query, haystack: haystack($0)) }
        if haystacks.count > items.count + 50 {
            let live = Set(items.map(\.id))
            haystacks = haystacks.filter { live.contains($0.key) }
        }
        let shown = Set(visible.map(\.id))
        selection = resetting ? [] : selection.filter(shown.contains)
        if selection.isEmpty { select(resetting ? visible.first : focused ?? visible.first) }
    }

    /// Folding a long clip costs more than searching it, so it happens once.
    private func haystack(_ item: ClipItem) -> String {
        var h = Hasher()
        h.combine(item.hash); h.combine(item.imageText); h.combine(item.sourceName)
        let key = h.finalize()
        if let hit = haystacks[item.id], hit.key == key { return hit.text }
        let text = ClipSearch.haystack(item)
        haystacks[item.id] = (key, text)
        return text
    }

    func select(_ item: ClipItem?) {
        cursor = item?.id
        anchor = cursor
        selection = cursor.map { [$0] } ?? []
    }

    func toggle(_ item: ClipItem) {
        if let i = selection.firstIndex(of: item.id), selection.count > 1 { selection.remove(at: i) }
        else if !selection.contains(item.id) { selection.append(item.id) }
        cursor = item.id
        anchor = item.id
    }

    func extend(to item: ClipItem) {
        guard let a = visible.firstIndex(where: { $0.id == anchor }),
              let b = visible.firstIndex(where: { $0.id == item.id }) else { select(item); return }
        selection = visible[min(a, b)...max(a, b)].map(\.id)
        cursor = item.id
    }

    func move(by delta: Int, extending: Bool = false, wrapping: Bool = true) {
        guard !visible.isEmpty else { return }
        let n = visible.count
        let at = visible.firstIndex { $0.id == cursor } ?? 0
        let to = wrapping && !extending ? (at + delta + n) % n : min(n - 1, max(0, at + delta))
        extending ? extend(to: visible[to]) : select(visible[to])
    }

    /// What to select once `gone` has been deleted.
    func neighbour(of gone: [ClipItem]) -> ClipItem? {
        let ids = Set(gone.map(\.id))
        guard let last = visible.lastIndex(where: { ids.contains($0.id) }) else { return visible.first }
        return visible[(last + 1)...].first ?? visible.last { !ids.contains($0.id) }
    }

    func beginEditing() {
        guard selection.count == 1, let item = focused, item.kind != .image, item.kind != .file else { return }
        draft = item.text
    }

    func saveEdit() {
        if let item = focused, let draft { ClipboardStore.shared.edit(item, text: draft) }
        draft = nil
    }
}

// MARK: - View

struct ClipboardView: View {
    @ObservedObject var model: ClipboardPanelModel
    @ObservedObject var store = ClipboardStore.shared
    @ObservedObject var prefs = Prefs.shared
    /// Drawn without live controls, for `--render-ui`.
    var flattened = false
    var perform: (ClipAction) -> Void
    @FocusState private var searching: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if !flattened { notice }
            if model.visible.isEmpty {
                empty
            } else {
                HStack(spacing: 0) {
                    list.frame(width: 330)
                    Divider()
                    ClipPreview(model: model, flattened: flattened, perform: perform)
                }
                .frame(maxHeight: .infinity)
            }
            Divider()
            footer
        }
        .onAppear { searching = true }
        .onChange(of: model.draft == nil) { _, done in if done { searching = true } }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium)).foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            if flattened {
                Text("Search").font(.system(size: 13)).foregroundStyle(.tertiary)
                Spacer()
            } else {
                TextField("Search", text: $model.query)
                    .textFieldStyle(.plain).font(.system(size: 13))
                    .focused($searching)
                    .disabled(model.draft != nil)
                    .accessibilityLabel("Search clipboard history")
            }
            HStack(spacing: 2) {
                ForEach(ClipFilter.allCases) { f in
                    Button { model.filter = f } label: {
                        Text(f.title)
                            .font(.system(size: 11, weight: model.filter == f ? .semibold : .regular))
                            .foregroundStyle(model.filter == f ? .primary : .secondary)
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(model.filter == f ? Theme.hoverFill : .clear, in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(model.filter == f ? .isSelected : [])
                }
            }
            .fixedSize()
            CloseButton { perform(.close) }
        }
        .padding(.horizontal, 13).padding(.vertical, 9)
    }

    /// Says why nothing new is appearing, with the one button that fixes it.
    @ViewBuilder private var notice: some View {
        if !prefs.clipboardEnabled {
            banner("Recording is off, so new copies aren't kept.", "Turn On") {
                prefs.clipboardEnabled = true
                store.start()
            }
        } else if let problem = ClipboardStore.accessProblem {
            banner(problem, "Open System Settings") { SystemSettings.openPrivacy(SystemSettings.pasteboardPane) }
        }
    }

    private func banner(_ text: String, _ button: String, _ run: @escaping () -> Void) -> some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                Text(text).font(Theme.Font.body)
                Spacer()
                Button(button, action: run).controlSize(.small)
            }
            .padding(.horizontal, 13).padding(.vertical, 7)
            Divider()
        }
    }

    private var empty: some View {
        VStack(spacing: 6) {
            Image(systemName: "doc.on.clipboard").font(.system(size: 26)).foregroundStyle(.tertiary)
            Text(!model.query.isEmpty ? "No matches" : model.filter == .all ? "Nothing copied yet" : "Nothing here yet")
                .font(Theme.Font.body).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: List

    @ViewBuilder private var list: some View {
        if flattened {
            VStack(spacing: 1) { rows }.padding(5).frame(maxHeight: .infinity, alignment: .top).clipped()
        } else {
            ScrollViewReader { proxy in
                ScrollView { LazyVStack(spacing: 1) { rows }.padding(5) }
                    .onChange(of: model.cursor) { _, id in if let id { proxy.scrollTo(id) } }
            }
        }
    }

    private var rows: some View {
        ForEach(Array(model.visible.enumerated()), id: \.element.id) { index, item in
            ClipRow(item: item, index: index, selected: model.selection.contains(item.id),
                    order: model.selection.count > 1 ? model.selection.firstIndex(of: item.id).map { $0 + 1 } : nil)
                .id(item.id)
                .onTapGesture {
                    guard model.draft == nil else { return }
                    let mods = NSEvent.modifierFlags
                    if mods.contains(.command) { model.toggle(item) }
                    else if mods.contains(.shift) { model.extend(to: item) }
                    else { perform(.pasteItem(item)) }
                }
                .onHover { inside in
                    // Hovering previews, unless several are being collected.
                    if inside, model.draft == nil, model.selection.count == 1, ClipboardView.pointerMoved() {
                        model.select(item)
                    }
                }
                .accessibilityAction { perform(.pasteItem(item)) }
        }
    }

    private static var lastPointer = NSPoint.zero
    /// Scrolling with the keyboard slides rows under a still pointer, which
    /// must not steal the selection.
    private static func pointerMoved() -> Bool {
        let now = NSEvent.mouseLocation
        defer { lastPointer = now }
        return now != lastPointer
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 11) {
            if !store.removed.isEmpty, !flattened {
                Text(store.removed.count == 1 ? "Clip deleted" : "\(store.removed.count) clips deleted")
                    .font(Theme.Font.caption).foregroundStyle(.secondary)
                Button("Undo") { perform(.undo) }.buttonStyle(.borderless).font(Theme.Font.caption)
                KeyCap(text: "⌘Z")
            } else if model.draft != nil {
                hint("⌘↩", "save"); hint("esc", "cancel")
            } else if model.selection.count > 1 {
                hint("↩", "paste together"); hint("⌥↩", "one per ⌘V"); hint("⌘C", "copy")
            } else {
                hint("↩", "paste"); hint("⇧↩", "plain"); hint("⌘C", "copy"); hint("⌘P", "pin"); hint("⇧↓", "select more")
            }
            Spacer()
            Text(model.selection.count > 1 ? "\(model.selection.count) selected" : "\(model.visible.count)")
                .font(Theme.Font.numeric).foregroundStyle(.secondary)
            Button("Clear") { perform(.clear) }
                .buttonStyle(.plain).foregroundStyle(.secondary).font(Theme.Font.caption)
                .disabled(!store.items.contains { !$0.pinned })
                .help("Delete everything that isn't pinned")
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
    }

    private func hint(_ key: String, _ what: String) -> some View {
        HStack(spacing: 4) {
            KeyCap(text: key)
            Text(what).font(.system(size: 10)).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ClipRow: View {
    let item: ClipItem
    let index: Int
    let selected: Bool
    let order: Int?

    var body: some View {
        HStack(spacing: 9) {
            icon.frame(width: 20, height: 20)
            Text(item.preview.replacingOccurrences(of: "\n", with: " "))
                .lineLimit(1).font(.system(size: 12.5))
            Spacer(minLength: 6)
            if item.pinned {
                Image(systemName: "pin.fill").font(.system(size: 8.5))
                    .foregroundStyle(selected ? AnyShapeStyle(Color.white) : AnyShapeStyle(Color.orange))
            }
            if let order {
                Text("\(order)").font(.system(size: 10, weight: .semibold, design: .rounded))
            } else if index < 9 {
                Text("⌘\(index + 1)").font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(selected ? AnyShapeStyle(Color.white.opacity(0.8)) : AnyShapeStyle(.tertiary))
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(selected ? Color.accentColor.opacity(0.85) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .foregroundStyle(selected ? AnyShapeStyle(Color.white) : AnyShapeStyle(.primary))
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(item.kind == .image ? "Image" : item.kind.rawValue), \(item.preview.prefix(120))")
        .accessibilityValue(item.pinned ? "Pinned" : "")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    @ViewBuilder private var icon: some View {
        if item.kind == .image {
            ClipThumbnail(item: item, side: 48).clipShape(RoundedRectangle(cornerRadius: 4))
        } else if item.kind == .color, let c = NSColor(clipHex: item.text) {
            RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: c))
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.primary.opacity(0.2)))
                .frame(width: 16, height: 16)
        } else {
            Image(systemName: item.symbol).font(.system(size: 11))
                .foregroundStyle(selected ? .white : tint)
        }
    }

    private var tint: Color {
        switch item.kind {
        case .text: return .blue
        case .url: return .teal
        case .color: return .pink
        case .image: return .purple
        case .file: return .orange
        }
    }
}

/// Shows an image clip at a small size, decoded off the main thread.
private struct ClipThumbnail: View {
    let item: ClipItem
    let side: Int
    var fit = false
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let shown = ClipboardStore.shared.files.cachedThumbnail(item, side: side) ?? image {
                Image(nsImage: shown).resizable().aspectRatio(contentMode: fit ? .fit : .fill)
            } else {
                Image(systemName: "photo").font(.system(size: fit ? 24 : 11)).foregroundStyle(.tertiary)
            }
        }
        .task(id: item.imageFile) {
            image = nil
            image = await ClipboardStore.shared.files.thumbnail(item, side: side)
        }
    }
}

// MARK: - Preview

private struct ClipPreview: View {
    @ObservedObject var model: ClipboardPanelModel
    let flattened: Bool
    var perform: (ClipAction) -> Void
    @FocusState private var editing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let draft = model.draft {
                TextEditor(text: Binding(get: { draft }, set: { model.draft = $0 }))
                    .font(.system(size: 12)).scrollContentBackground(.hidden)
                    .focused($editing).padding(8)
                    .onAppear { editing = true }
                    .accessibilityLabel("Edit clip")
                bar {
                    Spacer()
                    Button("Cancel") { perform(.cancelEdit) }
                    Button("Save") { perform(.saveEdit) }
                }
            } else if model.selection.count > 1 {
                scroll { text(String(ClipboardStore.joined(model.picked).prefix(20_000))) }
                bar {
                    Text("Pastes in this order").font(Theme.Font.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("One per ⌘V") { perform(.pasteInTurn) }
                    Button("Paste") { perform(.paste(.original)) }
                }
            } else if let item = model.focused {
                content(item)
                bar {
                    details(item)
                    Spacer()
                    if !flattened { menu(item) }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private func content(_ item: ClipItem) -> some View {
        switch item.kind {
        case .image:
            VStack(spacing: 8) {
                ClipThumbnail(item: item, side: 900, fit: true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if let words = item.imageText, !words.isEmpty {
                    Text(words).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help("Text found in this image. ⇧↩ pastes it.")
                }
            }
            .padding(12)
        case .color:
            VStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 10)
                    .fill(NSColor(clipHex: item.text).map { Color(nsColor: $0) } ?? .clear)
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.15)))
                Text(item.preview).font(.system(size: 13, design: .monospaced))
            }
            .padding(20)
        case .file:
            scroll { text(ClipboardStore.pastePaths(item).joined(separator: "\n")) }
        default:
            // A window this size can't show more, and laying it out is slow.
            scroll { text(String(item.text.prefix(20_000))) }
        }
    }

    private func text(_ s: String) -> some View {
        Text(s).font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private func scroll<V: View>(@ViewBuilder _ inner: () -> V) -> some View {
        if flattened {
            inner().padding(12).frame(maxHeight: .infinity, alignment: .top).clipped()
        } else {
            ScrollView { inner().padding(12) }.frame(maxHeight: .infinity)
        }
    }

    private func bar<V: View>(@ViewBuilder _ inner: () -> V) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) { inner() }.controlSize(.small).padding(.horizontal, 12).padding(.vertical, 7)
        }
    }

    private func details(_ item: ClipItem) -> some View {
        var parts = [item.sourceName, item.date.formatted(.relative(presentation: .named))].compactMap { $0 }
        if let w = item.pixelWidth, let h = item.pixelHeight { parts.append("\(w) × \(h)") }
        if item.kind == .text { parts.append(item.text.count == 1 ? "1 character" : "\(item.text.count) characters") }
        return Text(parts.joined(separator: " · "))
            .font(Theme.Font.caption).foregroundStyle(.secondary).lineLimit(1)
    }

    private func menu(_ item: ClipItem) -> some View {
        Menu {
            let changes = item.plainText.utf8.count > 200_000 ? []
                : ClipTransform.allCases.filter { $0.apply(item.plainText) != nil }
            Button("Paste as Plain Text") { perform(.paste(.plain)) }.disabled(item.plainText.isEmpty)
            if !changes.isEmpty {
                Menu("Paste As") { ForEach(changes) { t in Button(t.title) { perform(.transform(t)) } } }
            }
            Button("Copy") { perform(.copy) }
            if item.kind == .url { Button("Open Link") { perform(.open) } }
            if item.kind == .file { Button("Show in Finder") { perform(.open) } }
            Divider()
            if item.kind != .image && item.kind != .file { Button("Edit…  ⌘E") { perform(.edit) } }
            if !item.plainText.isEmpty { Button("Save as Snippet") { perform(.snippet) } }
            Button(item.pinned ? "Unpin" : "Pin") { perform(.pin) }
            Divider()
            Button("Delete  ⌘⌫", role: .destructive) { perform(.delete) }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("More actions")
    }
}

extension NSColor {
    /// `#RGB`, `#RRGGBB` or `#RRGGBBAA`.
    convenience init?(clipHex: String) {
        let s = clipHex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ClipCapture.isColor(s) else { return nil }
        var hex = String(s.dropFirst())
        if hex.count == 3 { hex = hex.map { "\($0)\($0)" }.joined() }
        if hex.count == 6 { hex += "FF" }
        guard let v = UInt32(hex, radix: 16) else { return nil }
        self.init(srgbRed: CGFloat(v >> 24) / 255, green: CGFloat(v >> 16 & 0xFF) / 255,
                  blue: CGFloat(v >> 8 & 0xFF) / 255, alpha: CGFloat(v & 0xFF) / 255)
    }
}
