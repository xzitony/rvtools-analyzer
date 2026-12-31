import Foundation

/// Replaces hosts with current servers, four ways: use the licensed cores already owned, keep today's host count, buy the
/// current version of each server, or spend the least that carries the workloads. All four are planned every time, so they
/// can be compared; one of them is shown in detail.
///
/// Clusters stay as they are unless merged here. Getting onto fewer of the existing hosts is `WorkloadConsolidation`.
public struct HardwareRefresh: Solution {
    typealias W = WorkloadConsolidation
    typealias Option = HostCatalog.Option

    /// New servers to plan with; nil for yours or the built-in catalog.
    private let fixedCatalog: HostCatalog?
    public init() { fixedCatalog = nil }
    init(catalog: HostCatalog) { fixedCatalog = catalog }

    public var id: String { "hardware-refresh" }
    public var title: String { "Hardware Refresh" }
    public var symbol: String { "wrench.and.screwdriver" }
    public var summary: String { "Replace today's hosts with current Intel servers: match the VMware cores you own, keep the same number of hosts, or buy the latest version of each server." }

    enum Approach: Int, CaseIterable {
        case licensing, footprint, sameModels, lowestCost
        var name: String { ["Match my licensing", "Match my footprint", "Latest version of my servers", "Lowest cost"][rawValue] }
        var detail: String {
            [
                "Buys as many cores as you're licensed for, without going over",
                "Keeps the number of hosts in each cluster",
                "Replaces each host with its current model, with at least its cores and memory",
                "Buys the least that carries the workloads, within the cores you own when it can",
            ][rawValue]
        }
    }

    public var parameters: [SolutionParameter] {
        let sizes = W.ramSizes
        let intel = CPURetirement.intel, amd = CPURetirement.amd
        return [
            .choice("approach", "Refresh", "Approach", Approach.allCases.map { "\($0.name) — \($0.detail.prefix(1).lowercased())\($0.detail.dropFirst())" },
                    help: "The results compare all four and show this one in detail. Match my licensing gives each cluster its share of the cores you own, more where its workloads need it. Match my footprint picks the cheapest configuration that carries each cluster on today's number of hosts. Latest version keeps each host's cores and memory or more (R740 to R770, DL380 Gen10 to Gen12, C240 M5 to M8). Every approach raises the configuration or the host count where the workloads need it."),
            .number("coreBudget", "Refresh", "Licensed cores you own", 0, min: 0, max: 1_000_000, step: 16, unit: "cores",
                    help: "0 uses the cores of today's hosts in scope, at the minimum per CPU. That can differ from what the contract covers."),
            .toggle("oneModel", "Refresh", "One configuration for every cluster", false,
                    help: "Buys the same server configuration everywhere, which is simpler to order, spare and patch. Doesn't apply to Latest version of my servers."),
            .choice("keepIntel", "Hosts to replace", "Intel hosts", ["Replace every Intel host"] + intel.map { "Keep \($0.name) and newer" }, selected: min(4, intel.count),
                    help: "Hosts of this generation and newer stay in their clusters."),
            .choice("keepAMD", "Hosts to replace", "AMD hosts", ["Replace every AMD host"] + amd.map { "Keep \($0.name) and newer" }, selected: min(4, amd.count),
                    help: "Replacements are Intel, so VMs on replaced AMD hosts must be shut down to move."),
            .hostList("keep", "Hosts to replace", "Keep these hosts", help: "Whatever their CPU."),
            .hostList("replace", "Hosts to replace", "Replace these hosts", help: "Even if their CPU is new enough to keep."),
            .toggle("includeMgmt", "Hosts to replace", "Include management clusters", true, help: "Clusters named mgmt or management."),
            .clusterGroups("merge", "Hosts to replace", "Merge these clusters first", help: "Each group is refreshed as one cluster, sharing its failover hosts. Workload Consolidation shows which merges make sense."),
            .number("newCores", "New servers", "Cores per CPU", 0, min: 0, max: 256, step: 8, unit: "cores",
                    help: "0 tries every CPU in the catalog. Otherwise only CPUs with this many cores: 16, 24, 32, 48, 64 or 86 in the built-in catalog. Doesn't apply to Latest version of my servers."),
            .choice("maxRAM", "New servers", "Most memory a host takes", sizes.map(W.ramLabel), selected: sizes.firstIndex(of: 3072) ?? 0,
                    help: "Doesn't apply to Latest version of my servers, which keeps at least what each host has."),
            .number("coreSpeed", "New servers", "New core speed against today's", 100, min: 50, max: 300, step: 5, unit: "%",
                    help: "100% counts a new core as one of today's, which is cautious for old hosts. Raise it with a benchmark, such as SPECrate per core, to back it up. Only for workloads sized from measured usage."),
            .number("basePrice", "Hardware costs", "Base server", Costs.standard.base, min: 0, max: 200_000, step: 500, unit: "USD",
                    help: "Chassis, NICs, boot drives, power and support, without CPUs, memory or data drives. These three costs are round defaults, not quotes: they rank configurations and give a rough total. Together they put a server with 1.5 to 2 TiB at about $150,000 to $200,000, most of it memory, as in late 2026. Replace them if you have your own."),
            .number("corePrice", "Hardware costs", "CPU, per core", Costs.standard.core, min: 0, max: 2_000, step: 5, unit: "USD"),
            .number("ramPrice", "Hardware costs", "Memory, per GiB", Costs.standard.ram, min: 0, max: 500, step: 1, unit: "USD"),
            .number("growth", "Capacity", "Headroom", 0, min: 0, max: 200, step: 5, unit: "%",
                    help: "Extra CPU and memory for growth, added to what the workloads use."),
            .choice("basis", "Capacity", "Size workloads from", [
                "Measured host usage (vHost CPU and memory %)",
                "Configured vCPU and memory of the selected powered-on VMs",
            ], help: "Measured usage is each cluster's CPU and memory use, scaled to the selected VMs' share of it."),
            .number("ratio", "Capacity", "vCPU per core", 4, min: 0.5, max: 20, step: 0.5, unit: ": 1",
                    help: "Sizes CPU when sizing from configured vCPU. Either way, clusters above it are flagged."),
            .number("memRatio", "Capacity", "Configured memory per physical memory", 100, min: 50, max: 300, step: 5, unit: "%", help: "Only for configured sizes: 100% means no memory overcommit."),
            .number("spare", "Capacity", "Host failures to tolerate", 1, min: 0, max: 3, help: "Hosts held back in every cluster for failures and maintenance."),
            .number("maxLoad", "Capacity", "Max CPU / memory load with those hosts down", 80, min: 50, max: 100, unit: "%"),
            .number("minHosts", "Capacity", "Minimum hosts per cluster", 2, min: 1, max: 16, help: "vSAN clusters keep at least 3."),
            .number("maxHosts", "Capacity", "Most hosts per cluster", 64, min: 2, max: 96),
            .number("coreMin", "Licensing", "Licensed cores minimum per CPU", 16, min: 1, max: 64, help: "VMware licenses cores with a per-CPU minimum. Verify current terms."),
            .number("licCost", "Licensing", "Subscription price per core per year", 0, min: 0, max: 5000, step: 5, unit: "USD",
                    help: "The customer's VCF or VVF price per core. With it, configurations are chosen on hardware plus licensing; 0 weighs hardware only."),
            .number("licYears", "Licensing", "Term", 3, min: 1, max: 10, unit: "years"),
        ]
    }

