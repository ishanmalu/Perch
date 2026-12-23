import AppKit

// The root battery helper: no UI, never touches NSApplication.
if CommandLine.arguments.contains("--charge-daemon") {
    ChargeControl.runDaemon()
}

// Read-only look at what the battery and SMC expose on this Mac.
if CommandLine.arguments.contains("--probe-battery") {
    if let b = BatteryInfo.read() {
        print("battery \(b.percent)%  \(b.stateText)  remaining \(b.minutesRemaining.map(BatteryInfo.duration) ?? "-")")
        print("cycles \(b.cycleCount)  design \(b.designCapacity) mAh  max \(b.maxCapacity) mAh  health \(Int((b.health * 100).rounded()))%")
        print("temp \(b.temperature.map { String(format: "%.1f°C", $0) } ?? "?")  condition \(b.condition)")
    } else { print("no battery") }
    if let smc = SMC() {
        for k in ["#KEY", "BCLM", "CHWA", "CH0I"] + [ChargeControl.modernKey] + ChargeControl.legacyKeys {
            print("\(k): \(smc.info(k).map { "\($0.size) bytes \($0.type) = \(smc.read(k) ?? [])" } ?? "absent")")
        }
        print("charge control: \(ChargeControl.method(smc))")
        if CommandLine.arguments.contains("--keys") {
            let ch = smc.allKeys().filter { $0.hasPrefix("CH") || $0.hasPrefix("B") && $0.contains("CL") }
            print("CH* keys: " + ch.map { k in "\(k)=\(smc.read(k) ?? [])" }.joined(separator: " "))
        }
    } else { print("SMC unavailable") }
    exit(0)
}

