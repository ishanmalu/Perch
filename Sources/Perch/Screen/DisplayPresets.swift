import AppKit
import Combine

/// A stable name for a physical display. CGDirectDisplayIDs are reassigned
/// across reconnects, so presets key on vendor, model and serial instead —
/// the same triple macOS itself uses to remember a monitor's arrangement.
struct DisplayKey: Codable, Hashable {
    var vendor: UInt32
    var model: UInt32
    var serial: UInt32
    /// Only set when an identical monitor is connected too. Many report no
    /// serial, and a pair of them would otherwise be the same display to us.
    var uuid: String?

    init(vendor: UInt32, model: UInt32, serial: UInt32, uuid: String? = nil) {
        self.vendor = vendor; self.model = model; self.serial = serial; self.uuid = uuid
    }

    init(_ id: CGDirectDisplayID) {
        func plain(_ d: CGDirectDisplayID) -> DisplayKey {
            DisplayKey(vendor: CGDisplayVendorNumber(d), model: CGDisplayModelNumber(d), serial: CGDisplaySerialNumber(d))
        }
        self = plain(id)
        let twins = NSScreen.screens.compactMap(\.displayID).filter { plain($0) == self }
        if twins.count > 1, let u = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() {
            uuid = CFUUIDCreateString(nil, u) as String?
        }
    }

    /// The same make and model, whichever of two identical monitors it is.
    private var plain: DisplayKey { DisplayKey(vendor: vendor, model: model, serial: serial) }

    /// The connected set of displays, order-independent — what decides which
    /// preset or workspace matches "this desk".
    static var connected: Set<DisplayKey> {
        Set(NSScreen.screens.compactMap(\.displayID).map(DisplayKey.init))
    }

    static func id(for key: DisplayKey) -> CGDirectDisplayID? { ids(for: [key])[0] }

    static func screen(for key: DisplayKey) -> NSScreen? {
        id(for: key).flatMap { id in NSScreen.screens.first { $0.displayID == id } }
    }

    static func ids(for keys: [DisplayKey]) -> [CGDirectDisplayID?] {
        resolve(keys, among: NSScreen.screens.compactMap(\.displayID).map { ($0, DisplayKey($0)) })
    }

    /// Pure, self-tested. Exact matches first; what's left takes an unclaimed
    /// monitor of the same model, so a pair saved before `uuid` existed, or
    /// plugged into swapped ports, still gets one setup each.
    static func resolve(_ keys: [DisplayKey], among connected: [(id: CGDirectDisplayID, key: DisplayKey)])
        -> [CGDirectDisplayID?] {
        var free = connected
        var result = [CGDirectDisplayID?](repeating: nil, count: keys.count)
        func claim(_ matches: (DisplayKey, DisplayKey) -> Bool) {
            for i in keys.indices where result[i] == nil {
                guard let j = free.firstIndex(where: { matches($0.key, keys[i]) }) else { continue }
                result[i] = free.remove(at: j).id
            }
        }
        claim { $0 == $1 }
        claim { $0.plain == $1.plain }
        return result
    }

    /// Pure, self-tested: the same monitors, counting identical ones.
    static func sameDesk(_ a: [DisplayKey], _ b: [DisplayKey]) -> Bool {
        func tally(_ keys: [DisplayKey]) -> [DisplayKey: Int] { Dictionary(keys.map { ($0.plain, 1) }, uniquingKeysWith: +) }
        return tally(a) == tally(b)
    }
}

/// A saved display setup: the mode, brightness and position of every display
/// that was connected when it was saved.
struct DisplayPreset: Codable, Identifiable, Equatable {
    struct Entry: Codable, Equatable {
        var key: DisplayKey
        var name: String
        var mode: DisplayModeController.Mode?
        var brightness: Double
        /// Global origin in CG coordinates; (0, 0) marks the main display.
        var origin: CGPoint
    }

    var id = UUID()
    var name: String
    var entries: [Entry]
    /// Apply automatically when exactly this set of displays connects.
    var autoApply = false

    /// Pure, so the matching rule can be checked without hardware: a preset
    /// fits only when the same displays are connected, no more and no fewer.
    static func autoMatch(_ presets: [DisplayPreset], connected: Set<DisplayKey>) -> DisplayPreset? {
        presets.first { $0.autoApply && DisplayKey.sameDesk($0.entries.map(\.key), Array(connected)) }
    }
}

final class DisplayPresets: ObservableObject {
    static let shared = DisplayPresets()

    @Published var presets: [DisplayPreset] = [] { didSet { save() } }

    private let storeKey = "display.presets"
    private var lastConnected: Set<DisplayKey> = []
    private var pendingAuto: DispatchWorkItem?