    public func defaultSelection(_ inventory: Inventory) -> Set<String> { Set(inventory.workloadVMs.map(\.id)) }

    // MARK: - Model

    /// A cluster to refresh, or several merged ones.
    struct Target {
        var id: String
        var name: String
        var members: [Cluster]
        var demand: W.Demand
        var vms: [VM]
        var vsan: Bool
        var kept: [W.WHost]
        var replaced: [W.WHost]
        var today: [W.WHost] { kept + replaced }
    }

    struct Purchase {
        var option: Option
        var count: Int
        var server: String
    }

    /// One approach: what to buy for each target, in order.
    struct Plan {
        var buys: [[Purchase]]
        /// The fewest licensed cores the workloads need in all, when that's more than the cores owned.
        var coresNeeded: Double?
    }

    /// An option bought `count` times for one target.
    struct Choice {
        var option: Option
        var count: Int
        var licensed: Double
        var cost: Double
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
                    next.append(Point(cores: p.cores + c.licensed, cost: p.cost + c.cost, picks: p.picks + [i]))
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

    /// Splits `total` cores in proportion to `weights`, giving every cluster at least its `floors`. Needs total >= the floors' sum.
    static func shares(of total: Double, weights: [Double], floors: [Double]) -> [Double] {
        var out = floors
        var open = Set(weights.indices)
        var left = total
        while !open.isEmpty {
            let sum = open.reduce(0.0) { $0 + weights[$1] }
            func share(_ i: Int) -> Double { sum > 0 ? left * weights[i] / sum : left / Double(open.count) }
            let low = open.filter { share($0) < floors[$0] }
            if low.isEmpty {
                for i in open { out[i] = share(i) }
                break
            }
            for i in low { left -= floors[i] }
            open.subtract(low)
        }
        return out
    }

    /// What a server costs, in USD: a base, plus CPU per core and memory per GiB.
    struct Costs: Equatable {
        var base: Double, core: Double, ram: Double
        /// Round figures to rank configurations by, not quotes. They put a two-socket server with 1.5 to 2 TiB at roughly
        /// $150,000 to $200,000, as seen in late 2026, when memory makes up most of the cost.
        static let standard = Costs(base: 15_000, core: 150, ram: 80)
        func server(_ o: Option) -> Double { base + core * Double(o.cores) + ram * o.ramGiB }
    }

    /// The assumptions the planner needs.
    struct Sizer {
        var catalog: HostCatalog
        var options: [Option]
        var costs: Costs
        var coreMin: Double
        /// Subscription for one core over the term.
        var licensePerCore: Double
        var speed: Double
        var spare: Int
        var maxLoad: Double
        var minHosts: Int
        var maxHosts: Int
        /// Cores owned, less those of hosts that stay.
        var coresForNew: Double

        func host(_ o: Option) -> W.WHost {
            W.WHost(id: "", name: o.cpu.model, origin: "", originName: "", cluster: "", cores: Double(o.cores), threads: o.cores * 2, sockets: o.sockets,
                    coresPerSocket: o.cpu.cores, speed: speed, reportedGiB: o.ramGiB, ramGiB: o.ramGiB, gen: CPUBaseline.newest, evcCurrent: "", esx: "")
        }
        func hosts(_ t: Target, _ buys: [Purchase]) -> [W.WHost] {
            t.kept + buys.flatMap { b in Array(repeating: host(b.option), count: b.count) }
        }
        func minimum(_ t: Target) -> Int { max(minHosts, t.vsan ? 3 : 1) }
        func load(_ t: Target, _ buys: [Purchase]) -> W.Load { W.load(hosts(t, buys), t.demand, spare: spare) }
        func fits(_ t: Target, _ buys: [Purchase]) -> Bool {
            let hs = hosts(t, buys)
            return hs.count >= minimum(t) && W.load(hs, t.demand, spare: spare).worst <= maxLoad + 1e-9
        }
        func licensed(_ b: Purchase) -> Double { b.option.licensed(coreMin) * Double(b.count) }
        func hardware(_ b: Purchase) -> Double { costs.server(b.option) * Double(b.count) }
        func choice(_ o: Option, _ n: Int) -> Choice {
            let b = Purchase(option: o, count: n, server: "")
            return Choice(option: o, count: n, licensed: licensed(b), cost: hardware(b) + licensed(b) * licensePerCore)
        }
        /// Options that hold the cluster's largest VM (all of them when none does).
        func roomy(_ t: Target, _ from: [Option]) -> [Option] {
            let cpu = t.vms.map(\.cpus).max() ?? 0, ram = (t.vms.map(\.memoryMiB).max() ?? 0) / 1024
            let big = from.filter { $0.cores * 2 >= cpu && $0.ramGiB >= ram }
            return big.isEmpty ? from : big
        }
        /// The fewest hosts of each option that carry the cluster, cheapest first.
        func choices(_ t: Target, _ from: [Option], limit: Int? = nil) -> [Choice] {
            let limit = limit ?? max(1, maxHosts - t.kept.count)
            let found = roomy(t, from).compactMap { o in
                (1...limit).first { fits(t, [Purchase(option: o, count: $0, server: "")]) }.map { choice(o, $0) }
            }.sorted { ($0.cost, $0.licensed, $0.count) < ($1.cost, $1.licensed, $1.count) }
            return found.isEmpty && limit < 256 ? choices(t, from, limit: 256) : found
        }
    }

    // MARK: - Approaches

    /// The model bought for a cluster: what most of its replaced hosts become.
    static func server(_ t: Target, _ successors: [String: ServerSuccessor]) -> String {
        let counts = Dictionary(grouping: t.replaced) { successors[$0.id]?.server ?? ServerSuccessor.generic }.mapValues(\.count)
        return counts.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key ?? ServerSuccessor.generic
    }

