import AppKit
import ApplicationServices

/// Names and links for the System Settings pages Perch sends people to.
///
/// Apple has renamed the permission behind window control twice in the 27
/// releases. Telling someone to look for "Accessibility" on 27.3 sends them to
/// a page Perch can never appear on, so the name follows the running system.
enum SystemSettings {
    /// The permission that allows moving windows and pressing keys.
    static var controlPermission: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return controlPermission(major: v.majorVersion, minor: v.minorVersion)
    }

    /// Pure, self-tested.
    static func controlPermission(major: Int, minor: Int) -> String {
        guard major >= 27 else { return "Accessibility" }
        return major > 27 || minor >= 3 ? "System & App Protection Override" : "Device Control and Data Access"
    }

    /// The link kept its old name; on 27.3 it opens the renamed page.
    static let controlPane = "Privacy_Accessibility"
    static let pasteboardPane = "Privacy_Pasteboard"

    static func openPrivacy(_ pane: String) {
        open("x-apple.systempreferences:com.apple.preference.security?\(pane)")
    }

    static func openMenuBar() {
        open("x-apple.systempreferences:com.apple.ControlCenter-Settings.extension")
    }

    private static func open(_ link: String) {
        if let url = URL(string: link) { NSWorkspace.shared.open(url) }
    }
}
