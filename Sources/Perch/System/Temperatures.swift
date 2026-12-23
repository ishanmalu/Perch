import Foundation

/// Component temperatures from the SMC, readable without root.
///
/// Apple Silicon publishes dozens of sensors per component under families of
/// four-character keys, and the exact keys differ by chip. So rather than a
/// per-model table, keys are grouped by prefix once at startup and each group
/// is reported as its average and hottest reading.
final class Temperatures: ObservableObject {
    static let shared = Temperatures()

    enum Component: String, CaseIterable, Identifiable {
        case cpu = "CPU", gpu = "GPU", memory = "Memory", ssd = "SSD", battery = "Battery"
        var id: String { rawValue }

        /// Key prefixes for each family. `Tp`/`Te` are the performance and
        /// efficiency clusters, `Tg` the GPU, `TM` the memory power supply
        /// (RAM itself is in the chip package and has no sensor), `TH` the NAND,
        /// `TB` the cells.
        var prefixes: [String] {
            switch self {
            case .cpu: return ["Tp", "Te"]
            case .gpu: return ["Tg"]
            case .memory: return ["TM"]
            case .ssd: return ["TH"]
            case .battery: return ["TB"]
            }
        }

        var symbol: String {
            switch self {
            case .cpu: return "cpu"
            case .gpu: return "square.stack.3d.up"
            case .memory: return "memorychip"
            case .ssd: return "internaldrive"
            case .battery: return "battery.75percent"
            }
        }
    }

    struct Reading: Identifiable {
        let component: Component
        let average: Double
        let hottest: Double
        var id: String { component.id }
    }

    @Published private(set) var readings: [Reading] = []

    func reading(_ c: Component) -> Reading? {
        if RenderMode.isActive { return Reading(component: c, average: 44, hottest: 52) }
        return readings.first { $0.component == c }
    }

    private let queue = DispatchQueue(label: "perch.temperatures", qos: .utility)
    private var smc: SMC?
    private var keys: [Component: [String]]?

    /// Called from the hardware sampler; does its SMC work off the main thread.
    func sample() {
        queue.async {
            if self.keys == nil { self.discover() }
            guard let smc = self.smc, let keys = self.keys else { return }
            var values: [Component: [Double]] = [:]
            for (component, list) in keys {
                values[component] = list.compactMap { smc.read($0).flatMap(Self.decodeFloat) }
            }
            let result = Self.summarize(values)
            DispatchQueue.main.async { self.readings = result }
        }
    }

    private func discover() {
        smc = SMC()
        guard let smc else { keys = [:]; return }
        var found: [Component: [String]] = [:]
        for key in smc.allKeys() {
            guard let c = Component.allCases.first(where: { c in c.prefixes.contains { key.hasPrefix($0) } }),
                  smc.info(key)?.type.hasPrefix("flt") == true else { continue }
            found[c, default: []].append(key)
        }
        keys = found
    }

    /// SMC floats are little-endian on Apple Silicon.
    static func decodeFloat(_ bytes: [UInt8]) -> Double? {
        guard bytes.count >= 4 else { return nil }
        let bits = UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
        return Double(Float(bitPattern: bits))
    }

    /// Many keys in a family are idle, offsets or limits that read as 0 or
    /// below; only values a real die or cell could be at are kept.
    static let plausible = 10.0...125.0

    static func summarize(_ values: [Component: [Double]]) -> [Reading] {
        Component.allCases.compactMap { c in
            let v = (values[c] ?? []).filter { $0.isFinite && plausible.contains($0) }
            guard !v.isEmpty else { return nil }
            return Reading(component: c, average: v.reduce(0, +) / Double(v.count), hottest: v.max()!)
        }
    }
}
