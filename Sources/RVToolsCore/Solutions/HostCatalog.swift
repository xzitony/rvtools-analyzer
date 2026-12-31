import Foundation

/// New servers a plan can buy: CPUs, memory modules and a base server price, with the date the prices were checked.
/// The built-in catalog is two-socket Intel Xeon 6, which Dell, HPE, Cisco and Lenovo all build on. Your own copy, with
/// quoted prices, replaces it when saved as `Host Catalog.json` in the app's support folder (it may be a symlink).
public struct HostCatalog: Codable, Hashable, Sendable {
    public struct CPU: Codable, Hashable, Sendable {
        public var model: String
        /// Per CPU.
        public var cores: Int
        public var baseGHz: Double
        public var price: Double
    }
    public struct DIMM: Codable, Hashable, Sendable {
        public var sizeGiB: Double
        public var price: Double
    }

    public var name: String
    /// When the prices were checked, yyyy-MM-dd.
    public var asOf: String
    public var source: String
    /// Server models these configurations are sold in.
    public var servers: [String]
    /// Chassis, NICs, boot drives, power supplies and support, without CPUs, memory or data drives.
    public var basePrice: Double
    public var cpus: [CPU]
    public var dimms: [DIMM]
    /// Balanced memory layouts: modules per CPU.
    public var dimmsPerCPU: [Int]

    public static let fileName = "Host Catalog.json"
    static let sockets = 2

    /// CPU prices are launch list prices (February 2025); memory is the lowest advertised price for new DDR5-6400 RDIMMs.
    /// The base price is a placeholder: no public source gives one.
    public static let builtIn = HostCatalog(
        name: "Built-in Intel Xeon 6 catalog", asOf: "2026-12-29",
        source: "CPU: launch list prices, February 2025 (Wikipedia, Granite Rapids). Memory: lowest advertised DDR5-6400 RDIMM prices, 29 December 2026 (CoreWave Labs). Base server: an estimate.",
        servers: ["Dell PowerEdge R770", "HPE ProLiant DL380 Gen12", "Cisco UCS C240 M8 or X210c M8", "Lenovo ThinkSystem SR650 V4"],
        basePrice: 10_000,
        cpus: [
            CPU(model: "Xeon 6517P", cores: 16, baseGHz: 3.2, price: 1_195),
            CPU(model: "Xeon 6527P", cores: 24, baseGHz: 3.0, price: 2_872),
            CPU(model: "Xeon 6530P", cores: 32, baseGHz: 2.3, price: 2_234),
            CPU(model: "Xeon 6730P", cores: 32, baseGHz: 2.5, price: 3_726),
            CPU(model: "Xeon 6740P", cores: 48, baseGHz: 2.1, price: 4_650),
            CPU(model: "Xeon 6747P", cores: 48, baseGHz: 2.7, price: 6_497),
            CPU(model: "Xeon 6760P", cores: 64, baseGHz: 2.2, price: 7_803),
            CPU(model: "Xeon 6767P", cores: 64, baseGHz: 2.4, price: 9_595),
            CPU(model: "Xeon 6787P", cores: 86, baseGHz: 2.0, price: 10_400),
        ],
        dimms: [
            DIMM(sizeGiB: 32, price: 1_068), DIMM(sizeGiB: 64, price: 2_120), DIMM(sizeGiB: 96, price: 2_370), DIMM(sizeGiB: 128, price: 3_913),
        ],
        dimmsPerCPU: [8, 16])

    /// Problems that stop the catalog from being used (empty when valid).
    public var problems: [String] {
        var p: [String] = []
        if cpus.isEmpty { p.append("lists no CPUs") }
        if dimms.isEmpty || dimmsPerCPU.isEmpty { p.append("lists no memory") }
        if cpus.contains(where: { $0.cores < 1 || $0.cores > 1024 || $0.price < 0 }) { p.append("a CPU has no cores or a negative price") }
        if dimms.contains(where: { $0.sizeGiB < 1 || $0.price < 0 }) || dimmsPerCPU.contains(where: { $0 < 1 }) { p.append("a memory module has no size or a negative price") }
        if basePrice < 0 { p.append("basePrice is negative") }
        if Self.date(asOf) == nil { p.append("asOf must be a date like 2026-12-29") }
        return p
    }

    static func date(_ s: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        return f.date(from: s)
    }

