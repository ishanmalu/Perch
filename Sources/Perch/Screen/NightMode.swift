import AppKit
import Combine
import CoreGraphics

/// Warms the display by rewriting each screen's gamma ramp, the way f.lux and
/// Night Shift do. Gamma is applied by the window server below everything, so
/// it tints the whole screen without an overlay and without appearing in
/// screenshots or screen recordings.
///
/// macOS restores the system ramps when the process exits, so a crash can never
/// leave the display stuck orange.
final class NightMode: ObservableObject {
    static let shared = NightMode()

    enum Schedule: Int, CaseIterable, Identifiable {
        case manual = 0, sunsetToSunrise = 1, custom = 2
        var id: Int { rawValue }
        var title: String {
            switch self {
            case .manual: return "Manual"
            case .sunsetToSunrise: return "Sunset to sunrise"
            case .custom: return "Custom hours"
            }
        }
    }

    @Published private(set) var isActive = false
    /// Correlated colour temperature in kelvin. 6500 is neutral daylight.
    @Published var temperature: Double {
        didSet {
            Prefs.shared.nightTemperature = temperature
            if isActive { applyRamp() }
        }
    }

    private var timer: Timer?
    /// Set when the user flips it by hand while on a schedule: their choice
    /// holds until the schedule next changes over, then the schedule resumes.
    private var overrideUntil: Date?

    private init() {
        temperature = Prefs.shared.nightTemperature
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main) { [weak self] _ in
                guard let self, self.isActive else { return }
                self.applyRamp()
            }
        // Waking a display can put its own ramp back without any screen
        // change. Once right away, and once after it has settled.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.evaluateSchedule()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self?.evaluateSchedule() }
            }
    }

    // MARK: - Control

    func start() {
        // Called at launch and whenever the schedule is edited, so an earlier
        // manual flip no longer applies.
        overrideUntil = nil
        // Re-evaluate every minute so a schedule can switch itself on and off.
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.evaluateSchedule()
        }
        timer?.tolerance = 15   // let macOS coalesce wake-ups
        RunLoop.main.add(timer!, forMode: .common)
        evaluateSchedule()
    }

    func toggle() {
        setActive(!isActive)
        overrideUntil = nil
        let now = Date()
        if let (from, to) = window(for: schedule),
           Self.isWithin(minute: Self.minuteOfDay(now), from: from, to: to) != isActive {
            // Without this the schedule would undo the flip a minute later.
            overrideUntil = Self.nextChange(after: now, from: from, to: to)
        }
        let resumes = overrideUntil.map {
            "Schedule resumes at \(DateFormatter.localizedString(from: $0, dateStyle: .none, timeStyle: .short))"
        }
        Notifier.show(isActive ? "Night Mode on" : "Night Mode off",
                      resumes ?? (isActive ? "\(Int(temperature))K" : nil), duration: resumes == nil ? 1.5 : 2.5)
    }

    private var schedule: Schedule { Schedule(rawValue: Prefs.shared.nightSchedule) ?? .manual }

    func setActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
        active ? applyRamp() : resetRamp()
    }

    private func evaluateSchedule() {
        let now = Date()
        if let until = overrideUntil, now >= until { overrideUntil = nil }
        if overrideUntil == nil, let (from, to) = window(for: schedule) {
            setActive(Self.isWithin(minute: Self.minuteOfDay(now), from: from, to: to))
        }
        // Games, colour profile changes and waking can all reset the ramp
        // without telling anyone; setting it again is cheap and invisible.
        if isActive { applyRamp() }
    }

    /// Both scheduled modes are a start/end minute-of-day pair; sunset mode just
    /// uses fixed civil-ish defaults rather than pulling in a solar calculation
    /// and a location permission. Nil when there is no schedule.
    private func window(for schedule: Schedule) -> (from: Int, to: Int)? {
        switch schedule {
        case .manual: return nil
        case .sunsetToSunrise: return (20 * 60, 7 * 60)      // 20:00 to 07:00
        case .custom: return (Prefs.shared.nightFromMinutes, Prefs.shared.nightToMinutes)
        }
    }

    private static func minuteOfDay(_ date: Date) -> Int {
        let c = Calendar.current.dateComponents([.hour, .minute], from: date)
        return (c.hour ?? 0) * 60 + (c.minute ?? 0)
    }

    /// Pure, self-tested. A window that ends before it starts runs past midnight.
    static func isWithin(minute now: Int, from: Int, to: Int) -> Bool {
        from <= to ? (now >= from && now < to) : (now >= from || now < to)
    }

    /// Pure, self-tested: when the schedule next switches on or off.
    static func nextChange(after date: Date, from: Int, to: Int, calendar: Calendar = .current) -> Date? {
        [from, to].compactMap { m in
            calendar.nextDate(after: date, matching: DateComponents(hour: m / 60 % 24, minute: m % 60),
                              matchingPolicy: .nextTime)
        }.min()
    }

    // MARK: - Gamma

    private func applyRamp() {
        let (r, g, b) = Self.multipliers(forKelvin: temperature)
        for screen in NSScreen.screens {
            guard let id = screen.displayID else { continue }
            CGSetDisplayTransferByFormula(id,
                                          0, CGGammaValue(r), 1,
                                          0, CGGammaValue(g), 1,
                                          0, CGGammaValue(b), 1)
        }
    }

    private func resetRamp() {
        CGDisplayRestoreColorSyncSettings()
    }

    /// Tanner Helland's blackbody approximation, normalised so 6500K is a no-op.
    /// Returns per-channel maxima in 0...1.
    static func multipliers(forKelvin kelvin: Double) -> (Double, Double, Double) {
        let t = min(6500, max(1000, kelvin)) / 100

        let red: Double = t <= 66 ? 255 : 329.698727446 * pow(t - 60, -0.1332047592)
        let green: Double = t <= 66
            ? 99.4708025861 * log(t) - 161.1195681661
            : 288.1221695283 * pow(t - 60, -0.0755148492)
        let blue: Double = t >= 66 ? 255
            : (t <= 19 ? 0 : 138.5177312231 * log(t - 10) - 305.0447927307)

        func clamp(_ v: Double) -> Double { min(1, max(0.1, v / 255)) }
        return (clamp(red), clamp(green), clamp(blue))
    }

    /// Called on quit so the display never stays warm after Perch is gone.
    func shutdown() {
        timer?.invalidate()
        timer = nil
        if isActive { resetRamp() }
    }
}
