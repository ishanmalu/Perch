import AppKit
import Combine

/// Built-in keyboard backlight, driven through CoreBrightness's
/// `KeyboardBrightnessClient` (what Control Center uses). Resolved at runtime,
/// so a Mac or macOS without it just hides the row instead of crashing.
final class KeyboardBacklight: ObservableObject {
    static let shared = KeyboardBacklight()

    @Published private(set) var level: Double = 0
    @Published private(set) var isSupported = false

    private var client: NSObject?
    private var keyboardID: UInt64 = 0

    private typealias GetFn = @convention(c) (NSObject, Selector, UInt64) -> Float
    private typealias SetFn = @convention(c) (NSObject, Selector, Float, UInt64) -> Bool
    private typealias IsBuiltinFn = @convention(c) (NSObject, Selector, UInt64) -> Bool

    private let getSel = NSSelectorFromString("brightnessForKeyboard:")
    private let setSel = NSSelectorFromString("setBrightness:forKeyboard:")

    init() {
        _ = dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_LAZY)
        guard let cls = NSClassFromString("KeyboardBrightnessClient") as? NSObject.Type else { return }
        let c = cls.init()
        guard c.responds(to: getSel), c.responds(to: setSel) else { return }

        // Prefer the built-in keyboard; fall back to whatever has a backlight.
        let idsSel = NSSelectorFromString("copyKeyboardBacklightIDs")
        let ids = (c.responds(to: idsSel) ? c.perform(idsSel)?.takeRetainedValue() as? [NSNumber] : nil) ?? []
        let builtinSel = NSSelectorFromString("isKeyboardBuiltIn:")
        let isBuiltin: (UInt64) -> Bool = { id in
            guard c.responds(to: builtinSel) else { return false }
            return unsafeBitCast(c.method(for: builtinSel), to: IsBuiltinFn.self)(c, builtinSel, id)
        }
        let all = ids.map(\.uint64Value)
        guard let id = all.first(where: isBuiltin) ?? all.first else { return }

        client = c
        keyboardID = id
        isSupported = true
        refresh()
    }

    func refresh() {
        guard let c = client else { return }
        let v = unsafeBitCast(c.method(for: getSel), to: GetFn.self)(c, getSel, keyboardID)
        level = Self.clamped(Double(v))
    }

    func setLevel(_ value: Double) {
        guard let c = client else { return }
        let v = Self.clamped(value)
        _ = unsafeBitCast(c.method(for: setSel), to: SetFn.self)(c, setSel, Float(v), keyboardID)
        level = v
    }

    /// Unlike a display, 0 is fine here: the keys stay usable with it off.
    static func clamped(_ value: Double) -> Double {
        value.isFinite ? min(1, max(0, value)) : 0
    }
}
