import AppKit
import Combine

/// Removes an app together with what it leaves behind in ~/Library.
///
/// Everything goes to the Trash, never straight to deletion, so a wrong guess
/// is one drag away from undone. Only folders named after the app's exact
/// bundle identifier, or exactly after the app, are offered — and each one is
/// a checkbox the user can untick before anything moves.
final class AppUninstaller: ObservableObject {
    static let shared = AppUninstaller()

    struct Leftover: Identifiable, Hashable {
        var url: URL
        var size: Int64
        var selected = true
        var id: URL { url }
        var kind: String { url.deletingLastPathComponent().lastPathComponent }
    }

    typealias App = (url: URL, name: String, bundleID: String, icon: NSImage, size: Int64)
    @Published private(set) var app: App?
    @Published var leftovers: [Leftover] = []
    @Published private(set) var scanning = false
    /// Waiting for the app to quit, or moving its files.
    @Published private(set) var working = false

    static let searchRoots = [
        "Application Support", "Caches", "Preferences", "Containers", "Group Containers",
        "Saved Application State", "Logs", "HTTPStorages", "WebKit", "LaunchAgents",
        "Application Scripts", "Cookies",
    ]

    /// Pure, self-tested. A leftover must be named for the bundle id itself
    /// (optionally with a suffix like `.plist`, `.savedState` or a team
    /// prefix for group containers), or exactly for the app. Never a prefix
    /// match on the name: "Notes" must not catch "NotesSync".
    static func isLeftover(_ filename: String, bundleID: String, appName: String) -> Bool {
        isIDMatch(filename, bundleID: bundleID) || isNameMatch(filename, appName: appName)
    }

    /// Suffixes macOS and apps add to a bundle-id-named item.
    static let knownSuffixes = [".plist", ".savedstate", ".binarycookies", ".sfl2", ".sfl3", ".log"]

    /// Named for the bundle id: exactly, with a known suffix, or as a group
    /// container (`group.<id>` or a ten-character team id before it).
    static func isIDMatch(_ filename: String, bundleID: String) -> Bool {
        guard isPlausibleBundleID(bundleID) else { return false }
        let f = filename.lowercased(), b = bundleID.lowercased()
        if f == b || knownSuffixes.contains(where: { f == b + $0 }) { return true }
        if f == "group." + b { return true }
        let parts = filename.split(separator: ".", maxSplits: 1)
        if parts.count == 2, parts[0].count == 10, parts[0].allSatisfy({ $0.isUppercase || $0.isNumber }),
           parts[1].lowercased() == b { return true }
        return false
    }

    /// Named exactly for the app. Less certain than an id match, so these
    /// start unticked.
    static func isNameMatch(_ filename: String, appName: String) -> Bool {
        appName.count >= 3 && filename.lowercased() == appName.lowercased()
    }

