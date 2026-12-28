import XCTest
@testable import RVToolsCore

/// Configurations that look like problems in an export but are how the platform is meant to look.
final class FalsePositiveFindingTests: XCTestCase {
    // MARK: Single paths

    func testSinglePathIsExpectedForLocalDisksAndPowerFlexOnly() {
        var inv = Inventory()
        addDatastore("boot", hosts: ["esx01"], display: "Local ATA Disk (t10.x)", to: &inv)
        addDatastore("perc", hosts: ["esx01"], display: "DELL Serial Attached SCSI Disk (naa.1)", model: "PERC H755 SAS", to: &inv)
        addDatastore("flex", hosts: ["esx01", "esx02"], display: "EMC Fibre Channel Disk (eui.1)", model: "ScaleIO", adapter: "vmhba64", to: &inv)
        addDatastore("san", hosts: ["esx01", "esx02"], display: "NETAPP Fibre Channel Disk (naa.2)", to: &inv)
        addDatastore("shared-sas", hosts: ["esx01", "esx02"], display: "DELL Serial Attached SCSI Disk (naa.3)", model: "ME5 SAS", to: &inv)
        var hba = HBA(id: "scini")
        hba.hostKey = "esx01"; hba.device = "vmhba64"; hba.type = "Fibre Channel"; hba.driver = "scini"
        inv.hbas = [hba]

        XCTAssertEqual(names(inv, "ds.path.single"), ["san", "shared-sas"])
        XCTAssertEqual(StoragePaths.map(inv)["flex"]?.transport, .powerFlex)
        let lunFindings = Rules.evaluate(inv, Thresholds()).findings.filter { $0.rule == "host.lun.singlepath" }
        XCTAssertEqual(Set(lunFindings.map(\.location)), ["san", "shared-sas"])
    }

    func testPowerFlexArrayOverAnotherDriverStillNeedsMultipathing() {
        var inv = Inventory()
        addDatastore("flex", hosts: ["esx01"], display: "EMC Fibre Channel Disk (eui.1)", model: "ScaleIO", to: &inv)
        var hba = HBA(id: "fc")
        hba.hostKey = "esx01"; hba.device = "vmhba1"; hba.driver = "lpfc"
        inv.hbas = [hba]
        XCTAssertEqual(names(inv, "ds.path.single"), ["flex"])
    }

    func testDeadPathOnLocalDiskIsStillReported() {
        var inv = Inventory()
        addDatastore("boot", hosts: ["esx01"], display: "Local ATA Disk (t10.x)", to: &inv)
        inv.luns[0].deadPaths = 1
        XCTAssertEqual(names(inv, "ds.path.dead"), ["boot"])
    }

    func testSingleNFSUplinkIsAWarningThatMentionsTheUpstreamNetwork() throws {
        let inv = try nfsInventory()
        let (findings, catalog) = Rules.evaluate(inv, Thresholds())
        let finding = try XCTUnwrap(findings.first { $0.rule == "ds.nfs.uplink" })
        XCTAssertEqual(finding.severity, .warning)
        XCTAssertTrue(try XCTUnwrap(catalog["ds.nfs.uplink"]).recommendation.contains("upstream"))
    }

    // MARK: Management controller links

    func testBMCLinkDetection() {
        func bmc(_ pg: String, _ sw: String, _ ip: String, _ uplinks: [String]) -> Bool {
            VMKernel.isBMCLink(portGroup: pg, switchName: sw, ip: ip, uplinks: uplinks)
        }
        XCTAssertTrue(bmc("BMC_Network", "vSwitchBMC", "169.254.1.2", ["vusb0"]))
        XCTAssertTrue(bmc("BMC_Network", "", "", []))
        XCTAssertTrue(bmc("iDRAC Network", "vSwitchiDRACvusb", "169.254.0.2", []))
        XCTAssertTrue(bmc("iLO", "vSwitch3", "16.1.15.2", ["vusb0"]))
        XCTAssertTrue(bmc("Internal", "vSwitch3", "169.254.95.120", ["vusb0"]))
        // A real management network, a failed DHCP request, and a USB NIC used as an ordinary uplink.
        XCTAssertFalse(bmc("iLO Management", "vSwitch0", "10.0.0.5", ["vmnic0"]))
        XCTAssertFalse(bmc("vMotion", "vSwitch1", "169.254.7.7", ["vmnic1"]))
        XCTAssertFalse(bmc("Management Network", "vSwitch0", "10.0.0.5", ["vusb0"]))
        XCTAssertFalse(bmc("Silo Storage", "vSwitch1", "169.254.7.7", ["vmnic1"]))
    }