// Read-only: which external displays answer DDC, and what they report.
if CommandLine.arguments.contains("--probe-ddc") {
    _ = NSApplication.shared
    let ddc = DDC.shared
    print("IOAVService available: \(ddc.isAvailable)")
    RunLoop.current.run(until: Date().addingTimeInterval(3))
    for screen in NSScreen.screens {
        guard let id = screen.displayID, CGDisplayIsBuiltin(id) == 0 else { continue }
        print("\(screen.localizedName) (\(id)): answers DDC = \(ddc.supports(id))")
        for code in [DDC.VCP.brightness, .contrast, .volume, .input] {
            var done = false
            ddc.read(code, for: id) { r in
                print("  \(code): \(r.map { "\($0.0) of \($0.1)" } ?? "no reply")"); done = true
            }
            let until = Date().addingTimeInterval(2)
            while !done && Date() < until { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        }
    }
    exit(0)
}

if CommandLine.arguments.contains("--selftest") {
    SelfTest.run()
}

#if DEBUG
// Opens the clipboard window on made-up clips and checks it by typing.
if let i = CommandLine.arguments.firstIndex(of: "--try-settings"), CommandLine.arguments.count > i + 1 {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    AppDelegate.setupMainMenu()
    Task { @MainActor in await SelfTest.trySettings(picture: CommandLine.arguments[i + 1]) }
    app.run()
}
if CommandLine.arguments.contains("--try-panel") {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { @MainActor in await SelfTest.tryPanel() }
    app.run()
}
if CommandLine.arguments.contains("--try-clipboard") {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    AppDelegate.setupMainMenu()
    Task { @MainActor in await SelfTest.tryClipboard() }
    app.run()
}
// Debug builds only: these use Perch's privacy grants (screen, windows,
// calendar) or replace files, so a release binary must not answer them.
if CommandLine.arguments.contains("--probe-windows") {
    _ = NSApplication.shared
    MainActor.assumeIsolated { SelfTest.probeWindows() }
}

if let i = CommandLine.arguments.firstIndex(of: "--probe-layout") {
    _ = NSApplication.shared
    let wanted = CommandLine.arguments.indices.contains(i + 1) ? CommandLine.arguments[i + 1] : "Focus"
    MainActor.assumeIsolated {
        guard let layout = CustomLayout.builtins.first(where: { $0.name.lowercased() == wanted.lowercased() }) else {
            print("no builtin named \(wanted); have: "
                + CustomLayout.builtins.map(\.name).joined(separator: ", "))
            exit(1)
        }
        print("accessibility trusted: \(AXIsProcessTrusted())")
        print("layout \(layout.name): \(layout.panes.count) pane(s)")
        for p in layout.panes { print(String(format: "  pane x=%.2f y=%.2f w=%.2f h=%.2f", p.x, p.y, p.w, p.h)) }

        let before = WindowManager.shared.orderedWindows()
        print("\nwindows in z-order (\(before.count)):")
        for w in before.prefix(6) {
            print("  pid \(w.pid)  \(w.frame.map { "\(Int($0.origin.x)),\(Int($0.origin.y)) \(Int($0.width))x\(Int($0.height))" } ?? "no frame")  \(w.title)")
        }
        guard !before.isEmpty else { print("\nno windows to tile"); exit(0) }

        print("\napplying...")
        WindowManager.shared.apply(layout: layout)
        RunLoop.current.run(until: Date().addingTimeInterval(1.2))

        print("\nafter:")
        for w in WindowManager.shared.orderedWindows().prefix(6) {
            print("  pid \(w.pid)  \(w.frame.map { "\(Int($0.origin.x)),\(Int($0.origin.y)) \(Int($0.width))x\(Int($0.height))" } ?? "no frame")  \(w.title)")
        }
        exit(0)
    }
}

if let i = CommandLine.arguments.firstIndex(of: "--probe-update") {
    _ = NSApplication.shared
    MainActor.assumeIsolated {
        print("running from : \(Bundle.main.bundleURL.path)")
        print("in-place ok  : \(UpdateInstaller.canInstallInPlace)")
        if CommandLine.arguments.indices.contains(i + 1) {
            let candidate = URL(fileURLWithPath: CommandLine.arguments[i + 1])
            print("candidate    : \(candidate.path)")
            if candidate.pathExtension == "dmg",
               CommandLine.arguments.indices.contains(i + 2) {
                // Swap a throwaway copy instead of the running app, so the
                // whole path can be exercised without relaunching anything.
                let target = URL(fileURLWithPath: CommandLine.arguments[i + 2])
                do {
                    try UpdateInstaller.swap(from: candidate, replacing: target)
                    print("swap         : ok")
                } catch {
                    print("swap         : FAILED — \(error.localizedDescription)")
                    exit(1)
                }
            } else {
                print("same signer  : \(UpdateInstaller.probeRequirement(candidate))")
            }
        }
        exit(0)
    }
}

if let i = CommandLine.arguments.firstIndex(of: "--probe-shot") {
    let app = NSApplication.shared
    _ = app
    let rect: CGRect
    if CommandLine.arguments.count > i + 4,
       let x = Double(CommandLine.arguments[i + 1]), let y = Double(CommandLine.arguments[i + 2]),
       let w = Double(CommandLine.arguments[i + 3]), let h = Double(CommandLine.arguments[i + 4]) {
        rect = CGRect(x: x, y: y, width: w, height: h)
    } else {
        rect = CGRect(x: 100, y: 100, width: 400, height: 300)
    }
    print("requesting \(Int(rect.width))x\(Int(rect.height)) at \(Int(rect.minX)),\(Int(rect.minY))")
    Task { @MainActor in
        guard let image = await Screenshot.capture(rect: rect) else {
            print("capture failed: \(Screenshot.lastError.map { String(describing: $0) } ?? "no error recorded")")
            exit(1)
        }
        print("captured \(image.width)x\(image.height) pixels")
        let url = Screenshot.deliver(image, to: .init(toFile: true, toClipboard: false))
        print("saved: \(url?.path ?? "not written")")
        exit(0)
    }
    RunLoop.current.run(until: Date().addingTimeInterval(20))
    print("timed out")
    exit(1)
}

#endif

if CommandLine.arguments.contains("--probe-audio") {
    _ = NSApplication.shared
    MainActor.assumeIsolated {
        let a = AudioControl.shared
        if CommandLine.arguments.contains("--demo") { RenderMode.isActive = true }
        a.refresh()
        print("output device : \(a.currentDevice?.name ?? "none")")
        print("volume        : \(Int(a.volume * 100))%  settable=\(a.volumeSettable)  muted=\(a.muted)")
        print("devices       : \(a.devices.map(\.name).joined(separator: ", "))")
        print("playing now   : \(a.players.isEmpty ? "nothing" : a.players.map { "\($0.name)#\($0.id)" }.joined(separator: ", "))")
        exit(0)
    }
}

if CommandLine.arguments.contains("--probe-stats") {
    _ = NSApplication.shared
    MainActor.assumeIsolated { SelfTest.probeStats() }
}

let app = NSApplication.shared

#if DEBUG
// Debug builds only: these use Perch's privacy grants (screen, windows,
// calendar) or replace files, so a release binary must not answer them.
if CommandLine.arguments.contains("--probe-network") {
    MainActor.assumeIsolated {
        if let w = WiFiStats.read() {
            print("Wi-Fi \(w.interfaceName): \(Int(w.linkRateMbps)) Mbps link, "
                + "\(w.standard), ch \(w.channel) \(w.band) @ \(w.widthMHz) MHz, "
                + "\(w.security)")
            print("signal \(w.rssi) dBm, noise \(w.noise) dBm, SNR \(w.snr) dB "
                + "-> \(w.quality) (\(w.bars)/4)")
        } else {
            print("no active Wi-Fi link")
        }
        let test = SpeedTest.shared
        print("\nrunning speed test...")
        test.start()
        // Wait on a terminal state, not on isRunning: the task has not been
        // scheduled yet at this point, so isRunning is still false.
        let deadline = Date().addingTimeInterval(90)
        var finished = false
        while !finished && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
            switch test.state {
            case .done, .failed: finished = true
            default: break
            }
        }
        switch test.state {
        case .done(let down, let latency):
            print(String(format: "download %.1f Mbps, latency %.0f ms", down, latency))
        case .failed(let why): print("failed: \(why)")
        default: print("timed out")
        }
        exit(0)
    }
}

if let i = CommandLine.arguments.firstIndex(of: "--render-ui") {
    app.setActivationPolicy(.accessory)
    MainActor.assumeIsolated { RenderUI.run(into: CommandLine.arguments.indices.contains(i + 1)
                 ? CommandLine.arguments[i + 1] : ".") }
}

#endif

let delegate = AppDelegate()
app.delegate = delegate
app.run()