    static func plan(_ approach: Approach, _ targets: [Target], _ z: Sizer, options: [Option], successors: [String: ServerSuccessor]) -> Plan {
        var buys = [[Purchase]](repeating: [], count: targets.count)
        // Clusters with nothing to replace are left alone.
        let active = targets.indices.filter { !targets[$0].replaced.isEmpty }
        func set(_ i: Int, _ c: Choice) { buys[i] = [Purchase(option: c.option, count: c.count, server: server(targets[i], successors))] }

        switch approach {
        case .sameModels:
            for i in active { buys[i] = sameModels(targets[i], z, successors) }
            return Plan(buys: buys)
        case .footprint:
            for i in active {
                let t = targets[i], n = t.replaced.count
                let same = z.roomy(t, options).map { z.choice($0, n) }.filter { z.fits(t, [Purchase(option: $0.option, count: n, server: "")]) }
                if let c = same.min(by: { ($0.cost, $0.licensed) < ($1.cost, $1.licensed) }) {
                    set(i, c)
                } else if let c = z.choices(t, options).min(by: { ($0.count, $0.cost) < ($1.count, $1.cost) }) {
                    set(i, c)
                }
            }
            return Plan(buys: buys)
        case .licensing, .lowestCost:
            let found = active.map { ($0, z.choices(targets[$0], options)) }.filter { !$0.1.isEmpty }
            guard !found.isEmpty else { return Plan(buys: buys) }
            let best = pick(found.map(\.1), budget: z.coresForNew)
            for (k, f) in found.enumerated() { set(f.0, f.1[best.picks[k]]) }
            if approach == .lowestCost || !best.withinBudget {
                return Plan(buys: buys, coresNeeded: best.withinBudget ? nil : best.minCores)
            }
            // Fill the cores from two starting points and keep the cheaper: the lowest-cost plan, and the fewest cores each
            // cluster needs. The first avoids many small hosts, the second leaves more cores to share out.
            let fewest = found.map { f in f.1.indices.min { (f.1[$0].licensed, f.1[$0].cost) < (f.1[$1].licensed, f.1[$1].cost) } ?? 0 }
            let filled = [best.picks, fewest].map { start in
                fill(found.enumerated().map { k, f in (targets[f.0], f.1, f.1[start[k]]) }, z, options)
            }
            func sum(_ cs: [Choice], _ value: (Choice) -> Double) -> Double { cs.reduce(0.0) { $0 + value($1) } }
            let most = filled.map { sum($0, \.licensed) }.max() ?? 0
            let close = filled.filter { sum($0, \.licensed) >= most * 0.95 }
            guard let chosen = close.min(by: { sum($0, \.cost) - sum($0, \.licensed) * z.licensePerCore < sum($1, \.cost) - sum($1, \.licensed) * z.licensePerCore }) else { return Plan(buys: buys) }
            for (k, f) in found.enumerated() { set(f.0, chosen[k]) }
            return Plan(buys: buys)
        }
    }

    /// Grows each cluster from its starting choice to its share of the cores, by the licensed cores of the hosts it
    /// replaces, or keeps the start when that's more. What a cluster can't use of its share, because hosts come in whole
    /// sizes, goes to the next, largest last. The starts must fit the cores together.
    static func fill(_ clusters: [(target: Target, choices: [Choice], start: Choice)], _ z: Sizer, _ options: [Option]) -> [Choice] {
        var out = clusters.map(\.start)
        let floors = out.map(\.licensed)
        let weights = clusters.map { c in c.target.replaced.reduce(0.0) { $0 + $1.licensed(z.coreMin) } }
        let share = shares(of: z.coresForNew, weights: weights, floors: floors)
        var left = z.coresForNew - floors.reduce(0, +)
        func hardware(_ c: Choice) -> Double { c.cost - c.licensed * z.licensePerCore }
        func grow(_ k: Int, upTo cores: Double) {
            let t = clusters[k].target, limit = max(1, z.maxHosts - t.kept.count)
            var fitting = clusters[k].choices.filter { $0.licensed <= cores + 1e-6 }
            for o in z.roomy(t, options) {
                let n = min(limit, Int((cores + 1e-6) / o.licensed(z.coreMin)))
                if n > 0, z.fits(t, [Purchase(option: o, count: n, server: "")]) { fitting.append(z.choice(o, n)) }
            }
            // Within 5% of the most cores that fit, the cheapest hardware.
            guard let most = fitting.map(\.licensed).max() else { return }
            let close = fitting.filter { $0.licensed >= most - 0.05 * cores }
            guard let best = close.min(by: { (hardware($0), -$0.licensed) < (hardware($1), -$1.licensed) }) else { return }
            left += out[k].licensed - best.licensed
            out[k] = best
        }
        var carry = 0.0
        for k in clusters.indices.sorted(by: { share[$0] < share[$1] }) {
            grow(k, upTo: share[k] + carry)
            carry += share[k] - out[k].licensed
        }
        // Leftover cores go where CPU is busiest.
        let loads = clusters.indices.map { k in z.load(clusters[k].target, [Purchase(option: out[k].option, count: out[k].count, server: "")]).cpu }
        for k in clusters.indices.sorted(by: { loads[$0] > loads[$1] }) where left >= 1 {
            grow(k, upTo: out[k].licensed + left)
        }
        return out
    }

    /// Each host's current model, one for one, with at least its cores and memory: more where the cluster needs it.
    static func sameModels(_ t: Target, _ z: Sizer, _ successors: [String: ServerSuccessor]) -> [Purchase] {
        struct Kind: Hashable { var server: String, sockets: Int, cores: Int, ram: Double }
        let kinds = Dictionary(grouping: t.replaced) { h in
            Kind(server: successors[h.id]?.server ?? ServerSuccessor.generic, sockets: min(2, max(1, h.sockets)), cores: Int(h.cores), ram: h.nominalGiB)
        }.sorted { ($1.value.count, $0.key.server, $0.key.cores, $0.key.ram) < ($0.value.count, $1.key.server, $1.key.cores, $1.key.ram) }
        let all = [1, 2].map { z.catalog.options(maxRAM: .infinity, sockets: $0) }
        /// The smallest build with these cores and memory, and how many replace one host (more than one only past the largest CPU).
        func build(_ k: Kind, cpu: Double, mem: Double) -> Purchase? {
            let cores = Double(k.cores) * cpu, ram = k.ram * mem
            for sockets in k.sockets...2 {
                let ops = all[sockets - 1]
                let ok = ops.filter { Double($0.cores) >= cores && $0.ramGiB >= ram }
                if let o = ok.min(by: { ($0.cores, $0.ramGiB) < ($1.cores, $1.ramGiB) }) { return Purchase(option: o, count: 1, server: k.server) }
            }
            guard let most = all[1].map(\.cores).max(), let mostRAM = all[1].map(\.ramGiB).max() else { return nil }
            let n = max(1, Int(max(cores / Double(most), ram / mostRAM).rounded(.up)))
            let ok = all[1].filter { Double($0.cores * n) >= cores && $0.ramGiB * Double(n) >= ram }
            return ok.min { ($0.cores, $0.ramGiB) < ($1.cores, $1.ramGiB) }.map { Purchase(option: $0, count: n, server: k.server) }
        }
        func buy(cpu: Double, mem: Double) -> [Purchase] {
            kinds.compactMap { k, hs in build(k, cpu: cpu, mem: mem).map { Purchase(option: $0.option, count: $0.count * hs.count, server: $0.server) } }
        }
        var cpu = 1.0, mem = 1.0
        var best = buy(cpu: cpu, mem: mem)
        while !z.fits(t, best) && cpu < 4 && mem < 4 {
            let l = z.load(t, best)
            guard l.worst.isFinite, l.worst > z.maxLoad else { break }
            if l.cpu > z.maxLoad { cpu *= 1.1 }
            if l.mem > z.maxLoad { mem *= 1.1 }
            best = buy(cpu: cpu, mem: mem)
        }
        // Identical builds on one line.
        var lines: [Purchase] = []
        for b in best {
            if let i = lines.firstIndex(where: { $0.option == b.option && $0.server == b.server }) { lines[i].count += b.count } else { lines.append(b) }
        }
        return lines
    }

