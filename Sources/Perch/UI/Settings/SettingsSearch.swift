import Foundation

/// Finds a setting by name, so nobody has to guess which page it is on.
/// `also` holds other words people use for the same thing.
struct SettingsEntry: Identifiable {
    let tab: SettingsTab
    let title: String
    let also: String
    var id: String { tab.rawValue + title }

    private init(_ tab: SettingsTab, _ title: String, _ also: String = "") {
        self.tab = tab; self.title = title; self.also = also
    }

    static let all: [SettingsEntry] = [
        .init(.general, "Launch at login", "startup start open automatically"),
        .init(.general, "Menu bar shows", "icon cpu memory network battery figure"),
        .init(.general, "Night mode schedule", "warm blue light sunset f.lux"),
        .init(.general, "Screen cleaning", "wipe black white keyboard trackpad lock"),
        .init(.general, "Updates", "version check automatically release notes"),
        .init(.general, "Permissions", "accessibility screen recording device control override privacy"),
        .init(.displays, "Resolution and refresh rate", "hz hidpi scaling mode"),
        .init(.displays, "Display presets", "save desk setup"),
        .init(.displays, "Arrangement", "mirror position main monitor"),
        .init(.displays, "Extra brightness", "xdr hdr boost"),
        .init(.displays, "Monitor controls", "ddc contrast volume input external"),
        .init(.windows, "Snap to screen edges", "drag tile snapping"),
        .init(.windows, "Gap between windows", "spacing margin padding"),
        .init(.windows, "Window animation", "animate moves"),
        .init(.windows, "Layouts", "tile halves thirds quarters pane"),
        .init(.windows, "Workspaces", "restore save open apps"),
        .init(.windows, "Window switcher", "alt-tab alt tab previews cmd"),
        .init(.windows, "Screenshots", "capture save folder png"),
        .init(.windows, "Keep awake", "sleep caffeine prevent amphetamine"),
        .init(.menuBar, "Hide menu bar icons", "tuck chevron bartender"),
        .init(.menuBar, "Focus timer", "pomodoro break do not disturb"),
        .init(.menuBar, "Next meeting", "calendar join event"),
        .init(.clipboard, "Clipboard history", "copy paste record keep clips clear"),
        .init(.clipboard, "Copied images", "pictures searchable text ocr"),
        .init(.clipboard, "Ignored apps", "privacy passwords keys tokens secrets exclude"),
        .init(.clipboard, "Snippets", "expand trigger text replacement"),
        .init(.battery, "Battery saver", "low power energy"),
        .init(.battery, "Battery health", "cycles capacity condition"),
        .init(.battery, "Charge limit", "stop charging 80"),
        .init(.apps, "Uninstall an app", "remove delete leftovers"),
        .init(.disk, "Disk clean", "cache storage space free trash folders"),
        .init(.shortcuts, "Keyboard shortcuts", "hotkeys keys rebind defaults"),
        .init(.shortcuts, "Excluded apps", "games disable shortcuts"),
    ]

    /// Every word typed has to appear. Matches in the name come first.
    static func matching(_ query: String) -> [SettingsEntry] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        func has(_ text: String) -> Bool { words.allSatisfy { text.localizedStandardContains($0) } }
        let named = all.filter { has($0.title) }
        return named + all.filter { !has($0.title) && has("\($0.title) \($0.also) \($0.tab.title)") }
    }
}