    init() {
        if let data = UserDefaults.standard.data(forKey: storeKey),
           let v = try? JSONDecoder().decode([DisplayPreset].self, from: data) {
            presets = v
        }
        lastConnected = DisplayKey.connected
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.screensChanged()
        }
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(presets), forKey: storeKey)
    }

    // MARK: - Capture / apply

    func saveCurrent(named name: String) {
        DisplayModeController.shared.refresh()
        let entries = NSScreen.screens.compactMap { screen -> DisplayPreset.Entry? in
            guard let id = screen.displayID else { return nil }
            let bounds = CGDisplayBounds(id)
            return .init(key: DisplayKey(id), name: screen.localizedName,
                         mode: DisplayModeController.shared.displays.first { $0.id == id }?.current,
                         brightness: BrightnessController.shared.level(for: id),
                         origin: bounds.origin)
        }
        presets.append(DisplayPreset(name: name, entries: entries))
        Notifier.show("Saved “\(name)”", "\(entries.count) display\(entries.count == 1 ? "" : "s")", duration: 2)
    }

    func apply(_ preset: DisplayPreset, quiet: Bool = false) {
        var missing = 0
        let ids = DisplayKey.ids(for: preset.entries.map(\.key))
        for (e, id) in zip(preset.entries, ids) {
            guard let id else { missing += 1; continue }
            if let mode = e.mode { DisplayModeController.shared.applyWithoutConfirm(mode, to: id) }
            BrightnessController.shared.setLevel(e.brightness, for: id)
        }
        // Arrangement last: a mode change resizes the display, which would
        // otherwise shift the origins we are about to set.
        let placements = zip(preset.entries, ids).compactMap { e, id in id.map { ($0, e.origin) } }
        if placements.count > 1 { DisplayArrangement.setOrigins(placements) }
        BrightnessController.shared.refresh()
        if !quiet || missing > 0 {
            Notifier.show("Applied “\(preset.name)”",
                          missing > 0 ? "\(missing) display\(missing == 1 ? " isn't" : "s aren't") connected." : nil,
                          duration: 2)
        }
    }

    func delete(_ preset: DisplayPreset) { presets.removeAll { $0.id == preset.id } }

    func setAutoApply(_ on: Bool, for preset: DisplayPreset) {
        guard let i = presets.firstIndex(where: { $0.id == preset.id }) else { return }
        presets[i].autoApply = on
    }

    /// Displays wake in stages; settle for a moment so a preset isn't applied
    /// to a monitor that hasn't finished negotiating its mode yet.
    private func screensChanged() {
        let now = DisplayKey.connected
        guard now != lastConnected else { return }
        lastConnected = now
        pendingAuto?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let match = DisplayPreset.autoMatch(self.presets, connected: DisplayKey.connected)
            else { return }
            self.apply(match, quiet: true)
            Notifier.show("Display preset “\(match.name)”", "Applied because this setup connected.", duration: 2.5)
        }
        pendingAuto = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }
}

/// Main display and placement, done through the same CG configuration
/// transaction System Settings uses.
enum DisplayArrangement {
    enum Side: String, CaseIterable, Identifiable {
        case left, right, above, below
        var id: String { rawValue }
        var title: String { rawValue.capitalized }
    }

    /// Makes `id` the main display (menu bar and Dock move with it) by
    /// shifting every display so it sits at the origin.
    @discardableResult
    static func makeMain(_ id: CGDirectDisplayID) -> Bool {
        let shift = CGDisplayBounds(id).origin
        let all = NSScreen.screens.compactMap(\.displayID)
        return setOrigins(all.map { d in
            let o = CGDisplayBounds(d).origin
            return (d, CGPoint(x: o.x - shift.x, y: o.y - shift.y))
        })
    }

    /// Puts `id` flush against one edge of the main display, centred on it.
    @discardableResult
    static func place(_ id: CGDirectDisplayID, _ side: Side) -> Bool {
        let main = CGMainDisplayID()
        guard id != main else { return false }
        let target = origin(for: CGDisplayBounds(id).size, beside: CGDisplayBounds(main), side)
        return setOrigins([(id, target)])
    }

    /// Pure geometry, self-tested.
    static func origin(for size: CGSize, beside main: CGRect, _ side: Side) -> CGPoint {
        switch side {
        case .left:  return CGPoint(x: main.minX - size.width, y: (main.midY - size.height / 2).rounded())
        case .right: return CGPoint(x: main.maxX, y: (main.midY - size.height / 2).rounded())
        case .above: return CGPoint(x: (main.midX - size.width / 2).rounded(), y: main.minY - size.height)
        case .below: return CGPoint(x: (main.midX - size.width / 2).rounded(), y: main.maxY)
        }
    }

    @discardableResult
    static func setOrigins(_ placements: [(CGDirectDisplayID, CGPoint)]) -> Bool {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return false }
        for (id, o) in placements {
            if CGConfigureDisplayOrigin(config, id, Int32(o.x), Int32(o.y)) != .success {
                CGCancelDisplayConfiguration(config)
                return false
            }
        }
        return CGCompleteDisplayConfiguration(config, .permanently) == .success
    }

    /// Mirrors every other display onto the main one, or stops mirroring.
    @discardableResult
    static func setMirroring(_ on: Bool) -> Bool {
        let main = CGMainDisplayID()
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return false }
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &count)
        for id in ids.prefix(Int(count)) where id != main {
            CGConfigureDisplayMirrorOfDisplay(config, id, on ? main : kCGNullDirectDisplay)
        }
        return CGCompleteDisplayConfiguration(config, .permanently) == .success
    }

    static var isMirroring: Bool {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &count)
        return ids.prefix(Int(count)).contains { CGDisplayIsInMirrorSet($0) != 0 }
    }
}
