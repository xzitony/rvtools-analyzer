import XCTest
@testable import RVToolsCore

final class HardwareRefreshTests: XCTestCase {
    private let catalog = HostCatalog(
        name: "Test catalog",
        cpus: [
            HostCatalog.CPU(model: "Small", cores: 16, baseGHz: 3),
            HostCatalog.CPU(model: "Mid", cores: 32, baseGHz: 2.5),
            HostCatalog.CPU(model: "Mid fast", cores: 32, baseGHz: 3),
        ],
        dimms: [HostCatalog.DIMM(sizeGiB: 32), HostCatalog.DIMM(sizeGiB: 64)], dimmsPerCPU: [8, 16])

    // MARK: Catalog

    func testBuiltInCatalogIsValidAndMatchesTheExampleFile() throws {
        XCTAssertEqual(HostCatalog.builtIn.problems, [])
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        XCTAssertEqual(try HostCatalog.read(root.appendingPathComponent("examples/Host Catalog.json")), HostCatalog.builtIn)
    }

    func testOptionsUseTheFastestCPUAndFewestModules() throws {
        let options = catalog.options(maxRAM: 1024)
        XCTAssertEqual(Set(options.map(\.cpu.model)), ["Small", "Mid fast"])
        // 1 TiB is 16 × 64 GB rather than 32 × 32 GB.
        let tib = try XCTUnwrap(options.first { $0.ramGiB == 1024 && $0.cpu.model == "Mid fast" })
        XCTAssertEqual(tib.dimmCount, 16)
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
        broken.cpus = []
        try JSONEncoder().encode(broken).write(to: file)
        let current = HostCatalog.current(in: dir)
        XCTAssertEqual(current.catalog, HostCatalog.builtIn)
        XCTAssertNotNil(current.problem)
    }

    // MARK: Picking

    private func choice(_ cores: Double, _ cost: Double) -> HardwareRefresh.Choice {
        HardwareRefresh.Choice(option: catalog.options(maxRAM: 512)[0], count: 1, licensed: cores, cost: cost)
    }

    func testPickFindsTheCheapestMixWithinTheBudget() {
        let clusters = [[choice(100, 10), choice(60, 30)], [choice(100, 10), choice(60, 15)]]
        XCTAssertEqual(HardwareRefresh.pick(clusters, budget: 200).picks, [0, 0])
        // Both can't stay at 100 cores; giving up the second one's costs least.
        let tight = HardwareRefresh.pick(clusters, budget: 160)
        XCTAssertEqual(tight.picks, [0, 1])
        XCTAssertTrue(tight.withinBudget)
        let impossible = HardwareRefresh.pick(clusters, budget: 100)
        XCTAssertEqual(impossible.picks, [0, 0])
        XCTAssertEqual(impossible.minCores, 120)
        XCTAssertFalse(impossible.withinBudget)
    }

    func testSharesKeepProportionsAboveWhatEachClusterNeeds() {
        XCTAssertEqual(HardwareRefresh.shares(of: 300, weights: [1, 2], floors: [0, 0]), [100, 200])
        XCTAssertEqual(HardwareRefresh.shares(of: 300, weights: [1, 1, 1], floors: [200, 10, 10]), [200, 50, 50])
    }

    // MARK: Successors