    /// The figures an approach is compared on.
    struct Totals {
        var newHosts = 0, hosts = 0, short = 0
        var licensed = 0.0, hardware = 0.0, subscription = 0.0
        var cpu = 0.0, mem = 0.0, vcpuPerCore = 0.0
    }

    static func totals(_ plan: Plan, _ targets: [Target], _ z: Sizer) -> Totals {
        var x = Totals()
        for (t, buys) in zip(targets, plan.buys) {
            let hs = z.hosts(t, buys), l = z.load(t, buys)
            x.hosts += hs.count
            x.newHosts += buys.reduce(0) { $0 + $1.count }
            x.licensed += hs.reduce(0.0) { $0 + $1.licensed(z.coreMin) }
            x.hardware += buys.reduce(0.0) { $0 + z.hardware($1) }
            x.subscription += buys.reduce(0.0) { $0 + z.licensed($1) } * z.licensePerCore
            x.cpu = max(x.cpu, l.cpu)
            x.mem = max(x.mem, l.mem)
            let cores = hs.reduce(0.0) { $0 + $1.cores }
            if cores > 0 { x.vcpuPerCore = max(x.vcpuPerCore, Double(vcpu(t)) / cores) }
            if !z.fits(t, buys) { x.short += 1 }
        }
        return x
    }

    static func vcpu(_ t: Target) -> Int { t.vms.filter(\.isRunning).reduce(0) { $0 + $1.cpus } }

    /// The approach with one option everywhere: every cluster carried, then cores within what's owned, then (to match
    /// licensing) the most cores within 5%, then the lowest cost.
    static func oneModelPlan(_ approach: Approach, _ targets: [Target], _ z: Sizer, successors: [String: ServerSuccessor]) -> Plan? {
        struct Entry { var plan: Plan, totals: Totals, over: Bool }
        var entries: [Entry] = []
        for o in z.options {
            let p = plan(approach, targets, z, options: [o], successors: successors)
            let x = totals(p, targets, z)
            entries.append(Entry(plan: p, totals: x, over: x.licensed > z.coresForNew + targets.reduce(0.0) { $0 + $1.kept.reduce(0.0) { $0 + $1.licensed(z.coreMin) } } + 1e-6))
        }
        guard let fewest = entries.map(\.totals.short).min() else { return nil }
        entries = entries.filter { $0.totals.short == fewest }
        // The same number of hosts comes before the cores.
        if approach == .footprint, let hosts = entries.map(\.totals.newHosts).min() { entries = entries.filter { $0.totals.newHosts == hosts } }
        if entries.contains(where: { !$0.over }) { entries = entries.filter { !$0.over } }
        if approach == .licensing, let most = entries.map(\.totals.licensed).max(), entries.contains(where: { !$0.over }) {
            entries = entries.filter { $0.totals.licensed >= most * 0.95 }
        }
        return entries.min { $0.totals.hardware + $0.totals.subscription < $1.totals.hardware + $1.totals.subscription }?.plan
    }

    // MARK: - Run

    public func run(vms: [VM], inventory inv: Inventory, params p: Params) -> SolutionResult {
        evaluate(vms: vms, inventory: inv, params: p).result
    }

