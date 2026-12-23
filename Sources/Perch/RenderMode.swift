import AppKit
import Foundation

/// Switches the UI into a state suitable for documentation images.
///
/// Only `--render-ui` turns this on; the shipping app never does. Three things
/// need it. `ImageRenderer` cannot draw a live `TextField`, so the process
/// search box comes out as an empty placeholder bar. The harness runs from a
/// loose binary rather than an app bundle, so the version reads `0.0.0`. And
/// the process list would otherwise name whatever happens to be running on the
/// machine that produced the screenshot.
enum RenderMode {
    /// True only while `--render-ui` is drawing.
    static var isActive = false

    /// Version shown in place of the bundle's, which is absent under the harness.
    static var version = "1.10.2"

    /// A representative process list, so screenshots do not expose the apps
    /// running on the machine that rendered them.
    static let demoProcesses: [(name: String, bundleID: String, cpu: Double,
                                memory: UInt64, children: Int)] = [
        ("System",  "",                          11.01,             0,  0),
        ("Safari",  "com.apple.Safari",           6.42, 1_180_000_000, 14),
        ("Mail",    "com.apple.mail",             3.18,   940_000_000,  6),
        ("Music",   "com.apple.Music",            1.27,   612_000_000,  4),
        ("Notes",   "com.apple.Notes",            0.44,   288_000_000,  0),
        ("Perch",   "com.ishanmalu.perch",        0.08,    41_000_000,  0),
    ]

    /// A plausible 60-sample trace, so documentation images show the shape the
    /// sparklines take in use rather than the flat line a few seconds of
    /// sampling produces.
    static func demoHistory(seed: Int, base: Double, swing: Double) -> [Double] {
        (0..<60).map { i in
            let t = Double(i) / 6.0 + Double(seed)
            let wave = sin(t) * 0.55 + sin(t * 2.7 + 1.3) * 0.30 + sin(t * 0.6) * 0.15
            return max(2, min(100, base + wave * swing))
        }
    }

    /// A made-up clipboard history, so images never show a real one.
    static let demoClips: [ClipItem] = {
        func clip(_ kind: ClipItem.Kind, _ text: String, _ app: String, minutes: Double, pinned: Bool = false,
                  files: [String]? = nil) -> ClipItem {
            ClipItem(kind: kind, text: text, sourceName: app, date: Date().addingTimeInterval(-60 * minutes),
                     pinned: pinned, hash: text, filePaths: files)
        }
        return [
            clip(.text, "12 Harbour Street, 00100 Helsinki", "Contacts", minutes: 900, pinned: true),
            clip(.text, "Thanks for sending this over. I read it on the train this morning and it looks good to me.\n\n"
                 + "Two small things: the dates on page 3 are a week out, and the budget table is missing the travel row.", "Mail", minutes: 2),
            clip(.url, "https://github.com/ishanmalu/Perch", "Safari", minutes: 6),
            clip(.color, "#3B82F6", "Figma", minutes: 14),
            clip(.file, "/Users/me/Documents/Budget 2026.numbers", "Finder", minutes: 31, files: ["/Users/me/Documents/Budget 2026.numbers"]),
            clip(.text, "brew install --cask perch", "Terminal", minutes: 48),
            clip(.text, "Meeting moved to 14:30, same room", "Messages", minutes: 65),
        ]
    }()

    /// A representative Wi-Fi link for documentation images.
    static let demoWiFi = WiFiLink(
        interfaceName: "Wi-Fi", linkRateMbps: 780, rssi: -47, noise: -94,
        channel: 36, band: "5 GHz", widthMHz: 80,
        standard: "Wi-Fi 6", security: "WPA3")

    /// A representative set of apps making noise, for documentation images.
    static let demoAudio = ["Music", "Safari", "Discord"]

    /// Resolves an installed app's icon, falling back to the generic
    /// application icon rather than the blank document one.
    static func icon(forBundleID id: String) -> NSImage? {
        if !id.isEmpty,
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            return standardRange(NSWorkspace.shared.icon(forFile: url.path))
        }
        return nil
    }

    /// Some app icons are HDR, and a rendered picture that holds one comes out
    /// with everything else dimmed.
    private static func standardRange(_ icon: NSImage) -> NSImage {
        let side = 64
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return icon }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        icon.draw(in: CGRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage().map { NSImage(cgImage: $0, size: CGSize(width: 32, height: 32)) } ?? icon
    }
}
