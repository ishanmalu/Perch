import AppKit
import Combine

/// Brightness control per display.
///
/// The built-in panel is driven through DisplayServices (the same private
/// framework the brightness keys use, resolved at runtime so a future macOS
/// that drops it degrades to software dimming instead of crashing).
/// External displays get a black overlay whose opacity is the "dim" amount,
/// which works over any cable without DDC/CI support.
final class BrightnessController: ObservableObject {
    static let shared = BrightnessController()

    struct Display: Identifiable {
        var id: CGDirectDisplayID
        var name: String
        var isBuiltin: Bool
        var level: Double     // 0...1 — real backlight, or 1 - overlay opacity
        /// External monitor answering DDC, so the slider drives its backlight.
        var hardware = false
    }

    @Published private(set) var displays: [Display] = []

    private var overlays: [CGDirectDisplayID: NSWindow] = [:]
    private var dimAmount: [CGDirectDisplayID: Double] = [:]

    private typealias GetFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetFn = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private lazy var handle: UnsafeMutableRawPointer? =
        dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    private lazy var getBrightness: GetFn? = handle
        .flatMap { dlsym($0, "DisplayServicesGetBrightness") }
        .map { unsafeBitCast($0, to: GetFn.self) }
    private lazy var setBrightness: SetFn? = handle
        .flatMap { dlsym($0, "DisplayServicesSetBrightness") }
        .map { unsafeBitCast($0, to: SetFn.self) }

    var supportsHardwareBrightness: Bool { getBrightness != nil && setBrightness != nil }

    init() {
        refresh()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.syncOverlays()
            self?.refresh()
        }
    }

    /// Displays come, go and change size under a dimming overlay. One left
    /// behind by an unplugged monitor lands on a remaining screen, where no
    /// slider can reach it. The dim amount is kept, so a monitor that drops
    /// out for a moment (sleep, a loose cable) comes back as it was.
    private func syncOverlays() {
        let live = Set(NSScreen.screens.compactMap(\.displayID))
        for id in Array(overlays.keys) where !live.contains(id) {
            overlays.removeValue(forKey: id)?.close()
        }
        for (id, amount) in dimAmount where amount > 0 && live.contains(id) {
            setOverlayDim(amount, for: id)
        }
    }

    func refresh() {
        var list: [Display] = []
        for screen in NSScreen.screens {
            guard let id = screen.displayID else { continue }
            let builtin = CGDisplayIsBuiltin(id) != 0
            // A monitor that started answering DDC after it was dimmed in
            // software: hand the same level to its backlight.
            if !builtin, let dim = dimAmount[id], dim > 0, DDC.shared.supports(id) {
                setLevel(1 - dim, for: id)
            }
            list.append(Display(id: id, name: screen.localizedName, isBuiltin: builtin,
                                level: level(for: id), hardware: !builtin && DDC.shared.supports(id)))
        }
        displays = list
    }

    func level(for id: CGDirectDisplayID) -> Double {
        if CGDisplayIsBuiltin(id) != 0, let get = getBrightness {
            var v: Float = 0
            if get(id, &v) == 0 { return Double(v) }
        }
        if CGDisplayIsBuiltin(id) == 0, DDC.shared.supports(id),
           let hw = DDC.shared.cachedLevel(.brightness, for: id) {
            return hw
        }
        return 1 - (dimAmount[id] ?? 0)
    }

    func setLevel(_ value: Double, for id: CGDirectDisplayID) {
        let v = min(1, max(0, value))
        if CGDisplayIsBuiltin(id) != 0, let set = setBrightness, set(id, Float(v)) == 0 {
            updateCache(id, v)
            return
        }
        if CGDisplayIsBuiltin(id) == 0, DDC.shared.supports(id) {
            // Real backlight: drop any software dimming left from before.
            setOverlayDim(0, for: id)
            DDC.shared.writeLevel(.brightness, v, for: id)
            updateCache(id, v)
            return
        }
        // Never dim to fully black — the user would have no way to see the slider.
        setOverlayDim(1 - v, for: id)
        updateCache(id, v)
    }

    func setAll(_ value: Double) {
        for d in displays { setLevel(value, for: d.id) }
    }

    /// One press of a brightness key. macOS moves in sixteenths, so matching
    /// that keeps these keys feeling like the ones next to them.
    static let stepSize = 1.0 / 16

    /// Extracted so the clamping can be checked without a display attached.
    /// Landing exactly on 0 would black a screen out with no way back, so the
    /// floor is one step up from it.
    static func stepped(_ level: Double, by delta: Double) -> Double {
        min(1, max(stepSize, level + delta))
    }

    func nudgeAll(by delta: Double) {
        guard !displays.isEmpty else { return }
        for d in displays {
            setLevel(Self.stepped(level(for: d.id), by: delta), for: d.id)
        }
        Notifier.show("Brightness \(Int(level(for: displays.first?.id ?? 0) * 100))%", duration: 1)
    }

    func clearAllDimming() {
        for (id, _) in overlays { setOverlayDim(0, for: id) }
        refresh()
    }

    private func updateCache(_ id: CGDirectDisplayID, _ v: Double) {
        if let i = displays.firstIndex(where: { $0.id == id }) { displays[i].level = v }
    }

    // MARK: - Software dimming

    private func setOverlayDim(_ amount: Double, for id: CGDirectDisplayID) {
        let clamped = min(0.85, max(0, amount))
        dimAmount[id] = clamped

        guard clamped > 0.001 else {
            overlays.removeValue(forKey: id)?.close()
            return
        }
        guard let screen = NSScreen.screens.first(where: { $0.displayID == id }) else { return }

        let window = overlays[id] ?? {
            let w = NSWindow(contentRect: screen.frame, styleMask: [.borderless],
                             backing: .buffered, defer: false, screen: screen)
            w.isReleasedWhenClosed = false
            w.level = .init(Int(CGShieldingWindowLevel()) - 1)
            w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            w.ignoresMouseEvents = true
            w.isOpaque = false
            w.backgroundColor = .black
            w.orderFrontRegardless()
            overlays[id] = w
            return w
        }()
        window.setFrame(screen.frame, display: false)
        window.alphaValue = clamped
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }
}
