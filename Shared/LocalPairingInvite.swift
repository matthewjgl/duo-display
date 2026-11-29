import Foundation
import Network

/// A QR code for nearby pairing that names the Mac's network addresses, so the
/// iPhone can reach the pairing listener when Bonjour discovery is blocked.
/// It carries no secret: both screens still show a matching code to approve.
struct LocalPairingInvite: Equatable {
    static let maxHosts = 4
    let name: String
    let port: UInt16
    /// Numeric IP literals only, best first.
    let hosts: [String]

    init?(name: String, port: UInt16, hosts: [String]) {
        let valid = hosts.filter { IPv4Address($0) != nil || IPv6Address($0) != nil }
        guard port > 0, !valid.isEmpty else { return nil }
        self.name = String(name.prefix(64))
        self.port = port
        self.hosts = Array(valid.prefix(Self.maxHosts))
    }

    init?(_ text: String) {
        guard let parts = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme == "sideextend", parts.host == "pair-local" else { return nil }
        let items = Dictionary((parts.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        guard items["v"] == "1", let port = items["p"].flatMap(UInt16.init),
              let hosts = items["h"]?.split(separator: ",").map(String.init) else { return nil }
        self.init(name: items["n"] ?? "Mac", port: port, hosts: hosts)
    }

    var text: String {
        var parts = URLComponents()
        parts.scheme = "sideextend"; parts.host = "pair-local"
        parts.queryItems = [.init(name: "v", value: "1"), .init(name: "n", value: name),
                            .init(name: "p", value: String(port)), .init(name: "h", value: hosts.joined(separator: ","))]
        return parts.string ?? ""
    }

    /// The address to try first: one on the same IPv4 /24 as this device, else the Mac's first choice.
    func preferredHost(localAddresses: [String]) -> String {
        let prefixes = Set(localAddresses.compactMap(Self.subnet24))
        return hosts.first { Self.subnet24($0).map(prefixes.contains) == true } ?? hosts[0]
    }

    /// Turns "host:port" / "[v6]:port" candidates into bare hosts, IPv4 first
    /// because home Wi-Fi pairing almost always runs over IPv4.
    static func hosts(fromCandidates candidates: [String]) -> [String] {
        let hosts = candidates.compactMap { entry -> String? in
            if entry.hasPrefix("["), let end = entry.firstIndex(of: "]") {
                return String(entry[entry.index(after: entry.startIndex)..<end])
            }
            return entry.split(separator: ":").first.map(String.init)
        }
        return hosts.filter { IPv4Address($0) != nil } + hosts.filter { IPv4Address($0) == nil }
    }

    private static func subnet24(_ address: String) -> String? {
        guard IPv4Address(address) != nil else { return nil }
        return address.split(separator: ".").prefix(3).joined(separator: ".")
    }
}