    func testSuccessorModels() {
        func server(_ vendor: String, _ model: String) -> ServerSuccessor { ServerSuccessor.of(vendor: vendor, model: model) }
        let direct = [
            ("Dell Inc.", "PowerEdge R720", "Dell PowerEdge R770"), ("Dell Inc.", "PowerEdge R740xd", "Dell PowerEdge R770"),
            ("Dell Inc.", "PowerEdge R640", "Dell PowerEdge R670"), ("HPE", "ProLiant DL380 Gen10", "HPE ProLiant DL380 Gen12"),
            ("HP", "ProLiant DL360 Gen9", "HPE ProLiant DL360 Gen12"), ("HPE", "Synergy 480 Gen10", "HPE Synergy 480 Gen12"),
            ("Cisco Systems Inc", "UCSC-C240-M5SX", "Cisco UCS C240 M8"), ("Cisco Systems Inc", "UCSC-C220-M5SX", "Cisco UCS C220 M8"),
            ("Cisco Systems Inc", "UCSX-210C-M7", "Cisco UCS X210c M8"), ("Lenovo", "ThinkSystem SR650 -[7X06CTO1WW]-", "Lenovo ThinkSystem SR650 V4"),
        ]
        for (vendor, model, expected) in direct { XCTAssertEqual(server(vendor, model), ServerSuccessor(server: expected), model) }
        let changes = [
            ("Dell Inc.", "PowerEdge MX840c", "Dell PowerEdge R770"), ("Dell Inc.", "PowerEdge R940", "Dell PowerEdge R770"),
            ("Dell Inc.", "PowerEdge R7525", "Dell PowerEdge R770"), ("Cisco Systems Inc", "UCSB-B200-M5", "Cisco UCS X210c M8"),
            ("HP", "ProLiant BL460c Gen9", "HPE Synergy 480 Gen12"), ("HPE", "ProLiant DL385 Gen10", "HPE ProLiant DL380 Gen12"),
        ]
        for (vendor, model, expected) in changes {
            XCTAssertEqual(server(vendor, model).server, expected, model)
            XCTAssertFalse(server(vendor, model).note.isEmpty, model)
            XCTAssertFalse(server(vendor, model).isUnknown, model)
        }
        XCTAssertTrue(server("Dell Inc.", "VxRail P570F").isUnknown)
        XCTAssertTrue(server("Supermicro", "SYS-2029U").isUnknown)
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
                h.vendor = "Dell Inc."
                h.model = "PowerEdge R740"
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

    private typealias Approach = HardwareRefresh.Approach

    private func run(_ inv: Inventory, _ approach: Approach = .licensing, _ values: [String: ParamValue] = [:]) throws -> (result: SolutionResult, totals: HardwareRefresh.Totals) {
        let s = HardwareRefresh(catalog: catalog)
        var v = values
        v["approach"] = .choice(approach.rawValue)
        let out = s.evaluate(vms: inv.vms, inventory: inv, params: Params(s.parameters, ParamValues(values: v)))
        return (out.result, try XCTUnwrap(out.totals[approach]))
    }

    private func consolidate(_ inv: Inventory, _ values: [String: ParamValue]) -> (result: SolutionResult, outcome: WorkloadConsolidation.Outcome) {
        let s = WorkloadConsolidation()
        return s.evaluate(vms: inv.vms, inventory: inv, params: Params(s.parameters, ParamValues(values: values)), probe: false)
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

    func testMatchLicensingUsesTheCoresOwned() throws {
        // Today's six hosts license 192 cores; the workloads need no fewer.
        XCTAssertEqual(try run(inventory()).totals.licensed, 192)
        // With more cores owned, it buys up to them rather than the least that fits.
        let more = try run(inventory(), .licensing, ["coreBudget": .number(320)])
        XCTAssertEqual(more.totals.licensed, 320)
        XCTAssertTrue(checks(more.result).contains { $0.id == "cores-match" })
        XCTAssertLessThan(try run(inventory(), .lowestCost, ["coreBudget": .number(320)]).totals.licensed, 320)
        // Never over, whatever the number.
        for cores in stride(from: 192.0, through: 520, by: 24) {
            let x = try run(inventory(), .licensing, ["coreBudget": .number(cores)]).totals
            XCTAssertLessThanOrEqual(x.licensed, cores)
            XCTAssertGreaterThan(x.licensed, cores - 64, "less than one large host left over")
            XCTAssertEqual(x.short, 0)
        }
    }

    func testMatchLicensingStartsFromTheLowestCost() throws {
        for growth in stride(from: 0.0, through: 100, by: 20) {
            let v: [String: ParamValue] = ["growth": .number(growth), "coreBudget": .number(2_000)]
            let low = try run(inventory(), .lowestCost, v).totals
            // Owning exactly what the lowest-cost plan uses, there's nothing to add.
            let same = try run(inventory(), .licensing, v.merging(["coreBudget": .number(low.licensed)]) { $1 }).totals
            XCTAssertEqual(same.licensed, low.licensed, "growth \(growth)")
            XCTAssertEqual(same.hardware, low.hardware, "growth \(growth)")
        }
    }

    func testTooFewCoresIsReported() throws {
        let over = try run(inventory(), .licensing, ["coreBudget": .number(64)])
        XCTAssertGreaterThan(over.totals.licensed, 64)
        XCTAssertEqual(over.totals.short, 0)
        XCTAssertTrue(checks(over.result).contains { $0.id == "cores-over" && $0.status == .warning })
    }

    func testMatchFootprintKeepsTheHostCount() throws {
        XCTAssertEqual(try run(inventory(), .footprint).totals.hosts, 6)
        XCTAssertEqual(try run(inventory(), .footprint, ["oneModel": .flag(true)]).totals.hosts, 6)
        // Busier clusters get larger hosts, not more of them.
        var busy = inventory()
        for i in busy.hosts.indices { busy.hosts[i].cpuUsagePct = 95 }
        let x = try run(busy, .footprint).totals
        XCTAssertEqual(x.hosts, 6)
        XCTAssertEqual(x.licensed, 384)
        XCTAssertEqual(x.short, 0)
    }

    func testLatestVersionKeepsCoresAndMemory() throws {
        let (result, totals) = try run(inventory(), .sameModels)
        XCTAssertEqual(totals.hosts, 6)
        XCTAssertEqual(totals.licensed, 192)
        let buy = try XCTUnwrap(table(result, "buy"))
        XCTAssertEqual(buy.rows.map { $0[2] }, ["Dell PowerEdge R770", "Dell PowerEdge R770"])
        XCTAssertTrue(buy.rows.allSatisfy { $0[4].hasPrefix("512 GiB") })
        // Four-socket hosts become two-socket ones with the same cores.
        var quad = inventory()
        for i in quad.hosts.indices {
            quad.hosts[i].sockets = 4
            quad.hosts[i].cores = 64
            quad.hosts[i].model = "PowerEdge R840"
        }
        let q = try run(quad, .sameModels)
        XCTAssertEqual(q.totals.hosts, 6)
        XCTAssertEqual(q.totals.licensed, 384)
        XCTAssertTrue(checks(q.result).contains { $0.area == "Servers" && $0.status == .warning })
    }

    func testEveryApproachIsCompared() throws {
        let compare = try XCTUnwrap(table(try run(inventory()).result, "approaches"))
        XCTAssertEqual(compare.rows.map { $0[0] }, Approach.allCases.map(\.name))
    }

    func testKeptHostsStayAndCountAgainstTheCores() throws {
        let inv = inventory()
        let (result, totals) = try run(inv, .licensing, ["keep": .names([inv.hosts[0].id])])
        XCTAssertLessThanOrEqual(totals.licensed, 192)
        XCTAssertEqual(totals.hosts, totals.newHosts + 1)
        XCTAssertTrue(checks(result).contains { $0.id.hasPrefix("evc-") && $0.title.contains("intel-cascadelake") })
        // Nothing to replace.
        let s = HardwareRefresh(catalog: catalog)
        let none = s.evaluate(vms: inv.vms, inventory: inv, params: Params(s.parameters, ParamValues(values: ["keep": .names(inv.hosts.map(\.id))])))
        XCTAssertTrue(none.totals.isEmpty)
        XCTAssertTrue(none.result.headline.hasPrefix("No hosts to replace"))
    }

    func testMergedClustersAreRefreshedAsOne() throws {
        let inv = inventory()
        let r = try run(inv, .lowestCost, ["merge": .names([PlanEntry.join(inv.clusters.map(\.id))])])
        XCTAssertEqual(table(r.result, "clusters")?.rows.map { $0[0] }, ["Alpha + Beta"])
        XCTAssertLessThan(r.totals.hardware, try run(inv, .lowestCost).totals.hardware)
    }

    func testHeadroomAndCoreSpeedChangeWhatIsNeeded() throws {
        let base = try run(inventory(), .lowestCost, ["coreBudget": .number(2_000)]).totals.licensed
        XCTAssertGreaterThan(try run(inventory(), .lowestCost, ["coreBudget": .number(2_000), "growth": .number(100)]).totals.licensed, base)
        func cpu(_ speed: Double, basis: Int) throws -> Double {
            try run(inventory(), .sameModels, ["coreSpeed": .number(speed), "basis": .choice(basis)]).totals.cpu
        }
        XCTAssertLessThan(try cpu(150, basis: 0), try cpu(100, basis: 0))
        XCTAssertEqual(try cpu(150, basis: 1), try cpu(100, basis: 1))
    }

    func testCostSettingsSetTheEstimate() throws {
        // Six hosts with 32 cores and 512 GiB.
        XCTAssertEqual(try run(inventory(), .sameModels).totals.hardware, 6 * (15_000 + 32 * 150 + 512 * 80))
        let mine: [String: ParamValue] = ["basePrice": .number(5_000), "corePrice": .number(50), "ramPrice": .number(10)]
        XCTAssertEqual(try run(inventory(), .sameModels, mine).totals.hardware, 6 * (5_000 + 32 * 50 + 512 * 10))
        // Without costs, plans still carry the workloads.
        let none: [String: ParamValue] = ["basePrice": .number(0), "corePrice": .number(0), "ramPrice": .number(0)]
        for a in Approach.allCases { XCTAssertEqual(try run(inventory(), a, none).totals.short, 0) }
        XCTAssertEqual(try run(inventory(), .licensing, none).totals.licensed, 192)
    }

    func testNewHostsHoldTheLargestVM() throws {
        var inv = inventory()
        inv.vms[0].memoryMiB = 900 * 1024
        let rows = try XCTUnwrap(table(try run(inv).result, "buy")).rows
        let alpha = try XCTUnwrap(rows.first { $0[0] == "Alpha" })
        XCTAssertFalse(alpha[4].hasPrefix("512 GiB"))
    }

    func testMovingFromAMDToIntelIsFlaggedAsDowntime() throws {
        let inv = inventory(cpu: "AMD EPYC 7313 16-Core Processor")
        XCTAssertEqual(checks(try run(inv).result).filter { $0.id.hasPrefix("amd-") }.count, 2)
        let mixed = try run(inv, .licensing, ["keep": .names([inv.hosts[0].id])])
        XCTAssertEqual(checks(mixed.result).filter { $0.id.hasPrefix("vendor-") && $0.status == .blocker }.count, 1)
    }

    // MARK: Workload Consolidation never adds hosts

    func testConsolidationReportsClustersWithoutHosts() {
        for mode in [0, 1] {
            let (result, outcome) = consolidate(inventory(), ["minIntel": .choice(5), "mode": .choice(mode), "autoMerge": .flag(false)])
            XCTAssertEqual(outcome.hosts, 0)
            XCTAssertEqual(checks(result).filter { $0.id.hasPrefix("nohosts-") && $0.status == .blocker }.count, 2)
            XCTAssertFalse(checks(result).contains { $0.id == "ok" || $0.summary.contains("999") })
            XCTAssertEqual(table(result, "plan")?.rows.count, 2)
        }
    }

    func testConsolidationReportsHowManyHostsAreMissing() throws {
        var inv = inventory()
        for i in inv.hosts.indices { inv.hosts[i].cpuUsagePct = 95 }
        let (result, outcome) = consolidate(inv, ["autoMerge": .flag(false)])
        XCTAssertEqual(outcome.hosts, 6)
        XCTAssertEqual(outcome.shortfalls, 2)
        // 91 cores at 80% with one of 32 out: five hosts, two more than each has.
        XCTAssertEqual(outcome.shortBy, 4)
        let short = try XCTUnwrap(checks(result).first { $0.id.hasPrefix("short-") })
        XCTAssertEqual(short.status, .blocker)
        XCTAssertTrue(short.remediation.contains("2 more"))
    }

    func testConsolidationHeadroomKeepsMoreHosts() {
        var inv = inventory()
        for i in inv.hosts.indices { inv.hosts[i].cpuUsagePct = 20; inv.hosts[i].memUsagePct = 20 }
        let none = consolidate(inv, [:]).outcome, half = consolidate(inv, ["growth": .number(100)]).outcome
        XCTAssertLessThan(none.hosts, half.hosts)
    }
}
