import Foundation
import AppKit
import Combine
import IOKit.ps
import Darwin

/// macOS's own verdict on memory, the one behind Activity Monitor's graph.
enum MemoryPressure: Int32 {
    case normal = 1, warning = 2, critical = 4

    var title: String {
        switch self {
        case .normal: return "Normal"
        case .warning: return "Warning"
        case .critical: return "Critical"
        }
    }
}

struct SystemSnapshot {
    var cpuUser = 0.0, cpuSystem = 0.0, cpuIdle = 100.0
    var cpuUsed: Double { min(100, max(0, 100 - cpuIdle)) }

    var memUsed: UInt64 = 0, memTotal: UInt64 = 1
    var memPressure = MemoryPressure.normal
    var memPercent: Double { Double(memUsed) / Double(memTotal) * 100 }

    var swapUsed: UInt64 = 0

    var diskFree: UInt64 = 0, diskTotal: UInt64 = 1
    var diskPercent: Double { Double(diskTotal - diskFree) / Double(diskTotal) * 100 }

    var netIn: Double = 0, netOut: Double = 0   // bytes/sec

    var batteryPercent: Int? = nil
    var batteryCharging = false                 // actually taking charge
    var batteryOnPower = false                  // plugged in, charging or not
    var batteryTimeMinutes: Int? = nil

    var uptime: TimeInterval = 0
    var loadAverage: [Double] = [0, 0, 0]
    var thermalPressure: String = "Nominal"
}

/// Samples CPU / memory / disk / network / battery on a timer.
final class SystemMonitor: ObservableObject {
    static let shared = SystemMonitor()

    @Published private(set) var snapshot = SystemSnapshot()
    /// Rolling history for the sparklines in the panel.
    @Published private(set) var cpuHistory: [Double] = []
    @Published private(set) var memHistory: [Double] = []

    private var timer: Timer?
    private var previousCPU: [UInt32] = []
    private var previousNet: (counters: [String: InterfaceCounters], at: Date)?
    private var powerSource: CFRunLoopSource?
    /// Views currently showing live stats. A set, not a counter, so an
    /// unpaired onAppear can never leave full-rate sampling running.
    private var viewers: Set<String> = []

    /// Energy policy: full sampling only while someone is looking. In the
    /// background nothing polls unless the menu-bar title shows CPU, memory or
    /// network, or the keep-awake trigger watches the CPU, and then only that
    /// figure, slowly. Battery figures follow macOS's power-source
    /// notifications instead of a timer.
    func start() {
        if powerSource == nil {
            let ctx = Unmanaged.passUnretained(self).toOpaque()
            powerSource = IOPSNotificationCreateRunLoopSource({ ctx in
                guard let ctx else { return }
                let me = Unmanaged<SystemMonitor>.fromOpaque(ctx).takeUnretainedValue()
                var s = me.snapshot
                me.readBattery(into: &s)
                me.snapshot = s
            }, ctx)?.takeRetainedValue()
            if let powerSource { CFRunLoopAddSource(CFRunLoopGetMain(), powerSource, .commonModes) }
        }
        reschedule()
    }

    func stop() { timer?.invalidate(); timer = nil }

    /// Call with true when a live-stats view appears and false when it goes.
    func setVisible(_ visible: Bool, viewer: String = "panel") {
        let changed = visible ? viewers.insert(viewer).inserted : viewers.remove(viewer) != nil
        if changed { reschedule() }
    }

    /// Pure, self-tested: what has to be sampled with no panel open. Battery
    /// saver pauses the menu-bar figure, but not the keep-awake trigger, which
    /// would otherwise act on a frozen reading.
    static func backgroundFigures(stat: String, trigger: String, saver: Bool) -> Set<String> {
        var out: Set<String> = []
        if !saver, ["cpu", "mem", "net"].contains(stat) { out.insert(stat) }
        if trigger == SleepTrigger.cpuBusy.rawValue { out.insert("cpu") }
        return out
    }

    private var backgroundFigures: Set<String> {
        Self.backgroundFigures(stat: Prefs.shared.menuBarStat, trigger: Prefs.shared.wakeTrigger,
                               saver: EnergySaver.shared.isActive)
    }

    /// How often anything in an open panel refreshes.
    static var panelInterval: Double {
        EnergySaver.shared.isActive ? max(6, Prefs.shared.sampleInterval) : Prefs.shared.sampleInterval
    }

