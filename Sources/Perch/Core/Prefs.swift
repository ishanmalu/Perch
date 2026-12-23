import AppKit
import Combine

/// Lightweight UserDefaults-backed settings store.
final class Prefs: ObservableObject {
    static let shared = Prefs()
    private let d = UserDefaults.standard

    private func get<T>(_ key: String, _ fallback: T) -> T { d.object(forKey: key) as? T ?? fallback }
    private func set<T>(_ key: String, _ value: T) { d.set(value, forKey: key); objectWillChange.send() }

    // MARK: Clipboard
    var clipboardEnabled: Bool { get { get("clip.enabled", true) } set { set("clip.enabled", newValue) } }
    var clipboardLimit: Int { get { get("clip.limit", 200) } set { set("clip.limit", newValue) } }
    var clipboardKeepDays: Int { get { get("clip.keepDays", 30) } set { set("clip.keepDays", newValue) } }
    var clipboardStoreImages: Bool { get { get("clip.images", true) } set { set("clip.images", newValue) } }
    /// Skip anything that pattern-matches an API key, token, or private key.
    var clipboardSkipSecrets: Bool { get { get("clip.skipSecrets", true) } set { set("clip.skipSecrets", newValue) } }
    var clipboardPasteOnPick: Bool { get { get("clip.pasteOnPick", true) } set { set("clip.pasteOnPick", newValue) } }
    /// Read the words in copied images on this Mac, so they can be searched.
    var clipboardReadImages: Bool { get { get("clip.readImages", true) } set { set("clip.readImages", newValue) } }
    /// Bundle IDs we never record from (password managers etc).
    var clipboardIgnoredApps: [String] {
        get { get("clip.ignored", ["com.apple.keychainaccess", "com.1password.1password", "com.agilebits.onepassword7"]) }
        set { set("clip.ignored", newValue) }
    }

    /// Expand typed triggers into saved text.
    var snippetsEnabled: Bool { get { get("snip.enabled", false) } set { set("snip.enabled", newValue) } }

    // MARK: Windows
    var windowGap: Int { get { get("win.gap", 0) } set { set("win.gap", newValue) } }
    var respectStageManager: Bool { get { get("win.stage", true) } set { set("win.stage", newValue) } }
    var animateWindows: Bool { get { get("win.animate", false) } set { set("win.animate", newValue) } }
    /// Ask which window goes in which pane before tiling, rather than filling
    /// panes from the stacking order. Only asks when there is a choice to make.
    var askBeforeTiling: Bool { get { get("win.askTiling", true) } set { set("win.askTiling", newValue) } }

    /// Drag a window against a screen edge to tile it.
    var snapEnabled: Bool { get { get("win.snap", true) } set { set("win.snap", newValue) } }

