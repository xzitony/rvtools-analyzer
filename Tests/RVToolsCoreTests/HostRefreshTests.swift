import XCTest
@testable import RVToolsCore

final class HostRefreshTests: XCTestCase {
    private let catalog = HostCatalog(
        name: "Test catalog", asOf: "2026-12-29", source: "Test.", servers: ["Test server"], basePrice: 1_000,
        cpus: [
            HostCatalog.CPU(model: "Small", cores: 16, baseGHz: 3, price: 500),
            HostCatalog.CPU(model: "Mid", cores: 32, baseGHz: 2.5, price: 1_500),
            HostCatalog.CPU(model: "Mid fast", cores: 32, baseGHz: 3, price: 3_000),
        ],
        dimms: [HostCatalog.DIMM(sizeGiB: 32, price: 100), HostCatalog.DIMM(sizeGiB: 64, price: 250)], dimmsPerCPU: [8, 16])

    // MARK: Catalog

    func testBuiltInCatalogIsValidAndMatchesTheExampleFile() throws {
        XCTAssertEqual(HostCatalog.builtIn.problems, [])
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        XCTAssertEqual(try HostCatalog.read(root.appendingPathComponent("examples/Host Catalog.json")), HostCatalog.builtIn)
    }

    func testOptionsUseTheCheapestCPUAndMemoryLayout() throws {
        let options = catalog.options(maxRAM: 1024)
        XCTAssertEqual(Set(options.map(\.cpu.model)), ["Small", "Mid"])
        // 1 TiB: 32 × 32 GB costs 3,200, 16 × 64 GB costs 4,000.
        let tib = try XCTUnwrap(options.first { $0.ramGiB == 1024 && $0.cpu.model == "Mid" })
        XCTAssertEqual(tib.dimmCount, 32)
        XCTAssertEqual(tib.partsPrice, 6_200)
        XCTAssertEqual(options.map(\.ramGiB).max(), 1024)
        XCTAssertEqual(Set(catalog.options(maxRAM: 1024, cores: 32).map(\.cpu.cores)), [32])
        XCTAssertTrue(catalog.options(maxRAM: 1024, cores: 20).isEmpty)
    }

    func testUnreadableCatalogFallsBackAndSaysWhy() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertNil(HostCatalog.current(in: dir).problem)

        let file = dir.appendingPathComponent(HostCatalog.fileName)
        try JSONEncoder().encode(catalog).write(to: file)
        XCTAssertEqual(HostCatalog.current(in: dir).catalog, catalog)