    /// Re-evaluate after the menu-bar stat, sample interval or trigger changes.
    func reschedule() {
        stop()
        let foreground = !viewers.isEmpty
        guard foreground || !backgroundFigures.isEmpty else {
            var s = snapshot; readBattery(into: &s); snapshot = s
            return
        }
        let interval = foreground ? Self.panelInterval : max(5, Prefs.shared.sampleInterval * 2.5)
        sample(full: foreground)
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.sample(full: !self.viewers.isEmpty)
        }
        // Let macOS coalesce our wake-ups with others'.
        t.tolerance = interval * (foreground ? 0.1 : 0.5)
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func sample(full: Bool) {
        var s = snapshot
        if full {
            readCPU(into: &s)
            readMemory(into: &s)
            readDisk(into: &s)
            readNetwork(into: &s)
            readBattery(into: &s)
            s.uptime = ProcessInfo.processInfo.systemUptime
            s.loadAverage = Self.loadAverage()
            s.thermalPressure = Self.thermalState()
        } else {
            let needed = backgroundFigures
            if needed.contains("cpu") { readCPU(into: &s) }
            if needed.contains("mem") { readMemory(into: &s) }
            if needed.contains("net") { readNetwork(into: &s) }
        }
        snapshot = s
        // Sparkline history only matters to the panel.
        if full {
            cpuHistory = Array((cpuHistory + [s.cpuUsed]).suffix(60))
            memHistory = Array((memHistory + [s.memPercent]).suffix(60))
        }
    }

    // MARK: - CPU

