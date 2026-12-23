import Foundation
import IOKit
import SystemConfiguration
import Darwin

/// Hardware detail behind the summary gauges: per-core CPU, GPU utilisation,
/// disk throughput and per-interface network.
///
/// Everything here works unprivileged. Component temperatures come from the
/// SMC through `Temperatures`, sampled on the same tick.
final class HardwareStats: ObservableObject {
    struct Core: Identifiable {
        let id: Int
        let usage: Double        // 0...100
    }

    struct Interface: Identifiable {
        let id: String
        let name: String
        let isWiFi: Bool
        var bytesIn: UInt64
        var bytesOut: UInt64
        var rateIn: Double = 0
        var rateOut: Double = 0
    }

    static let shared = HardwareStats()

    @Published private(set) var cores: [Core] = []
    @Published private(set) var gpuUsage: Double?          // nil when unreadable
    @Published private(set) var gpuName: String?
    @Published private(set) var diskRead: Double = 0       // bytes/sec
    @Published private(set) var diskWrite: Double = 0
    @Published private(set) var interfaces: [Interface] = []
    /// Rolling history for the detail sparklines.
    @Published private(set) var gpuHistory: [Double] = []
    @Published private(set) var diskHistory: [Double] = []
    @Published private(set) var netHistory: [Double] = []

    private var previousCoreTicks: [UInt32] = []
    private var previousDisk: (drives: [UInt64: DriveBytes], at: Date)?
    /// Last raw counter reading, kept at the kernel's own 32-bit width.
    private var previousInterfaces: [String: SystemMonitor.InterfaceCounters] = [:]
    /// Wrap-corrected lifetime totals, accumulated from each delta.
    private var interfaceTotals: [String: (UInt64, UInt64)] = [:]
    private var previousInterfaceAt: Date?
    private var timer: Timer?
    var isRunning: Bool { timer != nil }

    func start() {
        guard timer == nil else { return }
        sample()
        timer = Timer.scheduledTimer(withTimeInterval: SystemMonitor.panelInterval, repeats: true) { [weak self] _ in
            self?.sample()
        }
        timer?.tolerance = 0.2   // let macOS coalesce wake-ups
        RunLoop.main.add(timer!, forMode: .common)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// Picks up a new interval after battery saver or "Sample every" changes.
    func restartIfRunning() {
        guard timer != nil else { return }
        stop(); start()
    }

    private func sample() {
        Temperatures.shared.sample()
        let cores = readCores()
        let gpu = readGPU()
        let disk = readDisk()
        let nets = readInterfaces()
        DispatchQueue.main.async {
            self.cores = cores
            if let gpu {
                self.gpuUsage = gpu.usage
                self.gpuName = gpu.name
                self.gpuHistory = Array((self.gpuHistory + [gpu.usage]).suffix(60))
            }
            if let disk {
                self.diskRead = disk.read
                self.diskWrite = disk.write
                // Scaled so the sparkline is readable next to percentage traces.
                let mbps = (disk.read + disk.write) / 1_048_576
                self.diskHistory = Array((self.diskHistory + [min(100, mbps * 2)]).suffix(60))
            }
            self.interfaces = nets
            let netTotal = nets.reduce(0.0) { $0 + $1.rateIn + $1.rateOut } / 1_048_576
            self.netHistory = Array((self.netHistory + [min(100, netTotal * 20)]).suffix(60))
        }
    }

    // MARK: - CPU cores

    private func readCores() -> [Core] {
        var count = mach_msg_type_number_t(0)
        var info: processor_info_array_t?
        var cpus = natural_t(0)
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO,
                                  &cpus, &info, &count) == KERN_SUCCESS,
              let info else { return cores }
        defer { vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(count) * 4) }

        var ticks = [UInt32](repeating: 0, count: Int(count))
        for i in 0..<Int(count) { ticks[i] = UInt32(bitPattern: info[i]) }

        guard previousCoreTicks.count == ticks.count else {
            previousCoreTicks = ticks
            return cores
        }

