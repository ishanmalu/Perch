import Foundation
import AppKit
import SwiftUI

/// `Perch --selftest` runs the safety-critical checks and exits non-zero on
/// failure. XCTest isn't available with Command Line Tools alone, so the checks
/// ship inside the binary and stay runnable on any machine, including CI.
enum SelfTest {
    private static var failures: [String] = []

    private static func expect(_ condition: Bool, _ what: String) {
        condition ? print("  ok   \(what)") : { failures.append(what); print("  FAIL \(what)") }()
    }

    /// `--probe-stats` dumps live readings so the collectors can be checked
    /// against Activity Monitor without building any UI first.
    static func probeStats() -> Never {
        SystemMonitor.shared.start()
        SystemMonitor.shared.setVisible(true, viewer: "probe")   // nothing samples without a viewer
        HardwareStats.shared.start()
        ProcessMonitor.shared.start()
        RunLoop.current.run(until: Date().addingTimeInterval(5))

        let hw = HardwareStats.shared
        print("CPU cores (\(hw.cores.count)):")
        for core in hw.cores {
            let bar = String(repeating: "█", count: Int(core.usage / 5)) 
            print(String(format: "  core %-2d %5.1f%%  %@", core.id, core.usage, bar))
        }
        print("\nGPU: \(hw.gpuName ?? "unknown") — "
              + (hw.gpuUsage.map { String(format: "%.0f%%", $0) } ?? "unreadable"))
        print(String(format: "Disk: read %@/s  write %@/s",
                     SystemMonitor.bytes(UInt64(hw.diskRead)),
                     SystemMonitor.bytes(UInt64(hw.diskWrite))))
        print("\nInterfaces:")
        for i in hw.interfaces.prefix(5) {
            print(String(format: "  %-16s in %@/s  out %@/s", (i.name as NSString).utf8String!,
                         SystemMonitor.bytes(UInt64(i.rateIn)), SystemMonitor.bytes(UInt64(i.rateOut))))
        }

        let groups = ProcessMonitor.shared.groups
        print("\nTop processes (\(groups.count) groups):")
        for g in groups.prefix(12) {
            let extra = g.childCount > 0 ? " +\(g.childCount)" : ""
            print(String(format: "  %-26s %5.2f%%  %@",
                         ((g.name + extra) as NSString).utf8String!, g.cpu,
                         SystemMonitor.bytes(g.memory)))
        }
        let total = groups.reduce(0.0) { $0 + $1.cpu }
        print(String(format: "\n  sum of groups: %.1f%%   system-wide: %.1f%%",
                     total, SystemMonitor.shared.snapshot.cpuUsed * Double(ProcessInfo.processInfo.activeProcessorCount)))
        exit(0)
    }

    /// `--probe-windows` reports what the layout code sees, which is otherwise
    /// invisible when a layout silently does nothing.
    static func probeWindows() -> Never {
        guard AX.isTrusted(prompt: false) else {
            print("Accessibility not granted — nothing to see."); exit(1)
        }
        let all = WindowManager.shared.orderedWindows()
        print("orderedWindows(): \(all.count)")
        for w in all.prefix(12) {
            let app = NSRunningApplication(processIdentifier: w.pid)?.localizedName ?? "?"
            let f = w.frame.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" } ?? "no frame"
            print("  \(app) — \(w.title.isEmpty ? "(untitled)" : w.title) — \(f)")
        }
        print("\nscreens: \(NSScreen.screens.count), main = \(NSScreen.main?.frame ?? .zero)")
        exit(0)
    }