    private func readCPU(into s: inout SystemSnapshot) {
        var count = mach_msg_type_number_t(0)
        var info: processor_info_array_t?
        var cpus = natural_t(0)
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &cpus, &info, &count) == KERN_SUCCESS,
              let info else { return }
        defer { vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(count) * 4) }

        var ticks = [UInt32](repeating: 0, count: Int(count))
        for i in 0..<Int(count) { ticks[i] = UInt32(bitPattern: info[i]) }

        guard previousCPU.count == ticks.count else { previousCPU = ticks; return }

        var user = 0.0, sys = 0.0, idle = 0.0, nice = 0.0
        for cpu in 0..<Int(cpus) {
            let base = cpu * Int(CPU_STATE_MAX)
            func delta(_ state: Int) -> Double {
                Double(ticks[base + state] &- previousCPU[base + state])
            }
            user += delta(Int(CPU_STATE_USER))
            sys  += delta(Int(CPU_STATE_SYSTEM))
            idle += delta(Int(CPU_STATE_IDLE))
            nice += delta(Int(CPU_STATE_NICE))
        }
        previousCPU = ticks
        let total = user + sys + idle + nice
        guard total > 0 else { return }
        s.cpuUser = (user + nice) / total * 100
        s.cpuSystem = sys / total * 100
        s.cpuIdle = idle / total * 100
    }

    // MARK: - Memory

    private func readMemory(into s: inout SystemSnapshot) {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return }

        let page = UInt64(vm_kernel_page_size)
        let total = ProcessInfo.processInfo.physicalMemory
        let wired = UInt64(stats.wire_count) * page
        let compressed = UInt64(stats.compressor_page_count) * page
        // Activity Monitor's "Memory Used": app memory, wired and compressed.
        // Active pages would count cached files and miss idle app memory.
        let anonymous = UInt64(stats.internal_page_count), purgeable = UInt64(stats.purgeable_count)
        let app = (anonymous > purgeable ? anonymous - purgeable : 0) * page
        s.memUsed = min(total, app + wired + compressed)
        s.memTotal = total

        var level: Int32 = 0
        var levelSize = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &levelSize, nil, 0) == 0 {
            s.memPressure = MemoryPressure(rawValue: level) ?? .normal
        }

        var xsw = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &xsw, &size, nil, 0) == 0 { s.swapUsed = xsw.xsu_used }
    }

    // MARK: - Disk

    private func readDisk(into s: inout SystemSnapshot) {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        guard let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                        .volumeTotalCapacityKey]) else { return }
        s.diskFree = UInt64(v.volumeAvailableCapacityForImportantUsage ?? 0)
        s.diskTotal = UInt64(v.volumeTotalCapacity ?? 1)
    }

    // MARK: - Network

    /// Bytes in and out of one interface, at the kernel's own 32-bit width.
    typealias InterfaceCounters = (received: UInt32, sent: UInt32)

    /// Every interface's counters, loopback aside.
    static func interfaceCounters() -> [String: InterfaceCounters]? {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return nil }
        defer { freeifaddrs(addrs) }

        var out: [String: InterfaceCounters] = [:]
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let name = String(cString: ptr.pointee.ifa_name)
            guard ptr.pointee.ifa_addr?.pointee.sa_family == UInt8(AF_LINK), name != "lo0" else { continue }
            guard let data = ptr.pointee.ifa_data?.assumingMemoryBound(to: if_data.self) else { continue }
            out[name] = (data.pointee.ifi_ibytes, data.pointee.ifi_obytes)
        }
        return out
    }

    /// Pure, self-tested. The counters wrap every 4.29 GB, which on a fast
    /// link is minutes, so a drop from the top half is a wrap. A drop from
    /// lower down is an interface that was recreated and started from zero.
    static func counterDelta(from old: UInt32, to new: UInt32) -> UInt64 {
        if new >= old { return UInt64(new - old) }
        return old > UInt32.max / 2 ? UInt64(new &- old) : UInt64(new)
    }

    /// Pure, self-tested. Compared one interface at a time: in a single sum, a
    /// VPN disconnecting looks like traffic running backwards.
    static func traffic(from old: [String: InterfaceCounters],
                        to new: [String: InterfaceCounters]) -> (received: UInt64, sent: UInt64) {
        var total: (received: UInt64, sent: UInt64) = (0, 0)
        for (name, now) in new {
            guard let before = old[name] else { continue }
            total.received += counterDelta(from: before.received, to: now.received)
            total.sent += counterDelta(from: before.sent, to: now.sent)
        }
        return total
    }

    private func readNetwork(into s: inout SystemSnapshot) {
        guard let counters = Self.interfaceCounters() else { return }
        let now = Date()
        if let prev = previousNet {
            let dt = now.timeIntervalSince(prev.at)
            if dt > 0 {
                let moved = Self.traffic(from: prev.counters, to: counters)
                s.netIn = Double(moved.received) / dt
                s.netOut = Double(moved.sent) / dt
            }
        }
        previousNet = (counters, now)
    }

    // MARK: - Battery

    fileprivate func readBattery(into s: inout SystemSnapshot) {
        s.batteryPercent = nil
        s.batteryCharging = false
        s.batteryOnPower = false
        s.batteryTimeMinutes = nil
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else { return }
        for src in list {
            guard let d = IOPSGetPowerSourceDescription(blob, src)?.takeUnretainedValue() as? [String: Any],
                  (d[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType,
                  let current = d[kIOPSCurrentCapacityKey] as? Int,
                  let max = d[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
            s.batteryPercent = Int((Double(current) / Double(max) * 100).rounded())
            s.batteryOnPower = (d[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
            s.batteryCharging = d[kIOPSIsChargingKey] as? Bool ?? false
            let key = s.batteryCharging ? kIOPSTimeToFullChargeKey : kIOPSTimeToEmptyKey
            if let mins = d[key] as? Int, mins > 0, !(s.batteryOnPower && !s.batteryCharging) {
                s.batteryTimeMinutes = mins
            }
        }
    }

    // MARK: - Misc

    private static func loadAverage() -> [Double] {
        var loads = [Double](repeating: 0, count: 3)
        getloadavg(&loads, 3)
        return loads
    }

    private static func thermalState() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "Nominal"
        case .fair: return "Fair"
        case .serious: return "Serious"
        case .critical: return "Critical"
        @unknown default: return "Unknown"
        }
    }

    // MARK: - Formatting

    static func bytes(_ v: UInt64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        // Otherwise zero renders as the word "Zero".
        f.allowsNonnumericFormatting = false
        return f.string(fromByteCount: Int64(v))
    }

    /// RAM is sold and shown in binary units: 16 GB, not 17.18 GB.
    static func memory(_ v: UInt64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .memory
        f.allowsNonnumericFormatting = false
        return f.string(fromByteCount: Int64(v))
    }

    static func rate(_ bytesPerSec: Double) -> String {
        let v = max(0, bytesPerSec)
        if v < 1024 { return String(format: "%.0f B/s", v) }
        if v < 1024 * 1024 { return String(format: "%.0f KB/s", v / 1024) }
        return String(format: "%.1f MB/s", v / 1024 / 1024)
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let d = Int(seconds) / 86400, h = (Int(seconds) % 86400) / 3600, m = (Int(seconds) % 3600) / 60
        if d > 0 { return "\(d)d \(h)h" }
        if h > 0 { return "\(h)h \(m)m" }
        return "\(m)m"
    }
}