        var result: [Core] = []
        for cpu in 0..<Int(cpus) {
            let base = cpu * Int(CPU_STATE_MAX)
            func delta(_ state: Int) -> Double {
                Double(ticks[base + state] &- previousCoreTicks[base + state])
            }
            let user = delta(Int(CPU_STATE_USER)) + delta(Int(CPU_STATE_NICE))
            let system = delta(Int(CPU_STATE_SYSTEM))
            let idle = delta(Int(CPU_STATE_IDLE))
            let total = user + system + idle
            result.append(Core(id: cpu, usage: total > 0 ? (user + system) / total * 100 : 0))
        }
        previousCoreTicks = ticks
        return result
    }

    // MARK: - GPU

    /// Apple's accelerator drivers publish a utilisation percentage in the
    /// IORegistry. It needs no entitlement, unlike anything in the SMC.
    private func readGPU() -> (usage: Double, name: String)? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                           IOServiceMatching("IOAccelerator"),
                                           &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }

        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            var properties: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(service, &properties,
                                                    kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let dict = properties?.takeRetainedValue() as? [String: Any],
                  let stats = dict["PerformanceStatistics"] as? [String: Any] else { continue }

            let usage = (stats["Device Utilization %"] as? NSNumber)?.doubleValue
                ?? (stats["GPU Activity(%)"] as? NSNumber)?.doubleValue
            guard let usage else { continue }

            var name = "GPU"
            if let model = dict["model"] as? Data,
               let decoded = String(data: model, encoding: .utf8) {
                name = decoded.trimmingCharacters(in: .controlCharacters)
            } else if let model = dict["model"] as? String {
                name = model
            }
            return (usage, name)
        }
        return nil
    }

    // MARK: - Disk throughput

    typealias DriveBytes = (read: UInt64, write: UInt64)

    /// Pure, self-tested. Compared drive by drive, so ejecting one doesn't make
    /// the total run backwards.
    static func diskTraffic(from old: [UInt64: DriveBytes], to new: [UInt64: DriveBytes]) -> DriveBytes {
        var total: DriveBytes = (0, 0)
        for (id, now) in new {
            guard let before = old[id], now.read >= before.read, now.write >= before.write else { continue }
            total.read += now.read - before.read
            total.write += now.write - before.write
        }
        return total
    }

    private func readDisk() -> (read: Double, write: Double)? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                           IOServiceMatching("IOBlockStorageDriver"),
                                           &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }

        var drives: [UInt64: DriveBytes] = [:]
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            var properties: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(service, &properties,
                                                    kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let dict = properties?.takeRetainedValue() as? [String: Any],
                  let stats = dict["Statistics"] as? [String: Any] else { continue }
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS else { continue }
            drives[id] = ((stats["Bytes (Read)"] as? NSNumber)?.uint64Value ?? 0,
                          (stats["Bytes (Write)"] as? NSNumber)?.uint64Value ?? 0)
        }

        let now = Date()
        defer { previousDisk = (drives, now) }
        guard let previous = previousDisk else { return nil }
        let elapsed = now.timeIntervalSince(previous.at)
        guard elapsed > 0 else { return nil }
        let moved = Self.diskTraffic(from: previous.drives, to: drives)
        return (Double(moved.read) / elapsed, Double(moved.write) / elapsed)
    }

    // MARK: - Network interfaces

    private func readInterfaces() -> [Interface] {
        guard let totals = SystemMonitor.interfaceCounters() else { return interfaces }
        learnPorts(totals.keys)

        let now = Date()
        let elapsed = previousInterfaceAt.map { now.timeIntervalSince($0) } ?? 0
        var result: [Interface] = []
        for (name, bytes) in totals {
            // An interface seen for the first time has moved nothing yet.
            let previous = previousInterfaces[name] ?? bytes
            let received = SystemMonitor.counterDelta(from: previous.received, to: bytes.received)
            let sent = SystemMonitor.counterDelta(from: previous.sent, to: bytes.sent)
            var running = interfaceTotals[name] ?? (0, 0)
            running.0 &+= received
            running.1 &+= sent
            interfaceTotals[name] = running

            var iface = Interface(id: name, name: ports[name]?.name ?? Self.friendlyName(name),
                                  isWiFi: ports[name]?.isWiFi ?? false,
                                  bytesIn: running.0, bytesOut: running.1)
            if elapsed > 0 {
                iface.rateIn = Double(received) / elapsed
                iface.rateOut = Double(sent) / elapsed
            }
            result.append(iface)
        }
        previousInterfaces = totals
        previousInterfaceAt = now
        // Idle VPN tunnels have lifetime bytes but no current traffic, and
        // listing five of them buries the interface actually in use.
        return result
            .filter { $0.rateIn + $0.rateOut > 0 || $0.bytesIn + $0.bytesOut > 1_000_000 }
            .sorted { ($0.rateIn + $0.rateOut) > ($1.rateIn + $1.rateOut) }
    }

    /// What macOS calls each hardware port. en0 is Wi-Fi on a MacBook but
    /// Ethernet on most desktops, so the BSD name alone can't say.
    private var ports: [String: (name: String, isWiFi: Bool)] = [:]
    private var askedPorts: Set<String> = []

    /// Looks the ports up again only when an interface not seen before shows up.
    private func learnPorts(_ names: some Sequence<String>) {
        guard !askedPorts.isSuperset(of: names) else { return }
        askedPorts.formUnion(names)
        for port in SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? [] {
            guard let bsd = SCNetworkInterfaceGetBSDName(port) as String?,
                  let name = SCNetworkInterfaceGetLocalizedDisplayName(port) as String? else { continue }
            let type = SCNetworkInterfaceGetInterfaceType(port) as String?
            ports[bsd] = (name, type == kSCNetworkInterfaceTypeIEEE80211 as String)
        }
    }

    /// For interfaces that aren't hardware ports.
    private static func friendlyName(_ bsd: String) -> String {
        switch bsd {
        case let n where n.hasPrefix("utun") || n.hasPrefix("ipsec"): return "VPN (\(bsd))"
        case let n where n.hasPrefix("bridge"): return "Bridge (\(bsd))"
        case let n where n.hasPrefix("awdl"): return "AirDrop"
        case let n where n.hasPrefix("anpi"): return "Internal (\(bsd))"
        default: return bsd
        }
    }
}