    func evaluate(vms: [VM], inventory inv: Inventory, params p: Params) -> (result: SolutionResult, totals: [Approach: Totals]) {
        let loaded: (catalog: HostCatalog, problem: String?) = fixedCatalog.map { ($0, nil) } ?? HostCatalog.current()
        let catalog = loaded.catalog
        let approach = Approach(rawValue: p.choice("approach")) ?? .licensing
        let measured = p.choice("basis") == 0
        let ratio = max(p.num("ratio"), 0.1), growth = 1 + max(p.num("growth"), 0) / 100
        let coreMin = max(p.num("coreMin"), 1)
        let licCost = max(p.num("licCost"), 0), licYears = max(p.num("licYears"), 1)
        let spare = max(Int(p.num("spare")), 0)
        let maxLoad = max(p.num("maxLoad"), 1) / 100
        let maxRAM = W.ramSizes[min(max(p.choice("maxRAM"), 0), W.ramSizes.count - 1)]
        let downText = spare == 0 ? "with no hosts down" : "with \(spare) host\(spare == 1 ? "" : "s") down"
        func s(_ n: Int) -> String { n == 1 ? "" : "s" }

        func resolve(_ ref: String) -> Cluster? {
            inv.clusters.first { $0.id == ref } ?? inv.clusters.first { $0.name.lowercased() == ref.lowercased() && !$0.isStandalone }
        }

        // Scope: clusters with hosts behind the selected VMs, and clusters that run nothing.
        let hostsByCluster = Dictionary(grouping: inv.hosts.filter { !$0.isVirtual }, by: \.clusterKey)
        let vmsByCluster = Dictionary(grouping: vms, by: \.clusterKey)
        let populated = Set(inv.vms.filter(\.isVM).map(\.clusterKey))
        let scope = inv.clusters.filter { c in
            !c.isStandalone && !(hostsByCluster[c.id] ?? []).isEmpty && (p.flag("includeMgmt") || W.role(c.name) != .management)
                && (vmsByCluster[c.id] != nil || !populated.contains(c.id))
        }.sorted { ($0.vcenter.lowercased(), $0.datacenter.lowercased(), $0.name.lowercased()) < ($1.vcenter.lowercased(), $1.datacenter.lowercased(), $1.name.lowercased()) }
        let standalone = inv.hosts.filter { h in !h.isVirtual && !h.inferred && !inv.clusters.contains { $0.id == h.clusterKey && !$0.isStandalone } }
        guard !scope.isEmpty else {
            return (SolutionResult(headline: "No clusters with hosts in scope", sections: [
                .notes("Nothing to plan", ["Select VMs that run in a cluster on the Select VMs step. Standalone hosts aren't planned."]),
            ]), [:])
        }

        // Which hosts go, and what each becomes.
        let keepIDs = Set(p.names("keep").compactMap { HostSpecs.resolve($0, in: inv)?.id })
        let replaceIDs = Set(p.names("replace").compactMap { HostSpecs.resolve($0, in: inv)?.id })
        let keepIntel = p.choice("keepIntel"), keepAMD = p.choice("keepAMD")
        func stays(_ id: String, _ g: CPUBaseline) -> Bool {
            if keepIDs.contains(id) { return true }
            if replaceIDs.contains(id) { return false }
            let choice = g.vendor == "AMD" ? keepAMD : keepIntel
            guard choice > 0, CPURetirement.tier(g) != nil else { return false }
            return !CPURetirement.isRetired(g, choice: choice)
        }
        var successors: [String: ServerSuccessor] = [:]
        var models: [String: String] = [:]
        var unknownHosts: [Host] = []
        var hostsOf: [String: [W.WHost]] = [:]
        for c in scope {
            for h in (hostsByCluster[c.id] ?? []).sorted(by: { $0.name < $1.name }) {
                guard !h.inferred, h.cores > 0, h.memoryMiB > 0 else { unknownHosts.append(h); continue }
                successors[h.id] = ServerSuccessor.of(vendor: h.vendor, model: h.model)
                models[h.id] = h.model.isEmpty ? "Unknown model" : h.model.trimmingCharacters(in: .whitespaces)
                hostsOf[c.id, default: []].append(
                    W.WHost(id: h.id, name: h.name, origin: c.id, originName: c.name, cluster: c.id, cores: Double(h.cores), threads: h.threads, sockets: h.sockets,
                            coresPerSocket: h.coresPerSocket, reportedGiB: h.memoryMiB / 1024, ramGiB: h.memoryMiB / 1024, gen: CPUBaseline.of(h),
                            evcCurrent: h.evcCurrent, esx: h.esxShort, maintenance: h.maintenance))
            }
        }

        // Clusters, merged where asked.
        let (demands, basisFallback) = W.demand(of: scope, vms: vms, inventory: inv, measured: measured, ratio: ratio, memRatio: max(p.num("memRatio"), 1) / 100, growth: growth)
        let scopeIDs = Set(scope.map(\.id))
        var groups: [[Cluster]] = [], grouped = Set<String>()
        for e in p.names("merge") {
            var members: [Cluster] = []
            for ref in PlanEntry.parts(e) {
                guard let c = resolve(ref), scopeIDs.contains(c.id), grouped.insert(c.id).inserted else { continue }
                members.append(c)
            }
            if members.count > 1 { groups.append(members) } else { members.forEach { grouped.remove($0.id) } }
        }
        groups += scope.filter { !grouped.contains($0.id) }.map { [$0] }
        let targets: [Target] = groups.map { cs in
            let ids = cs.map(\.id)
            let hs = ids.flatMap { hostsOf[$0] ?? [] }
            return Target(id: ids.joined(separator: ","), name: cs.map(\.name).joined(separator: " + "), members: cs,
                          demand: cs.reduce(W.Demand()) { $0 + (demands[$1.id] ?? W.Demand()) }, vms: ids.flatMap { vmsByCluster[$0] ?? [] },
                          vsan: inv.datastores.contains { $0.type.lowercased() == "vsan" && $0.clusterKeys.contains(where: ids.contains) },
                          kept: hs.filter { stays($0.id, $0.gen) }, replaced: hs.filter { !stays($0.id, $0.gen) })
        }.sorted { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) }
        let today = targets.flatMap(\.today), replaced = targets.flatMap(\.replaced), kept = targets.flatMap(\.kept)
        guard !replaced.isEmpty else {
            return (SolutionResult(headline: "No hosts to replace: all \(today.count) are new enough to keep", sections: [
                .notes("Nothing to replace", ["Change Intel hosts or AMD hosts under Hosts to replace, or name hosts under Replace these hosts."]),
            ]), [:])
        }

        let coresToday = today.reduce(0.0) { $0 + $1.licensed(coreMin) }
        let owned = p.num("coreBudget") > 0 ? p.num("coreBudget") : coresToday
        let ownedText = p.num("coreBudget") > 0 ? "you own" : "today's hosts have"
        let costs = Costs(base: max(p.num("basePrice"), 0), core: max(p.num("corePrice"), 0), ram: max(p.num("ramPrice"), 0))
        let costNote = costs == .standard ? "at default costs, not a quote" : "at your costs"
        let all = catalog.options(maxRAM: maxRAM), narrowed = catalog.options(maxRAM: maxRAM, cores: Int(p.num("newCores")))
        let sizer = Sizer(catalog: catalog, options: narrowed.isEmpty ? all : narrowed, costs: costs,
                          coreMin: coreMin, licensePerCore: licCost * licYears, speed: measured ? max(p.num("coreSpeed"), 1) / 100 : 1, spare: spare, maxLoad: maxLoad,
                          minHosts: max(Int(p.num("minHosts")), 1), maxHosts: max(Int(p.num("maxHosts")), 2),
                          coresForNew: owned - kept.reduce(0.0) { $0 + $1.licensed(coreMin) })

        // Every approach, to compare.
        var plans: [Approach: Plan] = [:], sums: [Approach: Totals] = [:]
        for a in Approach.allCases {
            var x = HardwareRefresh.plan(a, targets, sizer, options: sizer.options, successors: successors)
            if p.flag("oneModel"), a != .sameModels, let one = HardwareRefresh.oneModelPlan(a, targets, sizer, successors: successors) { x = one }
            plans[a] = x
            sums[a] = HardwareRefresh.totals(x, targets, sizer)
        }
        guard let plan = plans[approach], let sum = sums[approach] else { return (SolutionResult(headline: "", sections: []), [:]) }

        // MARK: Results