    /// Reverse-DNS with at least three parts, so an id like `com` or `group`
    /// can't match half of ~/Library.
    static func isPlausibleBundleID(_ id: String) -> Bool {
        let parts = id.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count >= 3 && parts.allSatisfy { p in
            !p.isEmpty && p.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        }
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.applicationBundle]
        panel.prompt = "Choose"
        panel.message = "Choose an app to uninstall"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        load(url)
    }

    func load(_ url: URL) {
        guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier else {
            Notifier.show("Not an app", url.lastPathComponent)
            return
        }
        if id.lowercased().hasPrefix("com.apple.") || url.path.hasPrefix("/System") {
            Notifier.show("That's part of macOS", "System apps can't be removed.")
            return
        }
        guard Self.isPlausibleBundleID(id) else {
            Notifier.show("Can't uninstall this app", "Its identifier \(id) is too generic to match its files safely.")
            return
        }
        // Another installed app claiming the same id would have its data and
        // its running copy caught up in this one's removal.
        let others = (NSWorkspace.shared.urlsForApplications(withBundleIdentifier: id))
            .filter { $0.standardizedFileURL.path != url.standardizedFileURL.path }
        if !others.isEmpty {
            Notifier.show("Can't uninstall this app",
                          "\(others[0].lastPathComponent) uses the same identifier, so its files can't be told apart.")
            return
        }
        if id.lowercased() == Bundle.main.bundleIdentifier?.lowercased() {
            Notifier.show("That's Perch", "Quit it and drag it to the Trash instead.")
            return
        }
        let name = (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
        app = (url, name, id, NSWorkspace.shared.icon(forFile: url.path), 0)
        leftovers = []
        scanning = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let appSize = Self.size(of: url)
            let found = Self.scan(bundleID: id, appName: name)
            DispatchQueue.main.async {
                guard let self, self.app?.url == url else { return }
                self.app?.size = appSize
                self.leftovers = found
                self.scanning = false
            }
        }
    }

    func clear() { app = nil; leftovers = [] }

    var totalSelected: Int64 {
        (app?.size ?? 0) + leftovers.filter(\.selected).reduce(0) { $0 + $1.size }
    }

    func uninstall() {
        guard let app, !working else { return }
        working = true
        Self.running(app.bundleID).forEach { $0.terminate() }
        trashOnceQuit(app, until: Date().addingTimeInterval(10))
    }

    private static func running(_ bundleID: String) -> [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).filter { !$0.isTerminated }
    }

    /// Waits for the app to quit without freezing the settings window. One
    /// that is asking about unsaved work stays open, so it is left alone
    /// rather than moved out from under the user or forced to quit.
    private func trashOnceQuit(_ app: App, until deadline: Date) {
        guard self.app?.url == app.url else { working = false; return }   // cancelled meanwhile
        if Self.running(app.bundleID).isEmpty { return trash(app) }
        guard Date() < deadline else {
            working = false
            Notifier.show("\(app.name) is still running",
                          "Nothing was moved. Quit it, then try again.", duration: 5)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.trashOnceQuit(app, until: deadline)
        }
    }

    private func trash(_ app: App) {
        // After a partial failure a retry only has what is still there to move.
        let urls = ([app.url] + leftovers.filter(\.selected).map(\.url))
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        NSWorkspace.shared.recycle(urls) { [weak self] trashed, error in
            DispatchQueue.main.async {
                self?.working = false
                if let error {
                    Notifier.show("Couldn't move everything", error.localizedDescription, duration: 4)
                    // Keep what is left on screen so it can be retried.
                    self?.dropMoved(app)
                    return
                } else {
                    Notifier.show("\(app.name) moved to the Trash",
                                  "\(trashed.count) item\(trashed.count == 1 ? "" : "s"), \(SystemMonitor.bytes(UInt64(max(0, self?.totalSelected ?? 0))))",
                                  duration: 3)
                }
                self?.clear()
            }
        }
    }

    private func dropMoved(_ moved: App) {
        guard app?.url == moved.url else { return }
        leftovers.removeAll { !FileManager.default.fileExists(atPath: $0.url.path) }
        if !FileManager.default.fileExists(atPath: moved.url.path) { app?.size = 0 }
    }

    private static func scan(bundleID: String, appName: String) -> [Leftover] {
        let lib = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library")
        var out: [Leftover] = []
        for root in searchRoots {
            let dir = lib.appendingPathComponent(root)
            guard let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            else { continue }
            for item in items {
                let name = item.lastPathComponent
                if isIDMatch(name, bundleID: bundleID) {
                    out.append(Leftover(url: item, size: size(of: item)))
                } else if isNameMatch(name, appName: appName) {
                    out.append(Leftover(url: item, size: size(of: item), selected: false))
                }
            }
        }
        return out.sorted { $0.size > $1.size }
    }

    private static func size(of url: URL) -> Int64 {
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isDirectoryKey]
        if let v = try? url.resourceValues(forKeys: Set(keys)), v.isDirectory != true {
            return Int64(v.totalFileAllocatedSize ?? 0)
        }
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys,
                                                     options: [], errorHandler: { _, _ in true }) else { return 0 }
        var total: Int64 = 0
        for case let f as URL in e {
            total += Int64((try? f.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
        }
        return total
    }
}
