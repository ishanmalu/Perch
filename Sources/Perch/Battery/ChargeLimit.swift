import AppKit
import Combine
import IOKit.ps

/// Stop charging at a set level to slow battery wear.
///
/// Charging can only be inhibited by writing to the SMC, which needs root.
/// Rather than ask for a password every time the battery crosses the line, a
/// small root helper is installed once (a copy of Perch's own binary, run as
/// a LaunchDaemon with `--charge-daemon`). It reads the limit from a file the
/// app writes and flips charging on and off around it.
///
/// Fail-safe by design: uninstalling, or the helper exiting for any reason,
/// re-enables charging first. A limit of 100 means "off".
enum ChargeControl {
    /// Apple Silicon firmware from macOS 13+: one ui32, non-zero inhibits.
    static let modernKey = "CHTE"
    /// Older firmware: two ui8 keys, 0x02 inhibits.
    static let legacyKeys = ["CH0B", "CH0C"]

    enum Method: Equatable { case modern, legacy, unsupported }

    static func method(_ smc: SMC) -> Method {
        if smc.info(modernKey)?.size == 4 { return .modern }
        if legacyKeys.allSatisfy({ smc.info($0)?.size == 1 }) { return .legacy }
        return .unsupported
    }

    @discardableResult
    static func setCharging(_ allowed: Bool, _ smc: SMC) -> Bool {
        switch method(smc) {
        case .modern: return smc.write(modernKey, allowed ? [0, 0, 0, 0] : [1, 0, 0, 0])
        case .legacy: return legacyKeys.allSatisfy { smc.write($0, [allowed ? 0x00 : 0x02]) }
        case .unsupported: return false
        }
    }

    /// Pure, self-tested hysteresis: stop at the limit, resume a few points
    /// below it, so the battery isn't toggled every percent.
    static func shouldCharge(percent: Int, limit: Int, currentlyAllowed: Bool, band: Int = 3) -> Bool {
        if limit >= 100 { return true }
        if percent >= limit { return false }
        if percent <= limit - band { return true }
        return currentlyAllowed
    }

    // MARK: - Config shared between app and helper

    /// The limit lives in the installing user's own Library, not a folder
    /// every account can write, so another user cannot plant, swap or
    /// symlink it. The root helper is told the exact path with `--config`.
    static let configFile: URL = {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--config"), args.indices.contains(i + 1) {
            return URL(fileURLWithPath: args[i + 1])
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("Perch/charge-limit")
    }()
    static var configDir: URL { configFile.deletingLastPathComponent() }
    static let helperDir = URL(fileURLWithPath: "/Library/Application Support/Perch")
    static let helperPath = helperDir.appendingPathComponent("perch-charge").path
    static let plistPath = "/Library/LaunchDaemons/com.ishanmalu.perch.charge.plist"
    static let label = "com.ishanmalu.perch.charge"
    /// Bumped whenever the helper's behaviour changes, so an older installed
    /// helper is noticed and replaced rather than left running old code.
    static let helperVersion = 2