    static func run() -> Never {
        print("Perch self-test\n")

        print("\nWindows and screens")
        let full = CGRect(x: 0, y: 25, width: 1440, height: 875)
        let twinWindows: [(id: CGWindowID, title: String, frame: CGRect?)] = [(1, "A", full), (2, "B", full), (3, "C", nil)]
        expect(AXWindow.bestMatch(twinWindows, title: "B", frame: full) == 2, "same-size windows are told apart by title")
        expect(AXWindow.bestMatch(twinWindows, title: "", frame: full) == 1, "frame alone when there is no title")
        expect(AXWindow.bestMatch(twinWindows, title: "C", frame: nil) == 3, "title alone when there is no frame")
        expect(WindowManager.isPlacement(full.offsetBy(dx: 3, dy: 0), target: full, landed: nil), "a window Perch placed keeps its undo")
        expect(!WindowManager.isPlacement(full.offsetBy(dx: 60, dy: 0), target: full, landed: full), "one moved since gets a new undo")
        expect(WindowSwitcher.holdModifier(for: .init(keyCode: 48, modifiers: NSEvent.ModifierFlags([.control, .shift]).rawValue), fallback: .option) == .control, "hold follows the shortcut")
        expect(WindowSwitcher.holdModifier(for: .init(keyCode: 105, modifiers: 0), fallback: .option) == nil, "a bare key can't be held")
        let places = [1, 0, 2].map { Workspace.Placement(bundleID: "a", appName: "A", index: $0, pane: Pane(0, 0, 1, 1), display: nil) }
        expect(Workspaces.split(places, windows: 2).ready.map(\.index) == [0, 1] && Workspaces.split(places, windows: 2).missing.map(\.index) == [2], "front windows are placed, the rest wait")
        let twinA = DisplayKey(vendor: 1, model: 2, serial: 0, uuid: "A"), twinB = DisplayKey(vendor: 1, model: 2, serial: 0, uuid: "B")
        let oldTwin = DisplayKey(vendor: 1, model: 2, serial: 0)
        expect(DisplayKey.resolve([twinB, twinA], among: [(10, twinA), (11, twinB)]) == [11, 10], "identical monitors keep their own setup")
        expect(DisplayKey.resolve([oldTwin, oldTwin], among: [(10, twinA), (11, twinB)]) == [10, 11], "older presets still get one each")
        expect(DisplayKey.sameDesk([oldTwin, oldTwin], [twinA, twinB]) && !DisplayKey.sameDesk([oldTwin], [twinA, twinB]), "a pair is not the same desk as one")
        let leftScr = CGRect(x: 0, y: 0, width: 1000, height: 800), rightScr = CGRect(x: 1000, y: 0, width: 1000, height: 800)
        expect(Screenshot.largestOverlap([leftScr, rightScr], with: CGRect(x: 990, y: 10, width: 500, height: 300)) == 1, "a sliver doesn't pick the display")
        expect(Screenshot.largestOverlap([leftScr, rightScr], with: CGRect(x: 5000, y: 0, width: 10, height: 10)) == nil, "off every display")
        expect(PinnedShot.origin(for: NSSize(width: 800, height: 640), beside: leftScr, in: leftScr) == NSPoint(x: 12, y: 0), "a pinned full-screen shot stays on screen")
        expect(ScreenRecorder.needsHEVC(width: 5120, height: 2880) && !ScreenRecorder.needsHEVC(width: 3840, height: 2160), "5K records as HEVC")

        print("\nNight mode schedule")
        expect(NightMode.isWithin(minute: 23 * 60, from: 1200, to: 420) && !NightMode.isWithin(minute: 720, from: 1200, to: 420), "a window past midnight")
        var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(identifier: "UTC")!
        let tenPM = utc.date(from: DateComponents(year: 2026, month: 1, day: 1, hour: 22))!
        expect(NightMode.nextChange(after: tenPM, from: 1200, to: 420, calendar: utc) == utc.date(from: DateComponents(year: 2026, month: 1, day: 2, hour: 7)), "a manual flip lasts until morning")

        print("\nInput cleaning")
        typealias M = InputCleaner.Mode
        expect(M.keyboard.swallows(10) && M.keyboard.swallows(14, isMediaKey: true) && !M.keyboard.swallows(14), "keys and media keys are blocked")
        expect(!M.trackpad.swallows(10) && !M.trackpad.swallows(14, isMediaKey: true) && M.trackpad.swallows(5) && M.trackpad.swallows(29), "trackpad mode leaves the keyboard alone")

        print("\nPathGuard — refuses broad or sensitive locations")
        for path in ["/", "/System", "/Users", "/Library", "/etc", "/Volumes",
                     "~", "~/Documents", "~/Desktop", "~/.ssh", "~/Library",
                     "~/Library/Caches/../../../../System", "/private/var/db", "relative/path"] {
            expect(PathGuard.rejectionReason(for: path) != nil, "rejects \(path)")
        }

        print("\nPathGuard — allows ordinary cache folders")
        for path in ["~/Library/Caches/Homebrew", "~/.npm/_cacache", "/tmp/build-junk"] {
            expect(PathGuard.isSafe(path), "allows \(path)")
        }
        for target in DiskTarget.defaults {
            expect(PathGuard.isSafe(target.path), "built-in target is safe: \(target.name)")
        }

        print("\nClipboard — recognises credentials")
        for secret in ["sk-ant-api03-abcdefghijklmnop",
                       "ghp_0123456789abcdefghijklmnopqrstuvwxyz",
                       "AKIAIOSFODNN7EXAMPLE",
                       "xoxb-123-456-abcdef",
                       "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.abc",
                       "-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n-----END OPENSSH PRIVATE KEY-----"] {
            expect(ClipCapture.looksSecret(secret), "flags \(secret.prefix(14))…")
        }
        for ordinary in ["hello world", "https://example.com/page", "#FF8800", "let x = 1",
                         "AKIA is an AWS key prefix, worth knowing"] {
            expect(!ClipCapture.looksSecret(ordinary), "leaves alone: \(ordinary.prefix(24))")
        }

        print("\nLayouts — panes stay on screen")
        for layout in CustomLayout.builtins {
            let ok = layout.panes.allSatisfy { $0.x >= 0 && $0.y >= 0 && $0.x + $0.w <= 1.0001 && $0.y + $0.h <= 1.0001 }
            expect(ok, "layout fits: \(layout.name)")
        }
        for action in WindowAction.allCases {
            let ok = (0..<4).allSatisfy { step in
                let p = action.unitRect(step: step)
                return p.w > 0 && p.h > 0 && p.x + p.w <= 1.0001 && p.y + p.h <= 1.0001
            }
            expect(ok, "action fits at every cycle step: \(action.rawValue)")
        }

        print("\nUpdater — only trusts GitHub over TLS")
        for allowed in ["https://github.com/ishanmalu/Perch/releases/tag/v1.0.0",
                        "https://api.github.com/repos/ishanmalu/Perch/releases/latest",
                        "https://objects.githubusercontent.com/x/y.dmg"] {
            expect(MainActor.assumeIsolated { Updater.isTrusted(URL(string: allowed)!) },
                   "allows \(URL(string: allowed)!.host!)")
        }
        for blocked in ["http://github.com/x",                 // not TLS
                        "https://evil.example.com/perch.dmg",  // wrong host
                        "https://github.com.evil.test/x.dmg",  // lookalike host
                        "file:///tmp/perch.dmg",               // local file
                        "ftp://github.com/x.dmg"] {
            expect(!(MainActor.assumeIsolated { Updater.isTrusted(URL(string: blocked)!) }),
                   "refuses \(blocked)")
        }

        print("\nShortcuts — defaults are usable")
        var seen: [String: String] = [:]
        for (name, spec) in HotkeySpec.defaults.sorted(by: { $0.key < $1.key }) {
            let combo = "\(spec.keyCode)-\(spec.modifiers)"
            expect(seen[combo] == nil, "no duplicate binding for \(name)")
            seen[combo] = name
            expect(!spec.cocoaFlags.isEmpty, "\(name) requires a modifier")
        }

        print("\nBrightness steps stay in range")
        let step = BrightnessController.stepSize
        expect(BrightnessController.stepped(0.5, by: step) == 0.5625,
               "one press moves a sixteenth")
        expect(BrightnessController.stepped(1.0, by: step) == 1.0,
               "stepping up from full stays at full")
        expect(BrightnessController.stepped(0.05, by: -step) == step,
               "stepping down floors at one step, never black")
        expect(BrightnessController.stepped(0.0, by: -step) == step,
               "a display already at zero comes back rather than sticking")

        print("\nKeyboard backlight stays in range")
        expect(KeyboardBacklight.clamped(1.4) == 1, "above full clamps to full")
        expect(KeyboardBacklight.clamped(-0.2) == 0, "below zero clamps to off")
        expect(KeyboardBacklight.clamped(.nan) == 0, "a bad reading reads as off")

        print("\nTemperatures summarise sensibly")
        expect(Temperatures.decodeFloat([0x00, 0x00, 0x48, 0x42]) == 50, "little-endian SMC float decodes")
        expect(Temperatures.decodeFloat([0x00, 0x00]) == nil, "short payload is rejected")
        let t = Temperatures.summarize([.cpu: [40, 60, -4, 0, 2.2], .gpu: [.nan, 900], .ssd: [33]])
        expect(t.first { $0.component == .cpu }.map { $0.average == 50 && $0.hottest == 60 } == true,
               "idle and offset keys are ignored")
        expect(!t.contains { $0.component == .gpu }, "a family with no plausible value is hidden")
        expect(!t.contains { $0.component == .memory }, "a missing family is hidden")

        print("\nDisplay modes group and pick sanely")
        typealias DM = DisplayModeController
        let modeSample: [DM.Mode] = [
            .init(width: 1512, height: 982, pixelWidth: 3024, pixelHeight: 1964, refresh: 120, isNative: true),
            .init(width: 1512, height: 982, pixelWidth: 3024, pixelHeight: 1964, refresh: 60),
            .init(width: 1800, height: 1169, pixelWidth: 3600, pixelHeight: 2338, refresh: 60),
            .init(width: 1800, height: 1169, pixelWidth: 1800, pixelHeight: 1169, refresh: 60),
            .init(width: 1800, height: 1169, pixelWidth: 1800, pixelHeight: 1169, refresh: 120),
        ]
        let res = DM.resolutions(in: modeSample)
        expect(res.map(\.id) == ["1800x1169@2x", "1800x1169", "1512x982@2x"],
               "largest first, HiDPI before low-res of the same size")
        expect(DM.refreshRates(in: modeSample, for: res[2]) == [120, 60], "rates fastest first")
        expect(DM.best(in: modeSample, resolution: res[0], refresh: 120)?.refresh == 60,
               "falls back to the fastest rate a resolution has")
        expect(DM.best(in: modeSample, resolution: res[1], refresh: 60)?.refresh == 60,
               "keeps the current rate when the new resolution offers it")
        expect(DM.rateLabel(59.94) == "59.94 Hz" && DM.rateLabel(120) == "120 Hz",
               "fractional rates keep their decimals")

        print("\nVersion ordering")
        expect(Updater.isNewer("1.10.0", than: "1.9.2"), "1.10.0 is newer than 1.9.2, not older")
        expect(!Updater.isNewer("1.9.2", than: "1.10.0"), "and never the other way round")
        expect(Updater.isPlainVersion("1.10.2"), "a plain version is usable as a file name")
        expect(!Updater.isPlainVersion("../x"), "a version with a path in it is refused")
        expect(!Updater.isPlainVersion(".."), "dot-dot is refused")
        expect(!Updater.isPlainVersion(""), "an empty version is refused")
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("perch-free-\(getpid())")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            FileManager.default.createFile(atPath: dir.appendingPathComponent("Perch-1.2.dmg").path, contents: Data())
            expect(Updater.freeName("Perch-1.2.dmg", in: dir).lastPathComponent == "Perch-1.2 (2).dmg",
                   "an existing download is never replaced")
        }

