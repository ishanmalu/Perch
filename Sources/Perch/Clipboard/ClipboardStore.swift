import AppKit
import Combine
import ImageIO

/// Watches the clipboard and keeps a persisted, de-duplicated history.
///
/// The list lives on the main thread. Encoding, image work and disk access
/// happen on `ClipFiles`' queue.
final class ClipboardStore: ObservableObject {
    /// Test and rendering runs get an empty folder and a private clipboard, so
    /// they can never read or change someone's real history.
    static let shared: ClipboardStore = {
        guard RenderMode.isActive || CommandLine.arguments.contains("--try-clipboard") else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            return ClipboardStore(dir: base.appendingPathComponent("Perch", isDirectory: true), pasteboard: .general)
        }
        return ClipboardStore(dir: FileManager.default.temporaryDirectory
            .appendingPathComponent("perch-test-\(UUID().uuidString)", isDirectory: true), pasteboard: .withUniqueName())
    }()

    @Published private(set) var items: [ClipItem] = []
    /// Clips just removed, still recoverable for a few seconds.
    @Published private(set) var removed: [ClipItem] = []

    let files: ClipFiles

    private var timer: Timer?
    private var expiryTimer: Timer?
    private let pasteboard: NSPasteboard
    private var lastChangeCount: Int
    private var appObserver: NSObjectProtocol?
    /// Every app that was in front since the last look at the clipboard.
    private var recentApps: Set<String> = []
    private var pendingSave: DispatchWorkItem?
    private var forget: DispatchWorkItem?
    private var readingText = false

    init(dir: URL, pasteboard: NSPasteboard) {
        self.pasteboard = pasteboard
        lastChangeCount = pasteboard.changeCount
        files = ClipFiles(dir: dir)
        items = files.load()
        removeExpired()
        // The app can run for weeks, so expiry can't be left to the next launch.
        let t = Timer(timeInterval: 3600, repeats: true) { [weak self] _ in self?.removeExpired() }
        t.tolerance = 600
        RunLoop.main.add(t, forMode: .common)
        expiryTimer = t
    }

    // MARK: - Lifecycle

    func start() {
        guard Prefs.shared.clipboardEnabled else { stop(); return }
        let wasRunning = timer != nil
        timer?.invalidate()
        // What was copied while recording was off stays unrecorded. A restart
        // to change the interval must not skip a copy, so only then reset.
        if !wasRunning { lastChangeCount = pasteboard.changeCount }
        noteFrontApp()
        if appObserver == nil {
            appObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
                    self?.noteFrontApp()
                }
        }
        let t = Timer(timeInterval: EnergySaver.shared.isActive ? 2 : 0.75, repeats: true) { [weak self] _ in self?.poll() }
        t.tolerance = 0.25   // let macOS coalesce wake-ups
        RunLoop.main.add(t, forMode: .common)
        timer = t
        readNextImage()
    }

    func stop() {
        timer?.invalidate(); timer = nil
        if let appObserver { NSWorkspace.shared.notificationCenter.removeObserver(appObserver) }
        appObserver = nil
        recentApps = []
    }

    /// Finishes pending writes. Called on quit.
    func flush() {
        forgetRemoved()
        pendingSave?.cancel(); pendingSave = nil
        let list = items
        files.queue.sync { files.write(list) }
    }

    /// Non-nil when the user has told macOS not to let Perch read copies.
    /// The default state is left alone: macOS does not block it today.
    static var accessProblem: String? {
        guard #available(macOS 15.4, *) else { return nil }
        switch NSPasteboard.general.accessBehavior {
        case .alwaysDeny: return "macOS is not letting Perch see what you copy."
        case .ask: return "macOS asks each time Perch looks at the clipboard."
        default: return nil
        }
    }

    // MARK: - Capture

    private func noteFrontApp() {
        if let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier { recentApps.insert(id) }
    }

    func poll() {
        let pb = pasteboard
        noteFrontApp()
        let recent = recentApps
        let front = NSWorkspace.shared.frontmostApplication
        recentApps = front?.bundleIdentifier.map { [$0] } ?? []

        guard pb.changeCount != lastChangeCount else { return }
        lastChangeCount = pb.changeCount
        PasteQueue.shared.clipboardChanged()

        let types = pb.types?.map(\.rawValue) ?? []
        guard !ClipCapture.isPrivate(types) else { return }
        let declared = pb.string(forType: ClipCapture.sourceType)
        guard !ClipCapture.isIgnored(recentApps: recent, source: declared,
                                     ignored: Prefs.shared.clipboardIgnoredApps) else { return }

        let id = declared ?? front?.bundleIdentifier
        let name = declared.flatMap { d in
            NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == d }?.localizedName
        } ?? front?.localizedName
        record(pb, sourceApp: id, sourceName: name)
    }

    private func record(_ pb: NSPasteboard, sourceApp: String?, sourceName: String?) {
        if let urls = pb.readObjects(forClasses: [NSURL.self]) as? [URL], let first = urls.first, first.isFileURL {
            let paths = urls.filter(\.isFileURL).map(\.path)
            let text = paths.joined(separator: "\n")
            insert(ClipItem(kind: .file, text: text, sourceApp: sourceApp, sourceName: sourceName,
                            date: Date(), hash: ClipFiles.digest(text), filePaths: paths))
            return
        }

        if let s = pb.string(forType: .string), s.contains(where: { !$0.isWhitespace }) {
            guard s.utf8.count <= ClipCapture.maxTextBytes else { return }
            if Prefs.shared.clipboardSkipSecrets, ClipCapture.looksSecret(s) {
                Notifier.show("Skipped a copied secret", "It looked like a key or token, so Perch did not store it.", duration: 2)
                return
            }
            var item = ClipItem(kind: ClipCapture.kind(of: s), text: s, sourceApp: sourceApp, sourceName: sourceName,
                                date: Date(), hash: ClipFiles.digest(s))
            var formats: [String: Data] = [:]
            for type in ClipCapture.richTypes {
                if let d = pb.data(forType: .init(type)), d.count <= ClipCapture.maxRichBytes { formats[type] = d }
            }
            files.queue.async { [files] in
                item.richFile = files.storeRich(formats, hash: item.hash)
                let done = item
                DispatchQueue.main.async { self.insert(done) }
            }
            return
        }

        guard Prefs.shared.clipboardStoreImages else { return }
        // PNG first: it is stored as is, where TIFF has to be converted.
        let png = pb.data(forType: .png)
        guard let data = png ?? pb.data(forType: .tiff), data.count <= ClipCapture.maxImageBytes else { return }
        files.queue.async { [files] in
            guard var item = files.storeImage(data, isPNG: png != nil) else { return }
            item.sourceApp = sourceApp
            item.sourceName = sourceName
            let done = item
            DispatchQueue.main.async { self.insert(done); self.readNextImage() }
        }
    }

    func insert(_ item: ClipItem) {
        var list = items
        if let i = list.firstIndex(where: { $0.hash == item.hash }) {
            // Copying something already in history floats it to the top. The
            // newest formatting wins; the words found in an image are kept.
            var existing = list.remove(at: i)
            existing.date = Date()
            existing.richFile = item.richFile ?? existing.richFile
            list.append(existing)
        } else {
            list.append(item)
        }
        replace(with: list)
    }

    /// Sorts, applies the size limit, drops payloads nothing uses, and saves.
    private func replace(with list: [ClipItem]) {
        let (kept, dropped) = Self.trimmed(list, limit: Prefs.shared.clipboardLimit)
        items = kept
        discardPayloads(of: dropped)
        save()
    }

    /// Pure, self-tested. Pinned first, then newest; pins never count
    /// towards the limit.
    static func trimmed(_ list: [ClipItem], limit: Int) -> (kept: [ClipItem], dropped: [ClipItem]) {
        let pinned = list.filter(\.pinned).sorted { $0.date > $1.date }
        let rest = list.filter { !$0.pinned }.sorted { $0.date > $1.date }
        let n = max(10, limit)
        return (pinned + rest.prefix(n), Array(rest.dropFirst(n)))
    }

    private func discardPayloads(of gone: [ClipItem]) {
        guard !gone.isEmpty else { return }
        let kept = items + removed
        files.queue.async { [files] in files.removePayloads(of: gone, unlessUsedBy: kept) }
    }

    private func removeExpired() {
        let days = Prefs.shared.clipboardKeepDays
        guard days > 0 else { return }
        let cutoff = Date().addingTimeInterval(-Double(days) * 86400)
        let expired = items.filter { !$0.pinned && $0.date < cutoff }
        guard !expired.isEmpty else { return }
        items.removeAll { !$0.pinned && $0.date < cutoff }
        discardPayloads(of: expired)
        save()
    }

    // MARK: - Words in images

    /// Reads one image at a time, so a history full of screenshots never turns
    /// into a burst of work. Paused in battery saver.
    private func readNextImage() {
        guard !readingText, timer != nil, Prefs.shared.clipboardReadImages, !EnergySaver.shared.isActive,
              let item = items.first(where: { $0.kind == .image && $0.imageText == nil }) else { return }
        readingText = true
        let url = files.imageURL(item)
        DispatchQueue.global(qos: .background).async {
            var words = ""
            if let url, let source = CGImageSourceCreateWithURL(url as CFURL, nil),
               let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                words = Screenshot.recognizeText(in: cg)
            }
            // A screenshot of a key is no less a key once it is text.
            if ClipCapture.containsSecret(words) { words = "" }
            DispatchQueue.main.async {
                self.readingText = false
                if let i = self.items.firstIndex(where: { $0.id == item.id }) {
                    self.items[i].imageText = words
                    self.save()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.readNextImage() }
            }
        }
    }

    // MARK: - Putting clips back

    enum Style { case original, plain }

    /// True while the clipboard still holds what Perch last put there or saw.
    var isCurrent: Bool { pasteboard.changeCount == lastChangeCount }

    /// Puts clips on the clipboard without recording them again. Several
    /// become one: files stay files, anything else is joined line by line.
    func copy(_ picked: [ClipItem], style: Style = .original) {
        guard let first = picked.first else { return }
        let pb = pasteboard
        pb.clearContents()
        if style == .original, picked.allSatisfy({ $0.kind == .file }) {
            pb.writeObjects(picked.flatMap(Self.pastePaths).map { URL(fileURLWithPath: $0) as NSURL })
        } else if style == .original, picked.count == 1, first.kind == .image {
            // macOS offers TIFF to older apps from the PNG by itself.
            if let url = files.imageURL(first), let png = try? Data(contentsOf: url) { pb.setData(png, forType: .png) }
        } else {
            let entry = NSPasteboardItem()
            if style == .original, picked.count == 1 {
                for (type, data) in files.rich(first) { entry.setData(data, forType: .init(type)) }
            }
            entry.setString(Self.joined(picked), forType: .string)
            if let app = first.sourceApp, picked.count == 1 { entry.setString(app, forType: ClipCapture.sourceType) }
            pb.writeObjects([entry])
        }
        lastChangeCount = pb.changeCount
        touch(picked)
    }

    func copy(text: String) {
        let pb = pasteboard
        pb.clearContents()
        pb.setString(text, forType: .string)
        lastChangeCount = pb.changeCount
    }

    /// Pure, self-tested.
    static func joined(_ picked: [ClipItem]) -> String {
        picked.map(\.plainText).filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// Something just used is likely to be wanted again.
    private func touch(_ picked: [ClipItem]) {
        let ids = Set(picked.map(\.id))
        let now = Date()
        replace(with: items.map { item in
            guard ids.contains(item.id) else { return item }
            var used = item
            used.date = now
            return used
        })
    }

    /// Files to put back on the pasteboard: absolute paths only.
    static func pastePaths(_ item: ClipItem) -> [String] {
        let paths = item.filePaths ?? item.text.split(separator: "\n").map(String.init)
        return paths.filter { $0.hasPrefix("/") }
    }

    // MARK: - Editing

    func togglePin(_ picked: [ClipItem]) {
        let ids = Set(picked.map(\.id))
        let pin = picked.contains { !$0.pinned }
        replace(with: items.map { item in
            guard ids.contains(item.id) else { return item }
            var changed = item
            changed.pinned = pin
            return changed
        })
    }

    /// Replaces a clip's text. The formatted versions no longer match, so they go.
    func edit(_ item: ClipItem, text: String) {
        guard let i = items.firstIndex(where: { $0.id == item.id }), item.kind != .image, item.kind != .file,
              text.contains(where: { !$0.isWhitespace }), text != items[i].text else { return }
        var list = items
        let old = list[i]
        list[i].text = text
        list[i].kind = ClipCapture.kind(of: text)
        list[i].hash = ClipFiles.digest(text)
        list[i].richFile = nil
        list[i].date = Date()
        let edited = list[i]
        // Editing one clip into the same text as another leaves one of them.
        list.removeAll { $0.hash == edited.hash && $0.id != edited.id }
        replace(with: list)
        discardPayloads(of: [old])
    }

    func delete(_ picked: [ClipItem]) {
        let ids = Set(picked.map(\.id))
        remove { ids.contains($0.id) }
    }

    func clearAll(keepPinned: Bool = true) { remove { !keepPinned || !$0.pinned } }

    private func remove(where gone: (ClipItem) -> Bool) {
        let out = items.filter(gone)
        guard !out.isEmpty else { return }
        forgetRemoved()
        items.removeAll(where: gone)
        removed = out
        save()
        // The files go once the chance to undo has passed.
        let work = DispatchWorkItem { [weak self] in self?.forgetRemoved() }
        forget = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: work)
    }

    func undoRemove() {
        guard !removed.isEmpty else { return }
        forget?.cancel(); forget = nil
        let back = removed.filter { r in !items.contains { $0.hash == r.hash } }
        removed = []
        replace(with: items + back)
    }

    private func forgetRemoved() {
        forget?.cancel(); forget = nil
        let gone = removed
        guard !gone.isEmpty else { return }
        removed = []
        discardPayloads(of: gone)
    }

    // MARK: - Persistence

    /// Several changes in a row become one write.
    private func save() {
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let list = self.items
            self.files.queue.async { [files = self.files] in files.write(list) }
        }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }
}
