import Foundation

/// Parts new servers are built from: CPUs and memory modules. Costs aren't here; they're settings of the solution.
/// The built-in catalog is two-socket Intel Xeon 6, which Dell, HPE, Cisco and Lenovo all build on. Your own copy
/// replaces it when saved as `Host Catalog.json` in the app's support folder (it may be a symlink).
public struct HostCatalog: Codable, Hashable, Sendable {
    public struct CPU: Codable, Hashable, Sendable {
        public var model: String
        /// Per CPU.
        public var cores: Int
        public var baseGHz: Double
    }
    public struct DIMM: Codable, Hashable, Sendable {
        public var sizeGiB: Double
    }

    public var name: String
    public var cpus: [CPU]
    public var dimms: [DIMM]
    /// Balanced memory layouts: modules per CPU.
    public var dimmsPerCPU: [Int]

    public static let fileName = "Host Catalog.json"
    public static let builtIn = HostCatalog(
        name: "Built-in Intel Xeon 6 catalog",
        cpus: [
            CPU(model: "Xeon 6517P", cores: 16, baseGHz: 3.2),
            CPU(model: "Xeon 6527P", cores: 24, baseGHz: 3.0),
            CPU(model: "Xeon 6530P", cores: 32, baseGHz: 2.3),
            CPU(model: "Xeon 6730P", cores: 32, baseGHz: 2.5),
            CPU(model: "Xeon 6740P", cores: 48, baseGHz: 2.1),
            CPU(model: "Xeon 6747P", cores: 48, baseGHz: 2.7),
            CPU(model: "Xeon 6760P", cores: 64, baseGHz: 2.2),
            CPU(model: "Xeon 6767P", cores: 64, baseGHz: 2.4),
            CPU(model: "Xeon 6787P", cores: 86, baseGHz: 2.0),
        ],
        dimms: [
            DIMM(sizeGiB: 32), DIMM(sizeGiB: 64), DIMM(sizeGiB: 96), DIMM(sizeGiB: 128),
        ],
        dimmsPerCPU: [8, 16])

    /// Problems that stop the catalog from being used (empty when valid).
    public var problems: [String] {
        var p: [String] = []
        if cpus.isEmpty { p.append("lists no CPUs") }
        if dimms.isEmpty || dimmsPerCPU.isEmpty { p.append("lists no memory") }
        if cpus.contains(where: { $0.cores < 1 || $0.cores > 1024 }) { p.append("a CPU has no cores") }
        if dimms.contains(where: { $0.sizeGiB < 1 }) || dimmsPerCPU.contains(where: { $0 < 1 }) { p.append("a memory module has no size") }
        return p
    }

    public static func read(_ url: URL) throws -> HostCatalog {
        let catalog = try JSONDecoder().decode(HostCatalog.self, from: Data(contentsOf: url))
        guard catalog.problems.isEmpty else { throw ExtensionError(catalog.problems.joined(separator: "; ")) }
        return catalog
    }

    /// Your catalog when there is one, else the built-in one; `problem` says why yours couldn't be used.
    public static func current(in folder: URL = SolutionLibrary.supportDirectory) -> (catalog: HostCatalog, problem: String?) {
        let url = folder.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return (builtIn, nil) }
        do { return (try read(url), nil) } catch let e as DecodingError {
            return (builtIn, describeDecodingError(e))
        } catch { return (builtIn, error.localizedDescription) }
    }

    /// One buildable server.
    struct Option: Hashable {
        var cpu: CPU
        var sockets: Int
        var ramGiB: Double
        var dimmGiB: Double
        var dimmCount: Int

        var cores: Int { cpu.cores * sockets }
        var cpuLabel: String { "\(sockets) × \(cpu.model) (\(cpu.cores) cores, \(String(format: "%g", cpu.baseGHz)) GHz)" }
        var ramLabel: String { "\(WorkloadConsolidation.ramLabel(ramGiB)) (\(dimmCount) × \(SFmt.num(dimmGiB)) GB)" }
        func licensed(_ coreMin: Double) -> Double { Double(sockets) * max(coreMin, Double(cpu.cores)) }
    }

    /// One build for each core count and memory size, up to `maxRAM`: the CPU with the highest clock, and the fewest memory
    /// modules, which leaves slots free. `cores` (per CPU, 0 for any) narrows the CPUs. Servers have two CPUs unless
    /// `sockets` says otherwise.
    func options(maxRAM: Double, cores: Int = 0, sockets: Int = 2) -> [Option] {
        var cpuFor: [Int: CPU] = [:]
        for c in cpus where cores == 0 || c.cores == cores {
            if let old = cpuFor[c.cores], old.baseGHz >= c.baseGHz { continue }
            cpuFor[c.cores] = c
        }
        struct Memory { var size: Double, count: Int }
        var memoryFor: [Double: Memory] = [:]
        for d in dimms {
            for n in dimmsPerCPU {
                let count = n * sockets
                let total = d.sizeGiB * Double(count)
                if let old = memoryFor[total], old.count <= count { continue }
                memoryFor[total] = Memory(size: d.sizeGiB, count: count)
            }
        }
        var sizes = memoryFor.keys.filter { $0 <= maxRAM }.sorted()
        if sizes.isEmpty, let smallest = memoryFor.keys.min() { sizes = [smallest] }
        var out: [Option] = []
        for n in cpuFor.keys.sorted() {
            guard let cpu = cpuFor[n] else { continue }
            for size in sizes {
                guard let m = memoryFor[size] else { continue }
                out.append(Option(cpu: cpu, sockets: sockets, ramGiB: size, dimmGiB: m.size, dimmCount: m.count))
            }
        }
        return out
    }
}