    func testVCFReadinessIgnoresBMCLinksButNotOtherDHCPAdapters() throws {
        let inv = try nfsInventory()
        XCTAssertEqual(inv.vmkernels.filter(\.isBMC).map(\.device), ["vmk4"])
        let result = VCF9Readiness().run(vms: inv.vms, inventory: inv, values: ParamValues(values: [:]))
        let checks = result.sections.flatMap { section -> [SolutionCheck] in
            guard case .checks(_, let checks, _) = section else { return [] }
            return checks
        }
        XCTAssertEqual(checks.first { $0.id == "net.vmkdhcp" }?.affected.map(\.detail), ["vmk1 (NFS)"])
        XCTAssertEqual(checks.first { $0.id == "net.vmk" }?.affected.map(\.detail), ["vmk1 (NFS)"])
    }

    // MARK: Helpers

    private func names(_ inv: Inventory, _ rule: String) -> [String] {
        Rules.evaluate(inv, Thresholds()).findings.filter { $0.rule == rule }.map(\.objectName).sorted()
    }

    private func addDatastore(_ name: String, hosts: [String], display: String, model: String = "", adapter: String = "vmhba1", to inv: inout Inventory) {
        var ds = Datastore(id: name)
        ds.name = name
        ds.type = "VMFS"
        ds.hostNames = hosts
        ds.hostKeys = hosts
        inv.datastores.append(ds)
        for h in hosts {
            if !inv.hosts.contains(where: { $0.id == h }) {
                var host = Host(id: h)
                host.name = h
                inv.hosts.append(host)
            }
            var lun = MultiPathLUN(id: "\(name)-\(h)")
            lun.host = h; lun.hostKey = h; lun.datastore = name; lun.displayName = display; lun.model = model
            lun.paths = 1; lun.activePaths = 1; lun.pathNames = ["\(adapter):C0:T0:L1"]
            inv.luns.append(lun)
        }
    }

    /// One host with an NFS datastore behind a single uplink, and a BMC link beside it.
    private func nfsInventory() throws -> Inventory {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let tabs = [
            "vInfo": "VM,Powerstate,CPUs,Memory,Datacenter,Cluster,Host,VI SDK Server\napp01,poweredOn,2,4096,DC1,C1,esx01,vc01\n",
            "vHost": "Host,Datacenter,Cluster,# CPU,Cores per CPU,# Cores,# Memory,VI SDK Server\nesx01,DC1,C1,2,16,32,131072,vc01\n",
            "vDatastore": "Name,Address,Accessible,Type,# Hosts,Hosts,Capacity MiB,Free MiB,VI SDK Server\nnfs01,10.0.5.10:/vol/a,True,NFS,1,esx01,1000000,500000,vc01\n",
            "vPort": "Host,Datacenter,Cluster,Port Group,Switch,VLAN,VI SDK Server\nesx01,DC1,C1,NFS,vSwitch1,5,vc01\nesx01,DC1,C1,BMC_Network,vSwitchBMC,0,vc01\n",
            "vNIC": "Host,Datacenter,Cluster,Network Device,Driver,Speed,Duplex,MAC,Switch,VI SDK Server\nesx01,DC1,C1,vmnic1,ixgben,10000,True,,vSwitch1,vc01\nesx01,DC1,C1,vusb0,cdce,100,True,,vSwitchBMC,vc01\n",
            "vSC_VMK": "Host,Datacenter,Cluster,Port Group,Device,DHCP,IP Address,Subnet mask,MTU,VI SDK Server\nesx01,DC1,C1,NFS,vmk1,True,10.0.5.21,255.255.255.0,1500,vc01\nesx01,DC1,C1,BMC_Network,vmk4,True,169.254.1.2,255.255.255.0,1500,vc01\n",
        ]
        for (tab, csv) in tabs {
            try csv.write(to: dir.appendingPathComponent("RVTools_tab\(tab).csv"), atomically: true, encoding: .utf8)
        }
        return InventoryBuilder.build(try Dataset.load([dir]))
    }
}