        func cref(_ t: Target) -> AffectedObject {
            AffectedObject(kind: t.members.count > 1 ? .other : .cluster, id: t.members[0].id, name: t.name)
        }
        func href(_ h: W.WHost, _ detail: String) -> AffectedObject { AffectedObject(kind: .host, id: h.id, name: h.name, detail: detail) }
        func use(_ a: Approach) -> SolutionAction {
            SolutionAction("Show this plan", symbol: "arrow.right.circle", help: "Sets Approach to \(a.name).", set: ["approach": .choice(a.rawValue)])
        }
        func difference(_ licensed: Double) -> String {
            let d = Int((licensed - owned).rounded())
            return d == 0 ? "all used" : (d > 0 ? "\(Fmt.int(d)) over" : "\(Fmt.int(-d)) unused")
        }

        var compareRows: [[String]] = [], compareActions: [[SolutionAction]] = []
        for a in Approach.allCases {
            guard let x = sums[a] else { continue }
            compareRows.append([a.name, "\(today.count) → \(x.hosts)", Fmt.int(Int(x.licensed)), difference(x.licensed), W.pct(x.cpu), W.pct(x.mem),
                                Fmt.ratio(x.vcpuPerCore), SFmt.usd(x.hardware), licCost > 0 ? SFmt.usd(x.hardware + x.subscription) : "—",
                                x.short > 0 ? "\(x.short) cluster\(s(x.short)) short" : (x.licensed > owned + 0.5 ? "Needs more licenses" : "Fits")])
            compareActions.append(a == approach ? [] : [use(a)])
        }

        var buyRows: [[String]] = [], buyRefs: [AffectedObject?] = []
        var clusterRows: [[String]] = [], clusterRefs: [AffectedObject?] = []
        var v = CheckBuilder()
        let vmsByHost = Dictionary(grouping: inv.vms.filter { $0.isVM && $0.isRunning }, by: \.hostKey).mapValues(\.count)
        let modern = CPUBaseline.newest
        for (t, buys) in zip(targets, plan.buys) {
            for b in buys {
                buyRows.append([t.name, Fmt.int(b.count), b.server, b.option.cpuLabel, b.option.ramLabel, Fmt.int(Int(sizer.licensed(b))), SFmt.usd(sizer.hardware(b) / Double(b.count)), SFmt.usd(sizer.hardware(b))])
                buyRefs.append(cref(t))
            }
            let hs = sizer.hosts(t, buys), l = sizer.load(t, buys), before = W.load(t.today, t.demand, spare: spare)
            let cores = hs.reduce(0.0) { $0 + $1.cores }, coresBefore = t.today.reduce(0.0) { $0 + $1.cores }
            let vcpu = Double(HardwareRefresh.vcpu(t))
            func lic(_ x: [W.WHost]) -> String { Fmt.int(Int(x.reduce(0.0) { $0 + $1.licensed(coreMin) })) }
            func ram(_ x: [W.WHost]) -> String { Fmt.memory(mib: x.reduce(0.0) { $0 + $1.ramGiB } * 1024) }
            clusterRows.append([t.name, "\(t.today.count) → \(hs.count)" + (t.kept.isEmpty ? "" : " (\(t.kept.count) kept)"), "\(W.familyMix(t.today)) → \(W.familyMix(hs))",
                                "\(lic(t.today)) → \(lic(hs))", "\(ram(t.today)) → \(ram(hs))", "\(W.pct(before.cpu)) → \(W.pct(l.cpu))", "\(W.pct(before.mem)) → \(W.pct(l.mem))",
                                "\(coresBefore > 0 ? Fmt.ratio(vcpu / coresBefore) : "—") → \(cores > 0 ? Fmt.ratio(vcpu / cores) : "—")"])
            clusterRefs.append(cref(t))

            let key = t.id
            if !sizer.fits(t, buys) {
                let few = hs.count < sizer.minimum(t)
                v.add("short-\(key)", "Capacity", "\(t.name) is short", .blocker,
                      few || !l.worst.isFinite ? "It would have \(hs.count) host\(s(hs.count)) and needs at least \(max(sizer.minimum(t), spare + 1))" + (t.vsan && sizer.minimum(t) == 3 ? ", the vSAN minimum." : ".")
                          : "\(W.pct(l.cpu)) CPU and \(W.pct(l.mem)) memory \(downText), above \(W.pct(maxLoad)).",
                      remediation: t.replaced.isEmpty ? "None of its hosts are replaced. Choose some under Replace these hosts, or add hosts."
                          : (approach == .sameModels ? "Replacing its servers one for one isn't enough. Try Match my licensing." : "Allow more memory per host or a higher load."),
                      affected: [cref(t)], actions: approach == .sameModels && !t.replaced.isEmpty ? [use(.licensing)] : [])
            }
            if approach == .footprint || approach == .sameModels, hs.count > t.today.count {
                v.add("more-\(key)", "Capacity", "\(t.name) needs \(hs.count - t.today.count) more host\(s(hs.count - t.today.count)) than today", .warning,
                      "\(t.today.count) host\(s(t.today.count)) can't carry it \(downText) with any server in the catalog, or it's under its minimum of \(sizer.minimum(t)).", affected: [cref(t)])
            }
            if hs.count > sizer.maxHosts {
                v.add("max-\(key)", "Capacity", "\(t.name) needs \(hs.count) hosts", .blocker, "More than \(sizer.maxHosts) hosts per cluster.", remediation: "Allow larger hosts, or split the cluster.", affected: [cref(t)])
            }
            if cores > 0 && vcpu / cores > ratio {
                v.add("ratio-\(key)", "Capacity", "\(t.name) at \(Fmt.ratio(vcpu / cores)) vCPU per core", .warning,
                      "Above the \(Fmt.ratio(ratio)) set under Capacity" + (coresBefore > 0 ? "; it runs at \(Fmt.ratio(vcpu / coresBefore)) today" : "") + ". Watch CPU ready time.",
                      remediation: "Size workloads from configured vCPU to hold every cluster to the ratio.", affected: [cref(t)])
            }
            let threads = hs.map(\.threads).min() ?? 0, smallest = hs.map(\.ramGiB).min() ?? 0
            let big = t.vms.filter { $0.cpus > threads || $0.memoryMiB / 1024 > smallest }
            if !big.isEmpty && !hs.isEmpty {
                v.list("bigvm-\(key)", "Capacity", "VMs larger than \(t.name)'s smallest host", .warning, noun: "VMs",
                       affected: big.map { $0.ref("\($0.cpus) vCPU, \(Fmt.memory(mib: $0.memoryMiB))") }, ready: "", remediation: "The smallest host has \(threads) threads and \(W.ramLabel(smallest)).")
            }
            if !buys.isEmpty {
                let amd = t.replaced.filter { $0.gen.vendor == "AMD" }.reduce(0) { $0 + (vmsByHost[$1.id] ?? 0) }
                if amd > 0 {
                    v.add("amd-\(key)", "CPU", "\(t.name) moves from AMD to Intel", .warning, "vMotion can't move a running VM between CPU vendors.",
                          remediation: "Plan downtime to shut down and restart \(Fmt.int(amd)) running VM\(s(amd)).", affected: [cref(t)])
                }
                if t.kept.contains(where: { $0.gen.vendor == "AMD" }) {
                    v.add("vendor-\(key)", "CPU", "\(t.name) would mix Intel and AMD", .blocker, "It keeps AMD hosts and gets Intel ones; vMotion doesn't work between them.",
                          remediation: "Replace all its hosts, or none.", affected: [cref(t)])
                } else if let oldest = t.kept.filter({ $0.gen.vendor == "Intel" && $0.gen.rank < modern.rank }).min(by: { $0.gen.rank < $1.gen.rank }) {
                    v.add("evc-\(key)", "CPU", "Set EVC to \(oldest.gen.evc) on \(t.name)", .info, "It keeps \(oldest.gen.name) hosts next to \(modern.name) ones.",
                          remediation: "EVC at the oldest generation keeps vMotion working between them.", affected: [cref(t)])
                }
                if t.vsan {
                    v.add("vsan-\(key)", "Storage", "\(t.name)'s new hosts need vSAN drives", .warning, "Its storage is vSAN, but new hosts are sized without data drives.",
                          remediation: "Size the drives separately and check every part against the vSAN compatibility guide.", affected: [cref(t)])
                }
            }
            if t.members.count > 1 {
                let ids = t.members.map(\.id)
                if Set(t.members.map { $0.vcenter.lowercased() + "|" + $0.datacenter.lowercased() }).count > 1 {
                    v.add("site-\(key)", "Merge", "\(t.name) spans datacenters or vCenters", .warning, "A cluster lives in one datacenter of one vCenter.", remediation: "Confirm the sites are really one location.", affected: [cref(t)])
                }
                if ids.allSatisfy({ id in inv.datastores.contains { $0.clusterKeys.contains(id) } }),
                   !inv.datastores.contains(where: { d in !d.isLocal && ids.allSatisfy { d.clusterKeys.contains($0) } }) {
                    v.add("storage-\(key)", "Merge", "No datastore shared by every cluster in \(t.name)", .warning, "Each cluster sees its own storage today.",
                          remediation: "Present the datastores to all the new hosts, or Storage vMotion the VMs first.", affected: [cref(t)])
                }
            }
        }