    static func readLimit() -> Int {
        // The owner the file must have: the installing user for the root
        // helper (no --owner means nothing is trusted), ourselves in the app.
        let owner: uid_t
        if geteuid() == 0 {
            guard let o = expectedOwner, configIsTrustworthy() else { return 100 }
            owner = o
        } else {
            owner = getuid()
        }
        guard let text = readSmallFile(configFile.path, owner: owner),
              let v = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return 100 }
        return clampLimit(v)
    }

    static func clampLimit(_ v: Int) -> Int { min(100, max(50, v)) }

    /// Reads a short regular file without following a symlink or blocking
    /// on a FIFO, and only if `owner` owns it.
    static func readSmallFile(_ path: String, owner: uid_t, maxBytes: Int = 16) -> String? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == owner,
              st.st_size <= off_t(maxBytes) else { return nil }
        var buf = [UInt8](repeating: 0, count: maxBytes)
        let n = read(fd, &buf, maxBytes)
        guard n >= 0 else { return nil }
        return String(decoding: buf[0..<n], as: UTF8.self)
    }

    static func writeLimit(_ v: Int) {
        // Our own Library folder: no permission changes by path, nothing
        // another account can redirect.
        try? FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        try? String(clampLimit(v)).write(to: configFile, atomically: true, encoding: .utf8)
    }

    /// No symlinks, a regular file and a directory owned by the installing
    /// user, and neither writable by group or others.
    static func configIsTrustworthy() -> Bool {
        guard let owner = expectedOwner else { return false }
        var d = stat(), f = stat()
        guard lstat(configDir.path, &d) == 0, lstat(configFile.path, &f) == 0,
              (d.st_mode & S_IFMT) == S_IFDIR, (f.st_mode & S_IFMT) == S_IFREG,
              d.st_uid == owner, f.st_uid == owner,
              d.st_mode & (S_IWGRP | S_IWOTH) == 0, f.st_mode & (S_IWGRP | S_IWOTH) == 0
        else { return false }
        return true
    }

    /// The account that installed the helper, passed as `--owner <uid>`.
    static let expectedOwner: uid_t? = {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--owner"), args.indices.contains(i + 1) else { return nil }
        return uid_t(args[i + 1])
    }()

    /// What the installed helper's plist says about it, or nil when none is.
    static var installedHelper: (version: Int, owner: uid_t?)? {
        guard let dict = NSDictionary(contentsOfFile: plistPath),
              let args = dict["ProgramArguments"] as? [String] else { return nil }
        func value(_ flag: String) -> String? {
            args.firstIndex(of: flag).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
        }
        return (Int(value("--helper-version") ?? "") ?? 1, value("--owner").flatMap { uid_t($0) })
    }

    /// Installed, current, and set up for this account.
    static var helperInstalled: Bool {
        guard let h = installedHelper else { return false }
        return h.version >= helperVersion && h.owner == getuid()
    }

    /// An older helper (or one for another account) is still registered.
    static var helperOutdated: Bool { installedHelper != nil && !helperInstalled }

    /// Whether launchd is actually running the helper. The plist only says it
    /// was installed. Reading this needs no privileges.
    static func helperIsRunning() -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["print", "system/\(label)"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 && isRunning(launchctlPrint: String(decoding: data, as: UTF8.self))
    }

    /// Pure, self-tested. The job's own state is indented once; anything
    /// deeper belongs to something nested inside it.
    static func isRunning(launchctlPrint text: String) -> Bool {
        text.split(separator: "\n").contains("\tstate = running")
    }

    // MARK: - Helper process (runs as root)

    static func runDaemon() -> Never {
        guard let smc = SMC() else { fputs("perch-charge: no SMC\n", stderr); exit(1) }
        // Exit 0 so launchd (KeepAlive: SuccessfulExit=false) does not respawn
        // a helper that can never do anything on this hardware.
        guard method(smc) != .unsupported else { fputs("perch-charge: charging keys not found\n", stderr); exit(0) }

        // Whatever ends this process, charging must come back on. Signals are
        // routed through dispatch sources so the cleanup runs as ordinary
        // code, not inside a signal handler where IOKit isn't safe to call.
        var sources: [DispatchSourceSignal] = []
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler {
                setCharging(true, smc)
                exit(0)
            }
            src.resume()
            sources.append(src)
        }

        var allowed = true
        setCharging(true, smc)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: 20)
        timer.setEventHandler {
            let limit = readLimit()
            guard let b = BatteryInfo.read() else { return }
            let want = shouldCharge(percent: b.percent, limit: limit, currentlyAllowed: allowed)
            if want != allowed, setCharging(want, smc) { allowed = want }
        }
        timer.resume()
        withExtendedLifetime((sources, timer)) { dispatchMain() }
    }

    // MARK: - Install / remove (one admin prompt each)

    enum AdminResult: Equatable {
        case done
        case cancelled          // the user closed the password prompt
        case failed(String)
    }

    static func installHelper() -> AdminResult {
        guard let exe = Bundle.main.executablePath,
              let hash = sha256(ofFile: exe) else { return .failed("Perch couldn't read its own program file.") }
        if readSmallFile(configFile.path, owner: getuid()) == nil { writeLimit(80) }
        // The plist is built inside the privileged script, so nothing in a
        // user-writable place can be swapped while the password prompt is up.
        let plist = Self.plist(owner: getuid(), config: configFile.path)
        // The binary is copied to a root-owned place first and only installed
        // if it is byte-for-byte what was hashed before the prompt.
        let staged = helperPath + ".new"
        let script = [
            "mkdir -p \(q(helperDir.path))",
            "chown root:wheel \(q(helperDir.path))", "chmod 755 \(q(helperDir.path))",
            "rm -f \(q(staged))",
            "cp \(q(exe)) \(q(staged))",
            "chown root:wheel \(q(staged))", "chmod 755 \(q(staged))",
            "[ \"$(shasum -a 256 \(q(staged)) | cut -d' ' -f1)\" = \(q(hash)) ]",
            "{ launchctl bootout system/\(label) 2>/dev/null || true; }",
            "mv -f \(q(staged)) \(q(helperPath))",
            "rm -f \(q(plistPath))",
            "printf '%s' \(q(plist)) > \(q(plistPath))",
            "chown root:wheel \(q(plistPath))", "chmod 644 \(q(plistPath))",
            bootstrapScript,
        ].joined(separator: " && ")
        return runAsAdmin(script, prompt: "Perch needs to install a small helper to control battery charging.")
    }

    /// launchd can refuse a job for a moment after booting out its previous
    /// copy, so this tries for a few seconds. If it never starts, the files go
    /// again: left behind, they would read as an installed, working helper.
    private static let bootstrapScript = "{ up=1; for i in 1 2 3 4 5; do "
        + "if launchctl bootstrap system \(q(plistPath)) 2>/dev/null; then up=0; break; fi; sleep 1; done; "
        + "[ $up = 0 ] || { rm -f \(q(plistPath)) \(q(helperPath)); "
        + "echo 'macOS did not start the battery helper.' >&2; exit 1; }; }"

    static func plist(owner: uid_t, config: String) -> String {
        func x(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
             .replacingOccurrences(of: ">", with: "&gt;")
        }
        let args = [helperPath, "--charge-daemon", "--owner", String(owner), "--config", config,
                    "--helper-version", String(helperVersion)]
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
          <key>Label</key><string>\(label)</string>
          <key>ProgramArguments</key><array>\(args.map { "<string>\(x($0))</string>" }.joined())</array>
          <key>RunAtLoad</key><true/>
          <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
        </dict></plist>
        """
    }

    static func sha256(ofFile path: String) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
        p.arguments = ["-a", "256", path]
        let out = Pipe()
        p.standardOutput = out
        guard (try? p.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0,
              let hex = String(data: data, encoding: .utf8)?.split(separator: " ").first,
              hex.count == 64 else { return nil }
        return String(hex)
    }

    static func removeHelper() -> AdminResult {
        // bootout sends SIGTERM, which re-enables charging before it exits.
        let script = "launchctl bootout system/\(label) 2>/dev/null; rm -f \(q(plistPath)) \(q(helperPath))"
        return runAsAdmin(script, prompt: "Perch will remove its battery helper and turn normal charging back on.")
    }

    private static func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    private static func runAsAdmin(_ shell: String, prompt: String) -> AdminResult {
        let escaped = shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let src = "do shell script \"\(escaped)\" with prompt \"\(prompt)\" with administrator privileges"
        guard let script = NSAppleScript(source: src) else { return .failed("The administrator request couldn't be made.") }
        var err: NSDictionary?
        script.executeAndReturnError(&err)
        guard let err else { return .done }
        if err[NSAppleScript.errorNumber] as? Int == -128 { return .cancelled }
        return .failed(err[NSAppleScript.errorMessage] as? String ?? "macOS gave no reason.")
    }
}

/// App-side state for the battery settings page.
final class BatteryModel: ObservableObject {
    static let shared = BatteryModel()
    @Published private(set) var info: BatteryInfo?
    @Published private(set) var helperInstalled = ChargeControl.helperInstalled
    @Published private(set) var helperOutdated = ChargeControl.helperOutdated
    /// False once launchd says an installed helper isn't running, when the
    /// limit is only a number on screen.
    @Published private(set) var helperRunning = true
    @Published private(set) var supported: Bool = {
        guard let smc = SMC() else { return false }
        return ChargeControl.method(smc) != .unsupported
    }()
    @Published var limit: Int = ChargeControl.readLimit() {
        didSet { ChargeControl.writeLimit(limit) }
    }

    private var powerSource: CFRunLoopSource?

    /// Live updates while the Battery tab is open, driven by macOS's own
    /// power-source notifications rather than a polling timer.
    func watch(_ on: Bool) {
        if on, powerSource == nil {
            let ctx = Unmanaged.passUnretained(self).toOpaque()
            powerSource = IOPSNotificationCreateRunLoopSource({ ctx in
                guard let ctx else { return }
                Unmanaged<BatteryModel>.fromOpaque(ctx).takeUnretainedValue().refresh()
            }, ctx)?.takeRetainedValue()
            if let powerSource { CFRunLoopAddSource(CFRunLoopGetMain(), powerSource, .commonModes) }
        } else if !on, let src = powerSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
            powerSource = nil
        }
    }

    func refresh() {
        // The health figure may need a (cached) system_profiler call, and the
        // helper's state a launchctl one; keep both off the main thread.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let fresh = BatteryInfo.read()
            let running = !ChargeControl.helperInstalled || ChargeControl.helperIsRunning()
            DispatchQueue.main.async {
                guard let self else { return }
                if self.info != fresh { self.info = fresh }
                if self.helperRunning != running { self.helperRunning = running }
            }
        }
        helperInstalled = ChargeControl.helperInstalled
        helperOutdated = ChargeControl.helperOutdated
        // The installer may have written a default; show what the helper uses.
        let onDisk = ChargeControl.readLimit()
        if onDisk != limit { limit = onDisk }
    }

    func install() {
        let result = ChargeControl.installHelper()
        refresh()
        switch result {
        case .done: confirmRunning()
        case .cancelled: break
        case .failed(let why): Notifier.show("Couldn't turn on the charge limit", why, duration: 5)
        }
    }

    /// Says the limit is on only once launchd reports the helper running.
    private func confirmRunning() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var running = ChargeControl.helperIsRunning()
            for _ in 0..<6 where !running {
                Thread.sleep(forTimeInterval: 0.5)
                running = ChargeControl.helperIsRunning()
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.helperRunning = running
                if running {
                    Notifier.show("Charge limit on", "Charging stops at \(self.limit)%.", duration: 3)
                } else {
                    Notifier.show("The charge limit isn't working",
                                  "The battery helper was installed but isn't running.", duration: 5)
                }
            }
        }
    }

    func remove() {
        switch ChargeControl.removeHelper() {
        case .done: Notifier.show("Charge limit off", "Normal charging is back on.", duration: 3)
        case .cancelled: break
        case .failed(let why): Notifier.show("Couldn't remove the battery helper", why, duration: 5)
        }
        refresh()
    }
}