        var broken = catalog
        broken.asOf = "last week"
        try JSONEncoder().encode(broken).write(to: file)
        let current = HostCatalog.current(in: dir)
        XCTAssertEqual(current.catalog, HostCatalog.builtIn)
        XCTAssertNotNil(current.problem)
    }

    // MARK: Picking

    private func choice(_ cores: Double, _ cost: Double) -> HostRefresh.Choice {
        HostRefresh.Choice(option: catalog.options(maxRAM: 512)[0], count: 1, licensed: cores, hardware: cost, subscription: 0)
    }

    func testPickFindsTheCheapestMixWithinTheBudget() {
        let clusters = [[choice(100, 10), choice(60, 30)], [choice(100, 10), choice(60, 15)]]
        XCTAssertEqual(HostRefresh.pick(clusters, budget: 200).picks, [0, 0])
        // Both can't stay at 100 cores; giving up the second one's costs least.
        let tight = HostRefresh.pick(clusters, budget: 160)
        XCTAssertEqual(tight.picks, [0, 1])
        XCTAssertTrue(tight.withinBudget)
        let impossible = HostRefresh.pick(clusters, budget: 100)
        XCTAssertEqual(impossible.picks, [0, 0])
        XCTAssertEqual(impossible.minCores, 120)
        XCTAssertFalse(impossible.withinBudget)
    }

    // MARK: Plans

    /// Two clusters of three 2 × 16-core Cascade Lake (or AMD) hosts at 50% CPU and memory, each running six VMs.
    private func inventory(cpu: String = "Intel(R) Xeon(R) Gold 6226R CPU @ 2.90GHz") -> Inventory {
        var inv = Inventory()
        inv.tabsPresent = ["vhost"]
        for name in ["Alpha", "Beta"] {
            var cluster = Cluster(id: "vc01|\(name)")
            cluster.name = name
            cluster.vcenter = "vc01"
            cluster.datacenter = "DC1"
            cluster.hostCount = 3
            inv.clusters.append(cluster)
            for n in 1...3 {
                var h = RVToolsCore.Host(id: "vc01|\(name)-\(n)")
                h.name = "\(name)-\(n)"
                h.vcenter = "vc01"
                h.datacenter = "DC1"
                h.cluster = name
                h.clusterKey = cluster.id
                h.sockets = 2
                h.coresPerSocket = 16
                h.cores = 32
                h.htActive = true
                h.memoryMiB = 512 * 1024
                h.cpuUsagePct = 50
                h.memUsagePct = 50
                h.cpuModel = cpu
                inv.hosts.append(h)
                for v in 1...2 {
                    var vm = VM(id: "vc01|\(name)-\(n)-vm\(v)")
                    vm.name = "\(name)-\(n)-vm\(v)"
                    vm.vcenter = "vc01"
                    vm.clusterKey = cluster.id
                    vm.hostKey = h.id
                    vm.powerState = .on
                    vm.cpus = 8
                    vm.memoryMiB = 64 * 1024
                    inv.vms.append(vm)
                }
            }
        }
        return inv
    }

    private func run(_ inv: Inventory, _ values: [String: ParamValue]) -> (result: SolutionResult, outcome: WorkloadConsolidation.Outcome) {
        let s = WorkloadConsolidation(catalog: catalog)
        var v = values
        if v["autoMerge"] == nil { v["autoMerge"] = .flag(false) }
        return s.evaluate(vms: inv.vms, inventory: inv, params: Params(s.parameters, ParamValues(values: v)), probe: false)
    }

    private func checks(_ r: SolutionResult) -> [SolutionCheck] {
        r.sections.flatMap { s -> [SolutionCheck] in
            if case .checks(_, let c, _) = s { return c }
            return []
        }
    }

    private func table(_ r: SolutionResult, _ id: String) -> SolutionTable? {
        r.sections.compactMap { s -> SolutionTable? in
            if case .table(let t) = s, t.id == id { return t }
            return nil
        }.first
    }

    func testRetiringEveryHostBuysNewOnes() throws {
        let (result, outcome) = run(inventory(), ["minIntel": .choice(5)])
        XCTAssertEqual(outcome.retired, 6)
        XCTAssertGreaterThan(outcome.newHosts, 0)
        XCTAssertEqual(outcome.hosts, outcome.newHosts)
        XCTAssertEqual(outcome.shortfalls, 0)
        XCTAssertLessThanOrEqual(outcome.licensed, 192)
        let planned = try XCTUnwrap(table(result, "new-hosts")).rows.filter { $0[1] == "Planned" }
        XCTAssertEqual(planned.map { $0[0] }, ["Alpha", "Beta"])
        XCTAssertFalse(checks(result).contains { $0.status == .blocker })
        XCTAssertFalse(checks(result).contains { $0.summary.contains("999") })
        XCTAssertEqual(table(result, "plan")?.rows.count, 2)
    }

    func testCoreBudgetIsRespectedOrReported() {
        let over = run(inventory(), ["minIntel": .choice(5), "coreBudget": .number(64)])
        XCTAssertGreaterThan(over.outcome.licensed, 64)
        XCTAssertTrue(checks(over.result).contains { $0.id == "core-budget" && $0.status == .warning })
        let within = run(inventory(), ["minIntel": .choice(5), "coreBudget": .number(over.outcome.licensed)])
        XCTAssertLessThanOrEqual(within.outcome.licensed, over.outcome.licensed)
        XCTAssertFalse(checks(within.result).contains { $0.id == "core-budget" })
    }

    func testValidationOnlyPlanReportsClustersWithoutHosts() {
        let (result, outcome) = run(inventory(), ["minIntel": .choice(5), "mode": .choice(1)])
        XCTAssertEqual(outcome.hosts, 0)
        XCTAssertEqual(checks(result).filter { $0.id.hasPrefix("nohosts-") && $0.status == .blocker }.count, 2)
        XCTAssertFalse(checks(result).contains { $0.id == "ok" })
        XCTAssertEqual(table(result, "plan")?.rows.count, 2)
    }

    func testFasterCoresReduceMeasuredCPUDemandOnly() throws {
        func cpuLoad(_ speed: Double, basis: Int) throws -> [String] {
            let r = run(inventory(), ["minIntel": .choice(5), "coreSpeed": .number(speed), "newCores": .number(32), "basis": .choice(basis)]).result
            return try XCTUnwrap(table(r, "new-hosts")).rows.filter { $0[1] == "Planned" }.map { $0[7] }
        }
        XCTAssertNotEqual(try cpuLoad(100, basis: 0), try cpuLoad(150, basis: 0))
        XCTAssertEqual(try cpuLoad(100, basis: 1), try cpuLoad(150, basis: 1))
    }

    func testNewHostsHoldTheLargestVM() throws {
        var inv = inventory()
        inv.vms[0].memoryMiB = 900 * 1024
        let planned = try XCTUnwrap(table(run(inv, ["minIntel": .choice(5)]).result, "new-hosts")).rows.filter { $0[1] == "Planned" }
        let alpha = try XCTUnwrap(planned.first { $0[0] == "Alpha" })
        XCTAssertFalse(alpha[4].hasPrefix("512 GiB"))
    }

    func testMovingFromAMDToIntelIsFlaggedAsDowntime() {
        let (result, outcome) = run(inventory(cpu: "AMD EPYC 7313 16-Core Processor"), ["minAMD": .choice(5)])
        XCTAssertGreaterThan(outcome.newHosts, 0)
        XCTAssertEqual(outcome.impact.powerCycles, 12)
        XCTAssertEqual(checks(result).filter { $0.id.hasPrefix("amd-intel-") }.count, 2)
    }

    func testShortAMDClusterGetsCopiesNotIntel() {
        var inv = inventory(cpu: "AMD EPYC 7313 16-Core Processor")
        for i in inv.hosts.indices { inv.hosts[i].cpuUsagePct = 90 }
        let (result, outcome) = run(inv, [:])
        XCTAssertGreaterThan(outcome.newHosts, 0)
        XCTAssertNil(table(result, "new-hosts"))
        XCTAssertFalse(checks(result).contains { $0.id.hasPrefix("vendor-") })
    }

    func testAddingCurrentHostsToOldIntelOnesNeedsEVC() {
        var inv = inventory()
        for i in inv.hosts.indices { inv.hosts[i].cpuUsagePct = 90 }
        let (result, outcome) = run(inv, [:])
        XCTAssertGreaterThan(outcome.newHosts, 0)
        XCTAssertNotNil(table(result, "new-hosts"))
        XCTAssertEqual(checks(result).filter { $0.id.hasPrefix("evc-") && $0.title.contains("intel-cascadelake") }.count, 2)
    }
}