        // Licensing.
        if sum.licensed > owned + 0.5 {
            v.add("cores-over", "Licensing", "\(Fmt.int(Int((sum.licensed - owned).rounded(.up)))) licensed cores to buy", .warning,
                  "The plan needs \(Fmt.int(Int(sum.licensed))) and \(ownedText) \(Fmt.int(Int(owned)))."
                    + (plan.coresNeeded.map { " The workloads need at least \(Fmt.int(Int($0 + kept.reduce(0.0) { $0 + $1.licensed(coreMin) }))) on any mix of these servers, so the lowest-cost one is shown." } ?? ""),
                  remediation: "Merge clusters, lower the headroom, or buy the extra cores.", actions: approach == .licensing || approach == .lowestCost ? [] : [use(.licensing)])
        } else if approach == .licensing {
            v.add("cores-match", "Licensing", "\(Fmt.int(Int(sum.licensed))) of \(Fmt.int(Int(owned))) licensed cores used", .ready,
                  "\(W.pct(sum.licensed / max(owned, 1))) of the cores \(ownedText)" + (owned - sum.licensed >= 1 ? "; no whole host fits in the \(Fmt.int(Int(owned - sum.licensed))) left without raising the hardware cost for little gain." : "."))
        }
        if p.num("coreBudget") == 0 {
            v.add("cores-owned", "Licensing", "Licensed cores taken from today's hosts", .info, "\(Fmt.int(Int(owned))) cores, at \(SFmt.num(coreMin)) minimum per CPU.",
                  remediation: "Set Licensed cores you own to the contract's figure.")
        }

        // Servers.
        let byModel = Dictionary(grouping: replaced) { h in "\(models[h.id] ?? "")\n\(h.sockets) × \(h.coresPerSocket) cores, \(h.gen.name)\n\(W.ramLabel(h.nominalGiB))" }
        var modelRows: [[String]] = []
        for (k, hs) in byModel.sorted(by: { ($1.value.count, $0.key) < ($0.value.count, $1.key) }) {
            let parts = PlanEntry.parts(k), next = successors[hs[0].id]
            modelRows.append([parts[0], parts[1], parts[2], Fmt.int(hs.count), next?.server ?? "", next?.note.isEmpty == false ? next!.note : "Direct successor"])
        }
        let changed = replaced.filter { successors[$0.id]?.note.isEmpty == false }
        for (note, hs) in Dictionary(grouping: changed, by: { successors[$0.id]?.note ?? "" }).sorted(by: { ($1.value.count, $0.key) < ($0.value.count, $1.key) }) {
            let names = Set(hs.compactMap { models[$0.id] }).sorted().joined(separator: ", ")
            v.add("model-\(names)", "Servers", "No like-for-like server for \(names)", successors[hs[0].id]?.isUnknown == true ? .info : .warning, note,
                  affected: hs.map { href($0, "\($0.originName), \(models[$0.id] ?? "")") })
        }
        if let problem = loaded.problem {
            v.add("catalog-problem", "Servers", "Your \(HostCatalog.fileName) can't be read", .warning, problem, remediation: "The built-in catalog is used until it's fixed.")
        }
        if narrowed.isEmpty {
            v.add("catalog-cores", "Servers", "No CPU with \(Int(p.num("newCores"))) cores in the catalog", .info, "Every CPU was considered instead.",
                  remediation: "Choose \(Set(catalog.cpus.map(\.cores)).sorted().map(String.init).joined(separator: ", ")), or 0 for any.")
        }
        if approach != .sameModels && !p.flag("oneModel") && Set(plan.buys.flatMap { $0.map(\.option) }).count > 1,
           let one = HardwareRefresh.oneModelPlan(approach, targets, sizer, successors: successors) {
            let x = HardwareRefresh.totals(one, targets, sizer)
            if x.short <= sum.short, let o = one.buys.lazy.compactMap({ $0.first?.option }).first {
                let d = (x.hardware + x.subscription) - (sum.hardware + sum.subscription)
                v.add("one-model", "Servers", "One configuration everywhere: an estimated \(SFmt.usd(abs(d))) \(d >= 0 ? "more" : "less")", .info,
                      "\(x.newHosts) hosts with \(o.cpuLabel) and \(o.ramLabel): \(Fmt.int(Int(x.licensed))) licensed cores, \(difference(x.licensed)).",
                      remediation: "One model is simpler to order, spare and patch.",
                      actions: [SolutionAction("Use one configuration", symbol: "square.stack.3d.up", help: "Turns on One configuration for every cluster.", set: ["oneModel": .flag(true)])])
            }
        }
        if !standalone.isEmpty {
            v.list("standalone", "Scope", "Standalone hosts aren't included", .info, noun: "hosts", affected: standalone.map { $0.ref($0.model) }, ready: "",
                   remediation: "Only clusters are planned. Add these to the order by hand, or move their VMs into a cluster.")
        }
        if !unknownHosts.isEmpty {
            v.list("unknown-hosts", "Scope", "Hosts without cores or memory in the export", .warning, noun: "hosts", affected: unknownHosts.map { $0.ref($0.cluster) }, ready: "",
                   remediation: "They aren't counted. Include the vHost tab.")
        }