    /// Bundle IDs left alone by snapping, window shortcuts and the switcher —
    /// games, VMs and remote desktops that want those keys for themselves.
    var excludedApps: [String] { get { get("win.excluded", []) } set { set("win.excluded", newValue) } }
    func isExcluded(pid: pid_t) -> Bool {
        guard let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return false }
        return excludedApps.contains(id)
    }
    var frontmostIsExcluded: Bool {
        guard let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else { return false }
        return excludedApps.contains(id)
    }

    // MARK: Onboarding
    var onboardingDone: Bool { get { get("onboarding.done", false) } set { set("onboarding.done", newValue) } }
    /// Whether window control was allowed the last time Perch started.
    var hadControlPermission: Bool { get { get("ax.had", false) } set { set("ax.had", newValue) } }
    var iconHiddenExplained: Bool { get { get("icon.hiddenExplained", false) } set { set("icon.hiddenExplained", newValue) } }
    /// Last Settings sidebar page, restored on the next open.
    var settingsTab: String { get { get("settings.tab", "general") } set { set("settings.tab", newValue) } }

    // MARK: Screenshots
    /// Where captures are written. Empty means Pictures/Perch.
    var screenshotFolder: String? {
        get { let v: String = get("shot.folder", ""); return v.isEmpty ? nil : v }
        set { set("shot.folder", newValue ?? "") }
    }
    var screenshotToFile: Bool { get { get("shot.toFile", true) } set { set("shot.toFile", newValue) } }
    var screenshotToClipboard: Bool { get { get("shot.toClipboard", true) } set { set("shot.toClipboard", newValue) } }
    /// Stay armed after a capture so several can be taken in a row. The reason
    /// this tool exists alongside the built-in one.
    var screenshotBurst: Bool { get { get("shot.burst", true) } set { set("shot.burst", newValue) } }

    /// "mp4" or "gif".
    var recordFormat: String { get { get("rec.format", "mp4") } set { set("rec.format", newValue) } }

    // MARK: Keep awake
    /// Let the screen sleep while the machine keeps working — the right choice
    /// for a long download, the wrong one for a presentation.
    var allowDisplaySleep: Bool { get { get("wake.displaySleep", false) } set { set("wake.displaySleep", newValue) } }
    /// Which condition starts a session on its own; see SleepTrigger.
    var wakeTrigger: String { get { get("wake.trigger", "manual") } set { set("wake.trigger", newValue) } }
    /// Bundle identifier watched by the app trigger.
    var wakeTriggerApp: String { get { get("wake.triggerApp", "") } set { set("wake.triggerApp", newValue) } }
    /// Percent of total CPU at or above which the CPU trigger holds.
    var wakeTriggerCPU: Int { get { get("wake.triggerCPU", 25) } set { set("wake.triggerCPU", newValue) } }
    /// End a session when the battery falls this low. Nil disables it.
    var endOnLowBattery: Int? {
        get { let v = get("wake.lowBattery", 10); return v > 0 ? v : nil }
        set { set("wake.lowBattery", newValue ?? 0) }
    }

    // MARK: System
    /// Icon-only by default — a narrow status item is far less likely to get
    /// pushed off a crowded menu bar or hidden behind the notch.
    var menuBarStat: String { get { get("sys.menuStat", "none") } set { set("sys.menuStat", newValue) } }
    /// Perch battery saver: "off", "onBattery" or "always". See EnergySaver.
    var batterySaver: String { get { get("battery.saver", "off") } set { set("battery.saver", newValue) } }
    var sampleInterval: Double { get { get("sys.interval", 2.0) } set { set("sys.interval", newValue) } }

    // MARK: Menu bar
    var menuHiderEnabled: Bool { get { get("menu.hider", false) } set { set("menu.hider", newValue) } }
    var menuHiderStartCollapsed: Bool { get { get("menu.hiderCollapsed", true) } set { set("menu.hiderCollapsed", newValue) } }
    /// Seconds after showing before icons tuck away again; 0 never.
    var menuHiderAutoCollapse: Int { get { get("menu.hiderAuto", 10) } set { set("menu.hiderAuto", newValue) } }

    // MARK: Focus
    var focusMinutes: Int { get { get("focus.work", 25) } set { set("focus.work", newValue) } }
    var breakMinutes: Int { get { get("focus.break", 5) } set { set("focus.break", newValue) } }
    var focusUsesShortcuts: Bool { get { get("focus.shortcuts", true) } set { set("focus.shortcuts", newValue) } }
    var calendarEnabled: Bool { get { get("cal.enabled", false) } set { set("cal.enabled", newValue) } }

    // MARK: Updates
    /// Off by default — the network check is opt-in, not assumed.
    var autoCheckUpdates: Bool { get { get("update.auto", false) } set { set("update.auto", newValue) } }

    // MARK: Switcher
    /// What Alt-Tab shows: live thumbnails, or a compact title list.
    var switcherStyle: SwitcherStyle {
        get { SwitcherStyle(rawValue: get("switcher.style", "thumbnails")) ?? .thumbnails }
        set { set("switcher.style", newValue.rawValue) }
    }
    /// The separate title-list switcher on its own shortcut. Can be turned off
    /// entirely for anyone who only wants Alt-Tab.
    var listSwitcherEnabled: Bool { get { get("switcher.listEnabled", true) } set { set("switcher.listEnabled", newValue) } }

    // MARK: Night mode
    var nightTemperature: Double { get { get("night.kelvin", 3600.0) } set { set("night.kelvin", newValue) } }
    var nightSchedule: Int { get { get("night.schedule", 0) } set { set("night.schedule", newValue) } }
    var nightFromMinutes: Int { get { get("night.from", 20 * 60) } set { set("night.from", newValue) } }
    var nightToMinutes: Int { get { get("night.to", 7 * 60) } set { set("night.to", newValue) } }

    // MARK: Screen clean
    var screenCleanColor: String { get { get("screen.color", "black") } set { set("screen.color", newValue) } }
    var keyboardCleanSeconds: Int { get { get("kb.seconds", 30) } set { set("kb.seconds", newValue) } }

    // MARK: Disk clean targets (JSON-encoded)
    var diskTargets: [DiskTarget] {
        get {
            guard let raw = d.data(forKey: "disk.targets"),
                  let v = try? JSONDecoder().decode([DiskTarget].self, from: raw) else { return DiskTarget.defaults }
            return v
        }
        set {
            d.set(try? JSONEncoder().encode(newValue), forKey: "disk.targets")
            objectWillChange.send()
        }
    }

    // MARK: Hotkeys
    func hotkey(_ id: String) -> HotkeySpec? {
        guard let raw = d.data(forKey: "hk.\(id)") else { return HotkeySpec.defaults[id] }
        if raw.isEmpty { return nil }   // cleared by the user
        guard let v = try? JSONDecoder().decode(HotkeySpec.self, from: raw) else { return HotkeySpec.defaults[id] }
        return v
    }
    func setHotkey(_ id: String, _ spec: HotkeySpec?) {
        if let spec, let data = try? JSONEncoder().encode(spec) { d.set(data, forKey: "hk.\(id)") }
        else { d.set(Data(), forKey: "hk.\(id)") }
        objectWillChange.send()
    }
    /// Drops every customised shortcut back to its default.
    func resetHotkeys() {
        for key in d.dictionaryRepresentation().keys where key.hasPrefix("hk.") { d.removeObject(forKey: key) }
        objectWillChange.send()
    }
    /// The other action already using this combination, if any.
    func hotkeyOwner(of spec: HotkeySpec, except id: String) -> String? {
        HotkeySpec.defaults.keys.sorted().first { $0 != id && hotkey($0) == spec }
    }
}
