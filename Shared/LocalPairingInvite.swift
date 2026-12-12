import Foundation
import Network
import CryptoKit

/// An invitation for nearby pairing that names the Mac's network addresses, so the
/// iPhone can reach the pairing listener when Bonjour discovery is blocked.
/// It carries no secret: both screens still show a matching code to approve.
struct LocalPairingInvite: Equatable {
    static let maxHosts = 4
    let name: String
    let port: UInt16
    /// Numeric IP literals only, best first.
    let hosts: [String]

    struct NearbyService: Equatable {
        let name: String
        let macID: String

        init?(name: String, macID: String) {
            guard !name.isEmpty, name.utf8.count <= 63, !macID.isEmpty, macID.utf8.count <= 256 else { return nil }
            self.name = name
            self.macID = macID
        }
    }

    let nearbyService: NearbyService?

    init?(name: String, port: UInt16, hosts: [String], nearbyService: NearbyService? = nil) {
        let valid = hosts.filter { IPv4Address($0) != nil || IPv6Address($0) != nil }
        guard port > 0, !valid.isEmpty else { return nil }
        self.name = String(name.prefix(64))
        self.port = port
        self.hosts = Array(valid.prefix(Self.maxHosts))
        self.nearbyService = nearbyService
    }

    init?(_ text: String) {
        guard let parts = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme == "sideextend", parts.host == "pair-local" else { return nil }
        let items = Dictionary((parts.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        guard items["v"] == "1", let port = items["p"].flatMap(UInt16.init),
              let hosts = items["h"]?.split(separator: ",").map(String.init) else { return nil }
        var service: NearbyService?
        if items["s"] != nil || items["id"] != nil {
            guard let name = items["s"], let macID = items["id"],
                  let parsed = NearbyService(name: name, macID: macID) else { return nil }
            service = parsed
        }
        self.init(name: items["n"] ?? "Mac", port: port, hosts: hosts, nearbyService: service)
    }

    var text: String {
        var parts = URLComponents()
        parts.scheme = "sideextend"; parts.host = "pair-local"
        parts.queryItems = [.init(name: "v", value: "1"), .init(name: "n", value: name),
                            .init(name: "p", value: String(port)), .init(name: "h", value: hosts.joined(separator: ","))]
        if let nearbyService {
            parts.queryItems?.append(contentsOf: [.init(name: "s", value: nearbyService.name),
                                                .init(name: "id", value: nearbyService.macID)])
        }
        return parts.string ?? ""
    }

    /// The code encodes one IP address, the listener port and a typing checksum.
    /// The exchange still identifies the Mac and requires matching-code approval.
    var manualCode: String {
        let host = hosts[0]
        let address = IPv4Address(host)?.rawValue ?? IPv6Address(host)!.rawValue
        var bytes = Array(address) + [UInt8(port >> 8), UInt8(truncatingIfNeeded: port)]
        bytes.append(Self.manualChecksum(bytes))
        var code: [UInt8] = []
        var bits = 0
        var buffer = 0
        for byte in bytes {
            buffer = (buffer << 8) | Int(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                code.append(Self.manualAlphabet[(buffer >> bits) & 31])
            }
            buffer &= (1 << bits) - 1
        }
        if bits > 0 { code.append(Self.manualAlphabet[buffer << (5 - bits)]) }
        return stride(from: 0, to: code.count, by: 4).map { start in
            String(decoding: code[start..<min(start + 4, code.count)], as: UTF8.self)
        }.joined(separator: "-")
    }

    init?(manualCode: String) {
        guard manualCode.utf8.count <= 128, manualCode.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        let characters = manualCode.uppercased().utf8.filter { ![9, 10, 13, 32, 45].contains($0) }
        guard characters.count == 12 || characters.count == 31 else { return nil }
        var bytes: [UInt8] = []
        var bits = 0
        var buffer = 0
        for character in characters {
            let normalized: UInt8
            switch character {
            case 79: normalized = 48             // O, 0
            case 73, 76: normalized = 49         // I, L, 1
            default: normalized = character
            }
            guard let index = Self.manualAlphabet.firstIndex(of: normalized) else { return nil }
            buffer = (buffer << 5) | index
            bits += 5
            if bits >= 8 {
                bits -= 8
                bytes.append(UInt8(buffer >> bits))
                buffer &= (1 << bits) - 1
            }
        }
        guard buffer == 0, let checksum = bytes.popLast(), checksum == Self.manualChecksum(bytes) else { return nil }
        let port = UInt16(bytes[bytes.count - 2]) << 8 | UInt16(bytes[bytes.count - 1])
        let address = Data(bytes.dropLast(2))
        guard let host = IPv4Address(address)?.debugDescription ?? IPv6Address(address)?.debugDescription else { return nil }
        self.init(name: "Mac", port: port, hosts: [host])
    }

    private static let manualAlphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8)

    private static func manualChecksum(_ bytes: [UInt8]) -> UInt8 {
        Data(SHA256.hash(data: Data(bytes)))[0]
    }

    /// The address to try first: one on the same IPv4 /24 as this device, else the Mac's first choice.
    func preferredHost(localAddresses: [String]) -> String {
        let prefixes = Set(localAddresses.compactMap(Self.subnet24))
        return hosts.first { Self.subnet24($0).map(prefixes.contains) == true } ?? hosts[0]
    }

    /// Prefer a usable LAN address over a self-assigned link-local IPv4 address.
    static func hosts(fromCandidates candidates: [String]) -> [String] {
        let hosts = candidates.compactMap { entry -> String? in
            if entry.hasPrefix("["), let end = entry.firstIndex(of: "]") {
                return String(entry[entry.index(after: entry.startIndex)..<end])
            }
            return entry.split(separator: ":").first.map(String.init)
        }
        return hosts.compactMap { host in
            addressRank(host).map { (host: host, rank: $0) }
        }.sorted { $0.rank < $1.rank }.map(\.host)
    }

    /// Rank addresses on a broadcast-capable LAN before applying the QR size limit.
    /// Scoped IPv6 addresses identify an interface on this device only.
    static func addressRank(_ host: String) -> Int? {
        if let v4 = IPv4Address(host) {
            let first = v4.rawValue[0]
            guard first > 0, first < 224, !v4.isLoopback else { return nil }
            return v4.isLinkLocal ? 3 : 0
        }
        guard !host.contains("%"), let v6 = IPv6Address(host), let prefix = v6.rawValue.first else { return nil }
        if prefix & 0xfe == 0xfc { return 1 } // IPv6 unique-local address
        return prefix & 0xe0 == 0x20 ? 2 : nil // global unicast
    }

    private static func subnet24(_ address: String) -> String? {
        guard IPv4Address(address) != nil else { return nil }
        return address.split(separator: ".").prefix(3).joined(separator: ".")
    }
}