        // Summary.
        let moves = replaced.reduce(0) { $0 + (vmsByHost[$1.id] ?? 0) }
        var metrics = [
            SolutionMetric("Approach", approach.name, approach.detail, symbol: "scope"),
            SolutionMetric("Hosts", "\(today.count) → \(sum.hosts)", "\(replaced.count) replaced by \(sum.newHosts)" + (kept.isEmpty ? "" : ", \(kept.count) kept") + (sum.short > 0 ? ", \(sum.short) cluster\(s(sum.short)) short" : ""), symbol: "server.rack", status: sum.short > 0 ? .blocker : nil),
            SolutionMetric("Licensed cores", "\(Fmt.int(Int(sum.licensed))) of \(Fmt.int(Int(owned)))", difference(sum.licensed) + (p.num("coreBudget") > 0 ? "" : ", against today's hosts"),
                           symbol: "checkmark.seal", status: sum.licensed > owned + 0.5 ? .warning : nil),
            SolutionMetric("Hardware estimate", SFmt.usd(sum.hardware), costNote, symbol: "cart"),
        ]
        if licCost > 0 {
            metrics.append(SolutionMetric("Hardware and licensing", SFmt.usd(sum.hardware + sum.subscription), "\(SFmt.usd(sum.subscription)) to license the new hosts for \(SFmt.num(licYears)) years at \(SFmt.usd(licCost)) per core",
                                          symbol: "dollarsign.circle"))
        }
        metrics += [
            SolutionMetric("Busiest cluster", "\(W.pct(sum.cpu)) CPU, \(W.pct(sum.mem)) memory", "highest of any cluster, \(downText)", symbol: "gauge.with.dots.needle.67percent", status: max(sum.cpu, sum.mem) > maxLoad + 1e-9 ? .blocker : nil),
            SolutionMetric("VMs to move", Fmt.int(moves), "running on hosts that are replaced", symbol: "arrow.left.arrow.right"),
        ]

        let headline = "\(approach.name): \(replaced.count) of \(today.count) hosts replaced by \(sum.newHosts), \(Fmt.int(Int(sum.licensed))) licensed cores (\(difference(sum.licensed)))"
            + (sum.short > 0 ? "; \(sum.short) cluster\(s(sum.short)) short" : "")

        var method = [
            measured ? "Demand is measured host CPU and memory use (vHost), scaled to the selected VMs' share, plus \(SFmt.num((growth - 1) * 100))% headroom. A new core counts as \(SFmt.num(sizer.speed * 100))% of one of today's."
                : "Demand is the selected powered-on VMs' vCPU at \(Fmt.ratio(ratio)) and their memory at \(SFmt.num(p.num("memRatio")))% of physical, plus \(SFmt.num((growth - 1) * 100))% headroom.",
            "A cluster fits when CPU and memory stay at or below \(W.pct(maxLoad)) \(downText) (the largest hosts out), with at least \(sizer.minHosts) hosts (3 on vSAN). New hosts have room for the cluster's largest VM.",
            "Match my licensing splits the cores owned between clusters by the licensed cores of the hosts they replace, gives a cluster more where its workloads need it, and picks the cheapest hardware within 5% of the most cores that fit.",
            "Match my footprint keeps the host count of each cluster, not its rack units or cores. Latest version of my servers keeps each host's CPU count (up to two), cores and memory, or more.",
            "New hosts are built from the \(catalog.name). Each is estimated at \(SFmt.usd(costs.base)), plus \(SFmt.usd(costs.core)) per core and \(SFmt.usd(costs.ram)) per GiB of memory, without data drives, tax or discounts, whatever the server model"
                + (costs == .standard ? ". Those are round defaults, not quotes; set your own under Hardware costs." : "."),
            "Of CPUs with the same core count, the one with the highest base clock is used.",
        ]
        if licCost == 0 { method.append("Configurations are compared on the hardware estimate only. Set a subscription price per core to weigh licensing too.") }
        if !basisFallback.isEmpty { method.append("No host usage for \(basisFallback.joined(separator: ", ")): sized from configured vCPU and memory.") }

        let sections: [SolutionSection] = [
            .metrics("Summary", metrics),
            .table(SolutionTable(id: "approaches", title: "Compare approaches", subtitle: "The same workloads and clusters, refreshed four ways. Loads are the busiest cluster's, \(downText).",
                                 columns: ["Approach", "Hosts", "Licensed cores", "Of cores owned", "CPU", "Memory", "vCPU:core", "Hardware est.", "With licensing", "Result"],
                                 numeric: [2, 4, 5, 6, 7, 8], rows: compareRows, emphasized: [approach.rawValue], rowActions: compareActions)),
            .table(SolutionTable(id: "buy", title: "Servers to buy", subtitle: "\(approach.name). Estimated \(costNote), without data drives.",
                                 columns: ["Cluster", "Quantity", "Server", "CPU", "Memory", "Licensed cores", "Each", "Total"], numeric: [1, 5, 6, 7], rows: buyRows, rowRefs: buyRefs)),
            .table(SolutionTable(id: "clusters", title: "Clusters, today and after", subtitle: "Loads \(downText), against \(W.pct(maxLoad)).",
                                 columns: ["Cluster", "Hosts", "CPU family", "Licensed cores", "Memory", "CPU load", "Memory load", "vCPU:core"], rows: clusterRows, rowRefs: clusterRefs)),
            .table(SolutionTable(id: "models", title: "What replaces what", columns: ["Server today", "CPU", "Memory", "Hosts", "Current model", "Notes"], numeric: [3], rows: modelRows)),
            .checks("Validation", v.checks),
            .notes("Method", method),
        ]
        return (SolutionResult(headline: headline, sections: sections), sums)
    }
}