        print("\nDisplay presets and arrangement")
        let kA = DisplayKey(vendor: 1, model: 2, serial: 3), kB = DisplayKey(vendor: 4, model: 5, serial: 6)
        let entry = { (k: DisplayKey) in DisplayPreset.Entry(key: k, name: "", mode: nil, brightness: 1, origin: .zero) }
        var desk = DisplayPreset(name: "Desk", entries: [entry(kA), entry(kB)]); desk.autoApply = true
        let solo = DisplayPreset(name: "Solo", entries: [entry(kA)], autoApply: true)
        expect(DisplayPreset.autoMatch([solo, desk], connected: [kA, kB])?.name == "Desk",
               "auto-apply needs the exact set of displays")
        expect(DisplayPreset.autoMatch([desk], connected: [kA]) == nil,
               "a missing display means no match")
        let main = CGRect(x: 0, y: 0, width: 1512, height: 982)
        expect(DisplayArrangement.origin(for: CGSize(width: 2560, height: 1440), beside: main, .left)
               == CGPoint(x: -2560, y: -229), "left of main sits flush and centred")
        expect(DisplayArrangement.origin(for: CGSize(width: 1920, height: 1080), beside: main, .above)
               == CGPoint(x: -204, y: -1080), "above main sits flush and centred")

        print("\nDDC packets")
        let w = DDC.writePacket(0x10, 50)
        let wantChk: UInt8 = 0x6E ^ 0x51 ^ 0x84 ^ 0x03 ^ 0x10 ^ 0x32
        expect(w == [0x84, 0x03, 0x10, 0x00, 0x32, wantChk],
               "brightness write packet and checksum")
        let readChk: UInt8 = 0x6E ^ 0x51 ^ 0x82 ^ 0x01 ^ 0x10
        expect(DDC.readRequest(0x10).last == readChk, "read request checksum")
        let reply: [UInt8] = [0x6E, 0x88, 0x02, 0x00, 0x10, 0x00, 0x00, 0x64, 0x00, 0x46, 0x00]
        expect(DDC.parseReply(reply, code: 0x10).map { $0.0 == 70 && $0.1 == 100 } == true,
               "reply parses current and max")
        expect(DDC.parseReply(reply, code: 0x62) == nil, "a reply for another code is rejected")
        var bad = reply; bad[3] = 0x01
        expect(DDC.parseReply(bad, code: 0x10) == nil, "an unsupported-code reply is rejected")

        print("\nXDR gain never dims or clips")
        expect(XDRBoost.gain(headroom: 1.6, amount: 0) == 1, "zero boost is a no-op")
        expect(XDRBoost.gain(headroom: 1.6, amount: 1) == 1.6, "full boost stops at the headroom")
        expect(XDRBoost.gain(headroom: 0.8, amount: 1) == 1, "no headroom never dims")

        print("\nSnap zones")
        let scr = CGRect(x: 0, y: 0, width: 1000, height: 800)
        typealias Z = WindowSnapping
        expect(Z.zone(for: CGPoint(x: 0, y: 400), in: scr) == .left, "left edge halves")
        expect(Z.zone(for: CGPoint(x: 999, y: 400), in: scr) == .right, "right edge halves")
        expect(Z.zone(for: CGPoint(x: 500, y: 799), in: scr) == .top, "top edge fills")
        expect(Z.zone(for: CGPoint(x: 0, y: 790), in: scr) == .topLeft, "top-left corner quarters")
        expect(Z.zone(for: CGPoint(x: 999, y: 5), in: scr) == .bottomRight, "bottom-right corner quarters")
        expect(Z.zone(for: CGPoint(x: 0, y: 713), in: scr) == .topLeft,
               "a corner is big enough to hit: 87 pt down the left edge still counts")
        expect(Z.zone(for: CGPoint(x: 0, y: 650), in: scr) == .left, "further down it's a half again")
        let nat: [DM.Mode] = [
            .init(width: 2560, height: 1664, pixelWidth: 2560, pixelHeight: 1664, refresh: 60, isNative: true),
            .init(width: 1280, height: 832, pixelWidth: 2560, pixelHeight: 1664, refresh: 60, isNative: true),
            .init(width: 1470, height: 956, pixelWidth: 2940, pixelHeight: 1912, refresh: 60),
        ]
        expect(DM.nativeResolution(in: nat)?.id == "1280x832@2x", "only one resolution is labelled native")
        let ext: [DM.Mode] = [
            .init(width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refresh: 144, isNative: true),
            .init(width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refresh: 60, isNative: true),
            .init(width: 1280, height: 720, pixelWidth: 1280, pixelHeight: 720, refresh: 60),
        ]
        expect(DM.nativeResolution(in: ext)?.id == "1920x1080", "a 1080p monitor's native is its plain mode")
        let ext30 = ext + [.init(width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160, refresh: 30)]
        expect(DM.resolutions(in: ext30).first?.id == "1920x1080",
               "a 30 Hz HiDPI mode on a 144 Hz monitor isn't offered")
        let slow = DM.Resolution(width: 1920, height: 1080, hiDPI: true)
        expect(DM.resolutions(in: ext30, keeping: slow).contains(slow),
               "but if the display is already in it, it stays listed")
        expect(DM.refreshRates(in: ext, for: DM.resolutions(in: ext)[0]) == [144, 60], "144 Hz is offered at 1080p")
        expect(Z.zone(for: CGPoint(x: 500, y: 400), in: scr) == nil, "the middle does nothing")
        expect(Z.zone(for: CGPoint(x: 500, y: 0), in: scr) == nil, "the bottom edge alone does nothing")

        print("\nWorkspaces")
        var ws = Workspace(name: "Desk", placements: [], displays: [kA, kB]); ws.autoRestore = true
        expect(Workspaces.autoMatch([ws], connected: [kA, kB])?.name == "Desk", "restores on its displays")
        expect(Workspaces.autoMatch([ws], connected: [kA]) == nil, "not on a different set")

        print("\nFocus and calendar")
        expect(FocusTimer.clock(1500) == "25:00" && FocusTimer.clock(59.2) == "1:00", "timer clock rounds up")
        expect(CalendarPeek.joinLink(in: [nil, "Room 4", "Join: https://zoom.us/j/123?pwd=x"])?.host == "zoom.us",
               "finds a Zoom link in the notes")
        expect(CalendarPeek.joinLink(in: ["https://example.com/agenda"]) == nil, "ignores ordinary links")
        expect(CalendarPeek.joinLink(in: ["https://evil.example/zoom.us/j/1"]) == nil, "host in the path doesn't count")
        expect(CalendarPeek.joinLink(in: ["https://zoom.us.evil.example/j/1"]) == nil, "host as a prefix doesn't count")
        expect(CalendarPeek.joinLink(in: ["https://acme.zoom.us/j/1"]) != nil, "a vendor subdomain counts")
        expect(CalendarPeek.joinLink(in: ["http://zoom.us/j/1"]) == nil, "plain http is refused")