    public func ageDays(now: Date = Date()) -> Int {
        guard let d = Self.date(asOf) else { return 0 }
        return Int(now.timeIntervalSince(d) / 86_400)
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
        var ramGiB: Double
        var dimmGiB: Double
        var dimmCount: Int
        /// Without the base server.
        var partsPrice: Double

        var cores: Int { cpu.cores * HostCatalog.sockets }
        var cpuLabel: String { "\(HostCatalog.sockets) × \(cpu.model) (\(cpu.cores) cores, \(String(format: "%g", cpu.baseGHz)) GHz)" }
        var ramLabel: String { "\(WorkloadConsolidation.ramLabel(ramGiB)) (\(dimmCount) × \(SFmt.num(dimmGiB)) GB)" }
        func licensed(_ coreMin: Double) -> Double { Double(HostCatalog.sockets) * max(coreMin, Double(cpu.cores)) }
    }

    /// The cheapest build of each core count and memory size, up to `maxRAM`. `cores` (per CPU, 0 for any) narrows the CPUs.
    func options(maxRAM: Double, cores: Int = 0) -> [Option] {
        var cheapestCPU: [Int: CPU] = [:]
        for c in cpus where cores == 0 || c.cores == cores {
            if let old = cheapestCPU[c.cores], old.price <= c.price { continue }
            cheapestCPU[c.cores] = c
        }
        struct Memory { var size: Double, count: Int, price: Double }
        var cheapestRAM: [Double: Memory] = [:]
        for d in dimms {
            for n in dimmsPerCPU {
                let count = n * Self.sockets
                let total = d.sizeGiB * Double(count), price = d.price * Double(count)
                if let old = cheapestRAM[total], old.price <= price { continue }
                cheapestRAM[total] = Memory(size: d.sizeGiB, count: count, price: price)
            }
        }
        var sizes = cheapestRAM.keys.filter { $0 <= maxRAM }.sorted()
        if sizes.isEmpty, let smallest = cheapestRAM.keys.min() { sizes = [smallest] }
        var out: [Option] = []
        for n in cheapestCPU.keys.sorted() {
            guard let cpu = cheapestCPU[n] else { continue }
            for size in sizes {
                guard let m = cheapestRAM[size] else { continue }
                out.append(Option(cpu: cpu, ramGiB: size, dimmGiB: m.size, dimmCount: m.count, partsPrice: cpu.price * Double(Self.sockets) + m.price))
            }
        }
        return out
    }
}

/// Picks new hosts: the cheapest configuration and count for each cluster, together within a licensed-core budget.
enum HostRefresh {
    struct Choice {
        var option: HostCatalog.Option
        var count: Int
        var licensed: Double
        var hardware: Double
        /// Subscription for the new hosts' cores over the term.
        var subscription: Double
        var total: Double { hardware + subscription }
    }

    /// The fewest hosts of each option that fit, cheapest first; options that need more than `limit` hosts are left out.
    static func choices(_ options: [HostCatalog.Option], base: Double, coreMin: Double, licensePerCore: Double, limit: Int,
                        fits: (HostCatalog.Option, Int) -> Bool) -> [Choice] {
        var out: [Choice] = []
        for o in options where limit > 0 {
            guard let n = (1...limit).first(where: { fits(o, $0) }) else { continue }
            let cores = o.licensed(coreMin) * Double(n)
            out.append(Choice(option: o, count: n, licensed: cores, hardware: (o.partsPrice + base) * Double(n), subscription: cores * licensePerCore))
        }
        return out.sorted { ($0.total, $0.licensed, $0.count) < ($1.total, $1.licensed, $1.count) }
    }

    /// The choice for each cluster with the lowest total cost whose cores fit `budget` together. When nothing fits, the
    /// lowest cost whatever its cores: the fewest cores can mean many small, expensive hosts. `minCores` is the fewest any
    /// mix needs. Every cluster must have at least one choice.
    static func pick(_ clusters: [[Choice]], budget: Double) -> (picks: [Int], withinBudget: Bool, minCores: Double) {
        struct Point { var cores: Double, cost: Double, picks: [Int] }
        var frontier = [Point(cores: 0, cost: 0, picks: [])]
        for choices in clusters {
            var next: [Point] = []
            for p in frontier {
                for (i, c) in choices.enumerated() {
                    next.append(Point(cores: p.cores + c.licensed, cost: p.cost + c.total, picks: p.picks + [i]))
                }
            }
            next.sort { ($0.cores, $0.cost) < ($1.cores, $1.cost) }
            // Keep a point only when it is cheaper than every one with fewer cores.
            frontier = []
            var best = Double.infinity
            for p in next where p.cost < best {
                frontier.append(p)
                best = p.cost
            }
        }
        if let p = frontier.last(where: { $0.cores <= budget }) { return (p.picks, true, frontier[0].cores) }
        return (frontier.last?.picks ?? [], false, frontier.first?.cores ?? 0)
    }
}
