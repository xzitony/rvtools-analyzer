import Foundation

/// Which current two-socket Intel server takes over from a host's model, by the vendor's own naming (R740 to R770, DL380
/// Gen10 to Gen12, C240 M5 to M8). Lines without a two-socket Xeon 6 successor get the vendor's nearest rack server or
/// blade, and `note` says what changes.
struct ServerSuccessor: Hashable {
    var server: String
    /// Empty for a direct successor.
    var note = ""
    /// The model isn't one this table knows.
    var isUnknown = false

    static let generic = "Two-socket Xeon 6 server"

    static func of(vendor: String, model: String) -> ServerSuccessor {
        let v = vendor.lowercased(), m = model.lowercased()
        if v.contains("dell") || m.contains("poweredge") { return dell(m) }
        if v.contains("hp") || v.contains("hewlett") || m.contains("proliant") || m.contains("synergy") { return hpe(m) }
        if v.contains("cisco") || m.contains("ucs") { return cisco(m) }
        if v.contains("lenovo") || v.contains("ibm") || m.contains("thinksystem") || m.contains("system x") { return lenovo(m) }
        return unknown
    }

    private static let unknown = ServerSuccessor(server: generic, note: "This model isn't in the successor table; ask the vendor for its current equivalent.", isUnknown: true)
    private static let amd = "An AMD server: the catalog has Intel CPUs only, so it's sized as the Intel model of the same class."
    private static let fourSocket = "A four-socket class server: replaced by two-socket ones with at least its cores. Four-socket Xeon 6 servers exist, but aren't in the catalog."

    private static func dell(_ m: String) -> ServerSuccessor {
        guard let g = regexMatch(m, #"(mx|fc|r|m|c|t|xr|xe)(\d{3,4})"#) else { return unknown }
        let line = g[1], digits = g[2]
        let first = digits.first ?? "0"
        let isAMD = digits.last == "5"
        switch line {
        case "mx":
            return ServerSuccessor(server: "Dell PowerEdge R770", note: "An MX7000 blade. No Xeon 6 sled for the MX7000 is in the table, so it's sized as a rack server, which changes rack space, networking and storage connections. Confirm the MX roadmap with Dell.")
        case "fc", "m", "c":
            return ServerSuccessor(server: "Dell PowerEdge R670", note: "A blade or modular server: sized as a rack server, which changes rack space and networking.")
        case "t":
            return ServerSuccessor(server: "Dell PowerEdge R770", note: "A tower server: sized as a rack server.")
        case "r":
            if first == "8" || first == "9" { return ServerSuccessor(server: "Dell PowerEdge R770", note: isAMD ? amd : fourSocket) }
            let server = ["5", "7"].contains(first) ? "Dell PowerEdge R770" : "Dell PowerEdge R670"
            return ServerSuccessor(server: server, note: isAMD ? amd : "")
        default: return unknown
        }
    }

    private static func hpe(_ m: String) -> ServerSuccessor {
        if m.contains("synergy") {
            return m.contains("660") ? ServerSuccessor(server: "HPE Synergy 480 Gen12", note: fourSocket) : ServerSuccessor(server: "HPE Synergy 480 Gen12")
        }
        guard let g = regexMatch(m, #"(dl|bl|ml|xl)\s?(\d{2,3})"#) else { return unknown }
        let line = g[1], digits = g[2]
        switch line {
        case "bl":
            return ServerSuccessor(server: "HPE Synergy 480 Gen12", note: "A BladeSystem c-Class blade: the current blade needs a Synergy frame, so the enclosure and its networking change too.")
        case "ml": return ServerSuccessor(server: "HPE ProLiant ML350 Gen12")
        case "dl":
            if digits.hasPrefix("5") || digits.hasPrefix("9") { return ServerSuccessor(server: "HPE ProLiant DL380 Gen12", note: fourSocket) }
            let server = digits.hasPrefix("38") || digits.hasPrefix("34") ? "HPE ProLiant DL380 Gen12" : "HPE ProLiant DL360 Gen12"
            return ServerSuccessor(server: server, note: digits.hasSuffix("5") ? amd : "")
        default: return unknown
        }
    }

    private static func cisco(_ m: String) -> ServerSuccessor {
        guard let g = regexMatch(m, #"(b|c|x|-)(\d{3})(c?)"#) else { return unknown }
        let digits = g[2]
        let isX = m.contains("ucsx") || g[1] == "x", isB = !isX && (m.contains("ucsb") || g[1] == "b")
        if digits.hasPrefix("4") {
            return ServerSuccessor(server: isX || isB ? "Cisco UCS X210c M8" : "Cisco UCS C240 M8", note: fourSocket)
        }
        if isX { return ServerSuccessor(server: "Cisco UCS X210c M8", note: digits == "215" ? amd : "") }
        if isB {
            return ServerSuccessor(server: "Cisco UCS X210c M8", note: "A B-Series blade: its UCS 5108 chassis is end of sale, so the X-Series chassis and fabric change too.")
        }
        return ServerSuccessor(server: digits.hasPrefix("24") ? "Cisco UCS C240 M8" : "Cisco UCS C220 M8", note: digits.hasSuffix("5") ? amd : "")
    }

    private static func lenovo(_ m: String) -> ServerSuccessor {
        if let g = regexMatch(m, #"sr(\d)(\d)(\d)"#) {
            if g[1] == "8" || g[1] == "9" { return ServerSuccessor(server: "Lenovo ThinkSystem SR650 V4", note: fourSocket) }
            let twoU = ["5", "6", "9"].contains(g[2])
            return ServerSuccessor(server: twoU ? "Lenovo ThinkSystem SR650 V4" : "Lenovo ThinkSystem SR630 V4", note: g[3] == "5" ? amd : "")
        }
        if m.contains("x3650") { return ServerSuccessor(server: "Lenovo ThinkSystem SR650 V4") }
        if m.contains("x3550") { return ServerSuccessor(server: "Lenovo ThinkSystem SR630 V4") }
        if regexMatch(m, #"(sn\d{3}|x240|x440|flex)"#) != nil {
            return ServerSuccessor(server: "Lenovo ThinkSystem SR630 V4", note: "A Flex System blade: sized as a rack server, which changes rack space and networking.")
        }
        return unknown
    }
}