        print("\nBattery charge limit")
        typealias CC = ChargeControl
        expect(CC.shouldCharge(percent: 80, limit: 80, currentlyAllowed: true) == false, "stops at the limit")
        expect(CC.shouldCharge(percent: 79, limit: 80, currentlyAllowed: false) == false, "stays off inside the band")
        expect(CC.shouldCharge(percent: 77, limit: 80, currentlyAllowed: false) == true, "resumes below the band")
        expect(CC.shouldCharge(percent: 99, limit: 100, currentlyAllowed: false) == true, "100 means no limit")
        expect(SMC.fourCC("CHTE") == 0x43485445, "SMC key encoding")

        print("\nCharge-limit config is read safely")
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("perch-selftest-\(getpid())")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let good = dir.appendingPathComponent("limit").path
            try? "70".write(toFile: good, atomically: true, encoding: .utf8)
            expect(CC.readSmallFile(good, owner: getuid()) == "70", "reads a small file we own")
            expect(CC.readSmallFile(good, owner: getuid() &+ 1) == nil, "refuses a file another account owns")
            let link = dir.appendingPathComponent("link").path
            symlink(good, link)
            expect(CC.readSmallFile(link, owner: getuid()) == nil, "refuses a symlink")
            let fifo = dir.appendingPathComponent("fifo").path
            mkfifo(fifo, 0o600)
            expect(CC.readSmallFile(fifo, owner: getuid()) == nil, "refuses a FIFO without blocking")
            let big = dir.appendingPathComponent("big").path
            try? String(repeating: "9", count: 100).write(toFile: big, atomically: true, encoding: .utf8)
            expect(CC.readSmallFile(big, owner: getuid()) == nil, "refuses an oversized file")
            let plist = CC.plist(owner: 501, config: "/Users/a&b/x")
            expect(plist.contains("<string>--config</string><string>/Users/a&amp;b/x</string>"),
                   "helper plist carries the escaped config path")
            expect(plist.contains("<string>--helper-version</string><string>\(CC.helperVersion)</string>"),
                   "helper plist records its version")
            expect(!CC.configFile.path.hasPrefix("/Users/Shared"), "config is not in the shared folder")
        }

        print("\nDisk clean refuses symlinked targets")
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("perch-guard-\(getpid())")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let link = dir.appendingPathComponent("junk").path
            symlink(NSHomeDirectory() + "/Documents", link)
            expect(!PathGuard.isSafe(link), "a target that is a symlink is refused")
            let real = dir.appendingPathComponent("real")
            try? FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
            expect(PathGuard.isSafe(real.path), "a real temp folder is still allowed")
        }

        print("\nUninstaller only matches exact names")
        typealias U = AppUninstaller
        expect(U.isLeftover("com.acme.Notes.plist", bundleID: "com.acme.Notes", appName: "Notes"), "plist by bundle id")
        expect(U.isLeftover("ABCDE12345.com.acme.Notes", bundleID: "com.acme.Notes", appName: "Notes"), "group container")
        expect(U.isLeftover("Notes", bundleID: "com.acme.Notes", appName: "Notes"), "folder named for the app")
        expect(!U.isLeftover("NotesSync", bundleID: "com.acme.Notes", appName: "Notes"), "no prefix match on names")
        expect(!U.isLeftover("com.acme.NotesHelper", bundleID: "com.acme.Notes", appName: "Notes"), "no prefix match on ids")
        expect(!U.isLeftover("Go", bundleID: "com.x.go", appName: "Go"), "very short names aren't trusted")
        expect(U.isLeftover("group.com.acme.Notes", bundleID: "com.acme.Notes", appName: "Notes"), "group. container")
        expect(!U.isLeftover("com.acme.Notes.canary", bundleID: "com.acme.Notes", appName: "X"), "no sibling-app match")
        expect(!U.isLeftover("com.google.Chrome", bundleID: "com", appName: "X"), "a generic id matches nothing")
        expect(!U.isPlausibleBundleID("group.com"), "two-part ids are refused")
        expect(U.isPlausibleBundleID("com.acme.Notes"), "a normal id is accepted")

        print("\nClipboard history paths are contained")
        expect(ClipFiles.isValidName("0123456789abcdef01234567.png", "png"), "a hash name is accepted")
        expect(!ClipFiles.isValidName("../../../../Desktop", "png"), "a path is refused")
        expect(!ClipFiles.isValidName("../0123456789abcdef0123.png", "png"), "a traversal name is refused")
        let split = ClipItem(kind: .file, text: "/a/x\nUsers/v/.ssh/id_rsa", date: Date(), hash: "h",
                             filePaths: ["/a/x\nUsers/v/.ssh/id_rsa"])
        expect(ClipboardStore.pastePaths(split) == ["/a/x\nUsers/v/.ssh/id_rsa"], "a newline in a name stays one file")
        let legacy = ClipItem(kind: .file, text: "/a/x\nUsers/v/.ssh/id_rsa", date: Date(), hash: "h")
        expect(ClipboardStore.pastePaths(legacy) == ["/a/x"], "old entries drop relative pieces")

        clipboardChecks()
        MainActor.assumeIsolated { systemChecks() }

        print("\nSnippets")
        expect(SnippetStore.freeTrigger(in: []) == ";clip1", "the first saved clip is ;clip1")
        expect(SnippetStore.freeTrigger(in: [Snippet(trigger: ";clip1", text: "")]) == ";clip2", "a used name is skipped")
        expect(SnippetStore.freeTrigger(in: [Snippet(trigger: ";clip12", text: "")]) == ";clip2",
               "a name that starts another trigger is skipped")
        let snips = [Snippet(trigger: ";sig", text: "A"), Snippet(trigger: ";sig2", text: "B")]
        expect(SnippetStore.match("hello ;sig", in: snips)?.text == "A", "trigger at the end expands")
        expect(SnippetStore.match("hello ;sig2", in: snips)?.text == "B", "longest trigger wins")
        expect(SnippetStore.match(";sig and more", in: snips) == nil, "only a trigger at the end counts")
        expect(SnippetStore.render("x{clipboard}y", clipboard: "Z") == "xZy", "clipboard placeholder")

        // OCR runs over whatever was captured, so it can be checked without
        // the screen: render known text, read it back.
        let sample = NSImage(size: NSSize(width: 640, height: 90))
        sample.lockFocus()
        NSColor.white.setFill(); NSRect(x: 0, y: 0, width: 640, height: 90).fill()
        ("brew install --cask perch" as NSString).draw(
            at: NSPoint(x: 14, y: 30),
            withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 24, weight: .regular),
                             .foregroundColor: NSColor.black])
        sample.unlockFocus()
        if let tiff = sample.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff), let cg = rep.cgImage {
            let read = Screenshot.recognizeText(in: cg)
            expect(read.contains("brew install"), "text is recognised in a capture")
            // Vision turns a double hyphen into an em dash, which silently
            // breaks any command line put through it.
            expect(!read.contains("\u{2014}"), "the em dash Vision substitutes for -- is undone")
            expect(read.contains("--cask"), "a command survives OCR intact")
        } else {
            expect(false, "could not build the OCR sample image")
        }

        // Hex is what a sampled colour is wanted as.
        expect(Screenshot.hex(.white) == "#FFFFFF", "white converts to hex")
        expect(Screenshot.hex(.black) == "#000000", "black converts to hex")
        expect(Screenshot.hex(NSColor(srgbRed: 1, green: 0.5, blue: 0, alpha: 1)) == "#FF8000",
               "a mid channel rounds rather than truncates")

        // Screenshot geometry. AppKit hands the selection back with a
        // bottom-left origin; CoreGraphics captures top-left. Getting the flip
        // wrong looks fine on the main display and mirrors on a second one, so
        // both cases are pinned here.
        let primaryMaxY: CGFloat = 900

        // Main display, selection 100pt up from the bottom of a 900pt screen:
        // its top edge is 200 from the bottom, so 700 from the top.
        let onPrimary = Screenshot.globalRect(
            local: CGRect(x: 50, y: 100, width: 300, height: 100),
            windowFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            primaryMaxY: primaryMaxY)
        expect(onPrimary == CGRect(x: 50, y: 700, width: 300, height: 100),
               "selection on the primary display converts to top-left space")

        // A display sitting above the primary spans negative y once flipped:
        // its top edge is at -900, its bottom edge at 0. A selection at the
        // view's origin is at the *bottom* of that display, so it ends up in
        // the 100pt band immediately above the primary, not at the far top.
        let aboveBottom = Screenshot.globalRect(
            local: CGRect(x: 0, y: 0, width: 100, height: 100),
            windowFrame: CGRect(x: 0, y: 900, width: 1440, height: 900),
            primaryMaxY: primaryMaxY)
        expect(aboveBottom == CGRect(x: 0, y: -100, width: 100, height: 100),
               "a selection at the foot of an upper display sits just above the primary")

        // And one at the top of that display reaches the far edge of the desktop.
        let aboveTop = Screenshot.globalRect(
            local: CGRect(x: 0, y: 800, width: 100, height: 100),
            windowFrame: CGRect(x: 0, y: 900, width: 1440, height: 900),
            primaryMaxY: primaryMaxY)
        expect(aboveTop == CGRect(x: 0, y: -900, width: 100, height: 100),
               "a selection at the head of an upper display reaches the top of the desktop")

        // A display to the right keeps its x offset and its own flip.
        let right = Screenshot.globalRect(
            local: CGRect(x: 10, y: 10, width: 20, height: 30),
            windowFrame: CGRect(x: 1440, y: 0, width: 1000, height: 600),
            primaryMaxY: primaryMaxY)
        expect(right == CGRect(x: 1450, y: 860, width: 20, height: 30),
               "a display beside the primary keeps its offset")

        // Size must survive untouched; a flip that scales is a flip that is wrong.
        expect(onPrimary.size == CGSize(width: 300, height: 100)
               && right.size == CGSize(width: 20, height: 30),
               "conversion never changes the size of the selection")

        // The battery floor and a still-true trigger used to fight once a
        // second: the floor ended the session, the trigger restarted it, and a
        // notification fired every two seconds. These pin the latch that fixed it.
        let low = BatteryFloor.evaluate(tripped: false, active: true, floor: 10,
                                        percent: 8, charging: false)
        expect(low.stopSession && low.tripped, "battery floor ends a session below the floor")

        let again = BatteryFloor.evaluate(tripped: true, active: true, floor: 10,
                                          percent: 8, charging: false)
        expect(!again.stopSession && again.tripped, "floor stays latched, so it fires once")

        let hovering = BatteryFloor.evaluate(tripped: true, active: false, floor: 10,
                                             percent: 12, charging: false)
        expect(hovering.tripped, "latch holds inside the margin above the floor")

        let recovered = BatteryFloor.evaluate(tripped: true, active: false, floor: 10,
                                              percent: 16, charging: false)
        expect(!recovered.tripped, "latch clears once the battery recovers past the margin")

        let plugged = BatteryFloor.evaluate(tripped: true, active: false, floor: 10,
                                            percent: 8, charging: true)
        expect(!plugged.tripped, "latch clears when the charger goes in")

        let plentiful = BatteryFloor.evaluate(tripped: false, active: true, floor: 10,
                                              percent: 80, charging: false)
        expect(!plentiful.stopSession, "a healthy battery leaves the session alone")

        let desktop = BatteryFloor.evaluate(tripped: false, active: true, floor: 10,
                                            percent: nil, charging: true)
        expect(!desktop.stopSession, "a machine with no battery is never cut off")

        let disabled = BatteryFloor.evaluate(tripped: false, active: true, floor: nil,
                                             percent: 3, charging: false)
        expect(!disabled.stopSession, "floor off means no cut-off at any charge")

        print("\n\(failures.isEmpty ? "All checks passed." : "\(failures.count) check(s) failed:")")
        failures.forEach { print("  - \($0)") }
        exit(failures.isEmpty ? 0 : 1)
    }

    // MARK: - Clipboard

    private static func clipboardChecks() {
        func clip(_ text: String, _ kind: ClipItem.Kind = .text, age: TimeInterval = 0, pinned: Bool = false) -> ClipItem {
            ClipItem(kind: kind, text: text, date: Date(timeIntervalSince1970: 1_000_000 - age),
                     pinned: pinned, hash: ClipFiles.digest(text))
        }

        print("\nClipboard history survives damage")
        let good = #"{"id":"6F1B0E1C-0000-4000-8000-000000000001","kind":"text","text":"a","date":0,"pinned":true,"hash":"h"}"#
        let odd = #"{"id":"6F1B0E1C-0000-4000-8000-000000000002","kind":"hologram","text":"b","date":0,"pinned":false,"hash":"i"}"#
        let mixed = ClipFiles.decode(Data("[\(good),\(odd),42]".utf8))
        expect(mixed?.items.map(\.text) == ["a"] && mixed?.skipped == 2, "unreadable entries are skipped, the rest load")
        expect(mixed?.items.first?.pinned == true, "history from before this version still loads")
        expect(ClipFiles.decode(Data("{".utf8)) == nil, "a damaged file is reported, not treated as empty")

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("perch-selftest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let files = ClipFiles(dir: dir)
        try? Data("[\(good),\(odd)]".utf8).write(to: dir.appendingPathComponent("clipboard.json"))
        expect(files.load().count == 1, "a partly readable file loads what it can")
        expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("clipboard-unreadable.json").path),
               "the original is kept when something could not be read")

        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 30, pixelsHigh: 20, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        if let png = rep?.representation(using: .png, properties: [:]), let tiff = rep?.tiffRepresentation {
            let image = files.storeImage(png, isPNG: true)
            let stored = image.flatMap { files.imageURL($0) }.flatMap { try? Data(contentsOf: $0) }
            expect(image?.pixelWidth == 30 && image?.pixelHeight == 20, "an image's size is recorded")
            expect(stored == png, "a PNG is stored untouched")
            let converted = files.storeImage(tiff, isPNG: false).flatMap { files.imageURL($0) }.flatMap { try? Data(contentsOf: $0) }
            expect(converted?.starts(with: [0x89, 0x50, 0x4E, 0x47]) == true, "other images are converted to PNG")
            expect(files.storeImage(Data("not an image".utf8), isPNG: true) == nil, "junk is not stored as an image")
            if let image, let url = files.imageURL(image) {
                files.removePayloads(of: [image], unlessUsedBy: [image])
                expect(FileManager.default.fileExists(atPath: url.path), "a file still in use is kept")
                files.removePayloads(of: [image], unlessUsedBy: [])
                expect(!FileManager.default.fileExists(atPath: url.path), "an unused file is removed")
            }
        } else { expect(false, "could not build the sample image") }
        var rich = clip("styled")
        rich.richFile = files.storeRich(["public.rtf": Data("{\\rtf1}".utf8)], hash: rich.hash)
        expect(files.rich(rich)["public.rtf"] == Data("{\\rtf1}".utf8), "formatting is kept and read back")
        rich.richFile = "../../secret.plist"
        expect(files.rich(rich).isEmpty, "a tampered formatting path is refused")

        print("\nClipboard, from copy to paste")
        let pb = NSPasteboard.withUniqueName()
        let store = ClipboardStore(dir: dir.appendingPathComponent("live"), pasteboard: pb)
        func put(_ data: [(NSPasteboard.PasteboardType, Data)]) {
            pb.clearContents()
            let entry = NSPasteboardItem()
            for (type, d) in data { entry.setData(d, forType: type) }
            pb.writeObjects([entry])
        }
        /// Looks at the clipboard, then waits for the background work to land.
        func look() {
            store.poll()
            store.files.queue.sync {}
            RunLoop.current.run(until: Date().addingTimeInterval(0.03))
        }
        put([(.string, Data("first".utf8)), (.rtf, Data("{\\rtf1 first}".utf8)), (.init("com.apple.webarchive"), Data("big".utf8))])
        look()
        expect(store.items.map(\.text) == ["first"], "a copy is recorded")
        expect(store.items.first.map { Set(store.files.rich($0).keys) } == ["public.rtf"], "formatting is kept, web archives are not")
        put([(.string, Data("second".utf8))]); look()
        expect(store.items.map(\.text) == ["second", "first"], "the newest copy is on top")
        store.copy([store.items[1]])
        expect(pb.string(forType: .string) == "first" && pb.data(forType: .rtf) != nil, "pasting keeps formatting")
        look()
        expect(store.items.count == 2 && store.items.first?.text == "first", "pasting doesn't add a copy, and moves it up")
        store.copy([store.items[0]], style: .plain)
        expect(pb.data(forType: .rtf) == nil && pb.string(forType: .string) == "first", "plain pasting drops formatting")
        put([(.string, Data("second".utf8))]); look()
        put([(.string, Data("first".utf8))]); look()
        expect(store.items.first?.text == "first" && store.items.count == 2, "copying again after a paste is noticed")
        put([(.string, Data("hidden".utf8)), (.init("org.nspasteboard.ConcealedType"), Data())]); look()
        put([(.string, Data("sk-ant-api03-abcdefghijklmnop".utf8))]); look()
        expect(store.items.count == 2, "private copies and keys are not recorded")
        put([(.string, Data(repeating: 65, count: ClipCapture.maxTextBytes + 1))]); look()
        expect(store.items.count == 2, "an enormous copy is left out")
        store.togglePin([store.items[1]])
        store.clearAll(keepPinned: true)
        expect(store.items.map(\.text) == ["second"] && store.removed.count == 1, "clearing keeps pinned clips")
        store.undoRemove()
        expect(store.items.map(\.text) == ["second", "first"] && store.removed.isEmpty, "clearing can be undone")
        store.edit(store.items[1], text: "changed")
        expect(store.items.contains { $0.text == "changed" && $0.richFile == nil }, "editing drops formatting that no longer fits")
        store.flush()
        let again = ClipboardStore(dir: dir.appendingPathComponent("live"), pasteboard: pb)
        expect(Set(again.items.map(\.text)) == ["second", "changed"], "history is there after a restart")
        pb.releaseGlobally()

        print("\nClipboard limits")
        let many = (0..<30).map { clip("n\($0)", age: Double($0)) } + [clip("pin", age: 999, pinned: true)]
        let trimmed = ClipboardStore.trimmed(many.shuffled(), limit: 20)
        expect(trimmed.kept.count == 21 && trimmed.kept.first?.text == "pin", "pins come first and don't count")
        expect(trimmed.kept[1].text == "n0" && trimmed.kept.last?.text == "n19", "the newest are kept, in order")
        expect(Set(trimmed.dropped.map(\.text)) == Set((20..<30).map { "n\($0)" }), "the oldest are dropped")

        print("\nClipboard respects privacy markers")
        for type in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
                     "org.nspasteboard.AutoGeneratedType", "com.agilebits.onepassword"] {
            expect(ClipCapture.isPrivate(["public.utf8-plain-text", type]), "skips \(type)")
        }
        expect(!ClipCapture.isPrivate(["public.utf8-plain-text", "public.html"]), "an ordinary copy is kept")
        expect(ClipCapture.isIgnored(recentApps: ["a", "vault"], source: nil, ignored: ["vault"]),
               "an ignored app counts even if another app is in front by now")
        expect(ClipCapture.isIgnored(recentApps: ["a"], source: "vault", ignored: ["vault"]), "a declared source counts")
        expect(!ClipCapture.isIgnored(recentApps: ["a"], source: nil, ignored: ["vault"]), "other apps are recorded")

        expect(ClipCapture.containsSecret("Your token is\nghp_0123456789abcdefghijklmnopqrstuvwxyz ok"), "a key inside a screenshot is spotted")
        expect(!ClipCapture.containsSecret("Invoice total 42"), "ordinary words in a screenshot are kept")

        print("\nSettings search")
        expect(SettingsEntry.matching("caffeine").first?.title == "Keep awake", "other names for a setting work")
        expect(SettingsEntry.matching("CLIP HIST").first?.tab == .clipboard, "part words in any case work")
        expect(SettingsEntry.matching("battery").first?.tab == .battery, "matches in the name come first")
        expect(SettingsEntry.matching("  ").isEmpty && SettingsEntry.matching("zzz").isEmpty, "no match finds nothing")
        expect(Set(SettingsEntry.all.map(\.tab)) == Set(SettingsTab.allCases), "every page can be found")
        expect(Set(SettingsEntry.all.map(\.id)).count == SettingsEntry.all.count, "no setting is listed twice")

        print("\nClipboard kinds")
        expect(ClipCapture.kind(of: "https://example.com/a?b=c") == .url, "a link")
        expect(ClipCapture.kind(of: "see https://example.com") == .text, "a sentence with a link is text")
        expect(ClipCapture.kind(of: "#FF8800") == .color && ClipCapture.kind(of: "#release") == .text, "a colour, not a hashtag")
        expect(NSColor(clipHex: "#F80") == NSColor(clipHex: "#FF8800"), "short and long hex agree")

        print("\nClipboard search")
        var shot = clip("Image", .image)
        shot.imageText = "Invoice total 42"
        shot.sourceName = "Preview"
        let hay = ClipSearch.haystack(shot)
        expect(ClipSearch.matches("total INVOICE", haystack: hay), "words match in any order and case")
        expect(ClipSearch.matches("preview 42", haystack: hay), "app name and image text both count")
        expect(!ClipSearch.matches("invoice 43", haystack: hay), "every word has to match")
        expect(ClipSearch.matches("cafe", haystack: ClipSearch.haystack(clip("Café"))), "accents don't matter")

        let model = ClipboardPanelModel(items: [clip("one"), clip("two"), clip("https://x.y", .url), clip("four")])
        model.move(by: -1)
        expect(model.focused?.text == "four", "moving up from the top wraps")
        model.query = "o"
        expect(model.visible.map(\.text) == ["one", "two", "four"] && model.focused?.text == "one", "searching selects the first match")
        model.query = ""
        model.toggle(model.visible[3]); model.toggle(model.visible[1])
        expect(model.picked.map(\.text) == ["one", "four", "two"], "clips paste in the order they were picked")
        expect(ClipboardStore.joined(model.picked) == "one\nfour\ntwo", "several clips join line by line")
        model.select(model.visible[0]); model.move(by: 1, extending: true); model.move(by: 1, extending: true)
        expect(model.picked.count == 3, "shift extends the selection")
        expect(model.neighbour(of: model.picked)?.text == "four", "deleting selects what comes next")
        model.filter = .links
        expect(model.visible.map(\.text) == ["https://x.y"], "the links filter shows only links")

        print("\nClipboard changes")
        typealias T = ClipTransform
        expect(T.trimmed.apply("  a \n b  ") == "a\nb" && T.trimmed.apply("a") == nil, "extra spaces go; no change, no offer")
        expect(T.singleLine.apply("a\n  b") == "a b" && T.singleLine.apply("a b") == nil, "lines join")
        expect(T.prettyJSON.apply(#"{"b":1,"a":[12345678901234567890,{}],"s":"x, {y}"}"#)
               == "{\n  \"b\": 1,\n  \"a\": [\n    12345678901234567890,\n    {}\n  ],\n  \"s\": \"x, {y}\"\n}",
               "JSON is laid out without touching keys, numbers or text")
        expect(T.prettyJSON.apply("{nope") == nil, "broken JSON is left alone")
        expect(T.cleanLink.apply("https://x.y/p?id=7&utm_source=n&fbclid=z#s") == "https://x.y/p?id=7#s", "tracking goes, the rest stays")
        expect(T.cleanLink.apply("https://x.y/?utm_medium=a") == "https://x.y/", "an empty query is dropped")
        expect(T.cleanLink.apply("https://x.y/?q=a%2Bb") == nil, "a clean link is not offered")

        print("\nPermission names follow macOS")
        expect(SystemSettings.controlPermission(major: 26, minor: 4) == "Accessibility", "macOS 26")
        expect(SystemSettings.controlPermission(major: 27, minor: 1) == "Device Control and Data Access", "macOS 27.1")
        expect(SystemSettings.controlPermission(major: 27, minor: 3) == "System & App Protection Override", "macOS 27.3")
    }

    // MARK: - System, disk, battery and focus

    @MainActor private static func systemChecks() {
        print("\nPathGuard — refuses folders that hold real data")
        for path in ["~/Library/Application Support", "~/Library/Keychains", "~/Library/Mobile Documents",
                     "~/Library/Mobile Documents/com~apple~CloudDocs", "~/Library/Mail", "~/Library/Messages",
                     "~/Library/Containers", "~/Library/Group Containers", "~/.Trash"] {
            expect(PathGuard.rejectionReason(for: path) != nil, "rejects \(path)")
        }

        print("\nDisk clean — plan and migration")
        do {
            let caches = DiskTarget(name: "User caches", path: "~/Library/Caches")
            let brew = DiskTarget(name: "Homebrew", path: "~/Library/Caches/Homebrew")
            var old = DiskTarget(name: "Old downloads", path: "~/Downloads", enabled: false, olderThanDays: 90)
            let scan = [(caches, 100), (brew, 40), (old, 7)].map {
                ScanResult(target: $0.0, size: UInt64($0.1), fileCount: 1, exists: true)
            }
            let first = DiskCleaner.plan([caches, brew, old], results: scan)
            expect(first.bytes == 100 && first.targets.count == 2, "a cache inside another target is counted once")
            old.enabled = true
            expect(DiskCleaner.plan([caches, brew, old], results: scan).bytes == 107,
                   "a target switched on after the scan is in the total")
            let archives = DiskTarget(name: "Xcode archives", path: DiskTarget.archivesPath, builtin: true)
            let trash = DiskTarget(name: "Trash", path: "~/.Trash", builtin: true)
            let moved = DiskTarget.migrated([archives, trash, brew, old])
            expect(moved.map(\.enabled) == [false, true, true], "migration turns off archives, drops Trash, keeps the rest")
            expect(DiskTarget.defaults.first { $0.path == DiskTarget.archivesPath }?.enabled == false,
                   "Xcode archives are off by default")
        }

        print("\nSystem figures")
        expect(SystemMonitor.counterDelta(from: 4_294_000_000, to: 1_000_000) == 1_967_296, "a counter wrap is a small step")
        expect(SystemMonitor.counterDelta(from: 50_000_000, to: 1_000) == 1_000, "a recreated interface starts from zero")
        let net = SystemMonitor.traffic(from: ["en0": (100, 10), "utun3": (3_000_000_000, 9)],
                                        to: ["en0": (150, 30), "en7": (999, 999)])
        expect(net.received == 50 && net.sent == 20, "an interface going away or appearing adds no traffic")
        let disk = HardwareStats.diskTraffic(from: [1: (100, 100), 2: (9_000, 9_000)], to: [1: (160, 130)])
        expect(disk.read == 60 && disk.write == 30, "ejecting a drive adds no throughput")
        expect(abs(ProcessMonitor.seconds(ticks: 24_000_000, numer: 125, denom: 3) - 1) < 1e-9,
               "Apple silicon ticks become seconds")
        expect(ProcessMonitor.systemCPU(machine: 50, cores: 8, accounted: 150) == 250,
               "the System row is in percent of one core")
        expect(SystemMonitor.memory(17_179_869_184).hasPrefix("16 "), "16 GB of RAM reads as 16 GB")
        expect(SystemMonitor.backgroundFigures(stat: "none", trigger: "cpuBusy", saver: false) == ["cpu"]
            && SystemMonitor.backgroundFigures(stat: "mem", trigger: "cpuBusy", saver: true) == ["cpu"]
            && SystemMonitor.backgroundFigures(stat: "bat", trigger: "manual", saver: false).isEmpty,
               "the CPU trigger keeps CPU sampled in the background")
        expect(SpeedTest.isComplete(status: 200, received: 25, expected: 25)
            && !SpeedTest.isComplete(status: 429, received: 25, expected: 25)
            && !SpeedTest.isComplete(status: 200, received: 10, expected: 25),
               "a refused or cut-off speed test gives no speed")

        print("\nKeep awake — triggers")
        expect(TriggerRule.evaluate(holds: true, active: false, manual: true, suppressed: false, floorTripped: false)
            == .init(suppressed: false, action: .start), "starts when the condition holds")
        expect(TriggerRule.evaluate(holds: true, active: false, manual: true, suppressed: true, floorTripped: false)
            == .init(suppressed: true, action: .none), "stays off after being switched off by hand")
        expect(TriggerRule.evaluate(holds: false, active: false, manual: true, suppressed: true, floorTripped: false)
            == .init(suppressed: false, action: .none), "re-arms once the condition lets go")
        expect(TriggerRule.evaluate(holds: false, active: true, manual: true, suppressed: false, floorTripped: false).action == .none
            && TriggerRule.evaluate(holds: false, active: true, manual: false, suppressed: false, floorTripped: false).action == .stop,
               "ends its own session but not a manual one")

        print("\nCharge helper, focus count, next meeting")
        expect(ChargeControl.isRunning(launchctlPrint: "system/x = {\n\tstate = running\n}")
            && !ChargeControl.isRunning(launchctlPrint: "system/x = {\n\tstate = not running\n\t\tstate = running\n}"),
               "helper state is read from launchctl's own line")
        let noon = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
        expect(FocusTimer.count(3, from: noon, on: noon.addingTimeInterval(3600)) == 3
            && FocusTimer.count(3, from: noon.addingTimeInterval(-86400), on: noon) == 0, "focus blocks reset at midnight")
        func span(_ from: Double, _ to: Double) -> (start: Date, end: Date) {
            (noon.addingTimeInterval(from * 60), noon.addingTimeInterval(to * 60))
        }
        expect(CalendarPeek.pick([span(-60, 120), span(10, 40)], now: noon) == 1, "a long block doesn't hide the next call")
        expect(CalendarPeek.pick([span(-2, 30), span(13, 40)], now: noon) == 0, "a call that just started keeps its Join button")
        expect(CalendarPeek.pick([span(-60, 120), span(90, 120)], now: noon) == 0, "a distant meeting waits its turn")
        expect(CalendarPeek.pick([], now: noon) == nil, "no events, no meeting")
    }

    // MARK: - Trying the clipboard window

    #if DEBUG
    /// `--try-clipboard` opens the real window on made-up clips, types into it
    /// and checks what happened. It takes the keyboard for about three seconds
    /// but reaches no other app, and uses neither the clipboard nor the history.
    @MainActor static func tryClipboard() async {
        let store = ClipboardStore.shared
        let panel = ClipboardPanelController.shared
        RenderMode.demoClips.reversed().forEach(store.insert)
        panel.open()
        // Sleeps rather than spinning, so the app handles events as it normally does.
        func wait(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
        func press(_ chars: String, _ code: Int, _ mods: NSEvent.ModifierFlags = []) async {
            guard let w = NSApp.keyWindow, let e = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: w.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars,
                isARepeat: false, keyCode: UInt16(code)) else { return }
            NSApp.postEvent(e, atStart: false)
            await wait(0.12)
        }
        let model = panel.model
        await wait(0.6)
        expect(NSApp.keyWindow is FloatingPanel, "the window takes the keyboard")
        expect(NSApp.keyWindow?.firstResponder is NSTextView, "the search field is ready to type in")
        await press("m", 46); await press("e", 14); await press("e", 14)
        expect(model.query == "mee", "typing searches (got \(model.query))")
        await press("\u{F702}", 123); await press("x", 7)
        expect(model.query == "mexe", "the arrow keys move inside the text (got \(model.query))")
        await press("a", 0, .command); await press("\u{7F}", 51)
        expect(model.query.isEmpty, "Command-A and Delete clear the search")
        let first = model.focused?.id
        await press("\u{F701}", 125)
        expect(model.focused?.id != first, "the down arrow moves the selection")
        await press("\u{F701}", 125, .shift)
        expect(model.selection.count == 2, "Shift and the down arrow select more")
        await press("\t", 48)
        expect(model.filter == .pinned && model.visible.count == 1, "Tab changes the filter")
        await press("\u{19}", 48, .shift)
        let count = store.items.count
        await press("\u{F701}", 125); await press("\u{7F}", 51, .command)
        expect(store.items.count == count - 1, "Command-Delete removes a clip")
        await press("z", 6, .command)
        expect(store.items.count == count, "Command-Z brings it back")
        await press("e", 14, .command)
        expect(model.draft != nil, "Command-E edits")
        await press("\u{1B}", 53)
        expect(model.draft == nil && panel.isOpen, "Escape leaves editing, not the window")
        await wait(0.2)
        await press("p", 35)
        expect(model.query == "p", "typing searches again after an edit (got \(model.query))")
        await press("\u{1B}", 53)
        expect(!panel.isOpen, "Escape closes the window")
        print(failures.isEmpty ? "All checks passed." : "\(failures.count) failed")
        try? FileManager.default.removeItem(at: store.files.dir)
        exit(failures.isEmpty ? 0 : 1)
    }

    /// `--try-settings <png>` types into the search field in the real Settings
    /// window, checks which page opens, and saves a picture of the result.
    /// Opens the panel from a real menu bar item and checks that its readings
    /// stop once it closes.
    @MainActor static func tryPanel() async {
        func wait(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
        func cpu() -> Double { Double(clock()) / Double(CLOCKS_PER_SEC) }
        let item = NSStatusBar.system.statusItem(withLength: 24)
        let popover = PanelPopover()
        await wait(0.5)
        for metric in [SystemMetric.cpu, .sound] {
            let panel = NSHostingController(rootView: MainPanelView(onOpenSettings: {}, onQuit: {}, initialTab: .system, initialMetric: metric))
            panel.sizingOptions = [.preferredContentSize]
            popover.contentViewController = panel
            guard let button = item.button else { break }
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            await wait(2)
            expect(HardwareStats.shared.isRunning && ProcessMonitor.shared.isRunning, "\(metric): readings run while the panel is open")
            popover.performClose(nil)
            await wait(1)
            expect(!popover.isShown, "\(metric): the panel closes")
            expect(!HardwareStats.shared.isRunning && !ProcessMonitor.shared.isRunning && !AudioControl.shared.isRunning,
                   "\(metric): readings stop when the panel closes")
            let start = cpu(); await wait(4)
            print("\(metric): \(String(format: "%.1f", (cpu() - start) / 4 * 100))% of a core after closing")
        }
        let done = Prefs.shared.onboardingDone
        for round in 1...2 {
            OnboardingWindow.shared.show()
            await wait(0.7)
            expect(Permissions.shared.isWatching, "welcome window \(round): watches permissions while open")
            OnboardingWindow.shared.close()
            await wait(0.7)
            expect(!Permissions.shared.isWatching, "welcome window \(round): stops watching once closed")
        }
        Prefs.shared.onboardingDone = done
        print(failures.isEmpty ? "All checks passed." : "\(failures.count) failed")
        exit(failures.isEmpty ? 0 : 1)
    }

    @MainActor static func trySettings(picture: String) async {
        let before = Prefs.shared.settingsTab
        SettingsWindow.shared.show(tab: .general)
        func wait(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
        func field(_ v: NSView?) -> NSSearchField? {
            guard let v else { return nil }
            return v as? NSSearchField ?? v.subviews.lazy.compactMap(field).first
        }
        await wait(1)
        let window = NSApp.windows.first { $0.title == "Perch Settings" || $0.identifier?.rawValue.contains("Settings") == true || $0.isKeyWindow }
        let frameView = window?.contentView?.superview
        let search = field(frameView)
        expect(search != nil, "Settings has a search field")
        if let window, let search {
            window.makeFirstResponder(search)
            (window.firstResponder as? NSTextView)?.insertText("caffeine", replacementRange: NSRange(location: NSNotFound, length: 0))
            await wait(0.8)
            expect(Prefs.shared.settingsTab == SettingsTab.windows.rawValue, "searching opens the page (got \(Prefs.shared.settingsTab))")
        }
        if let v = frameView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: picture))
        }
        Prefs.shared.settingsTab = before
        print(failures.isEmpty ? "All checks passed." : "\(failures.count) failed")
        exit(failures.isEmpty ? 0 : 1)
    }
    #endif
}
