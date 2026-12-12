import Foundation
import Network
import Security
import CryptoKit

/// TLS PSK binds the complete bidirectional TCP stream (including touch)
/// to a previously verified pair. There is no plaintext retry on failure.
enum PairedTransport {
    static let serviceType = "_duostream._tcp"
    static func identity(_ a: String, _ b: String) -> String { [a, b].sorted().joined(separator: ":") }

    /// A port both devices derive from the pair, so a phone paired by QR code can
    /// dial the Mac's address directly when Bonjour discovery is blocked. The Mac
    /// falls back to any free port (Bonjour only) if this one is taken.
    static func directPort(_ a: String, _ b: String) -> UInt16 {
        let digest = SHA256.hash(data: Data(identity(a, b).utf8))
        let value = digest.prefix(2).reduce(0) { ($0 << 8) | UInt16($1) }
        return 50_000 + value % 10_000
    }
    static func streamService(_ identity: String) -> String {
        "Duo-" + SHA256.hash(data: Data(identity.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
    static func endpoint(mac: String, phone: String) -> NWEndpoint {
        .service(name: streamService(identity(mac, phone)), type: serviceType, domain: "local.", interface: nil)
    }

    static func parameters(key: SymmetricKey, identity: String) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let secret = key.withUnsafeBytes { DispatchData(bytes: $0) }
        let label = Data(identity.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(tls.securityProtocolOptions, tls_ciphersuite_t(rawValue: 0x00A8)!)
        sec_protocol_options_set_tls_pre_shared_key_identity_hint(tls.securityProtocolOptions, label as __DispatchData)
        sec_protocol_options_add_pre_shared_key(tls.securityProtocolOptions,
                                                secret as __DispatchData, label as __DispatchData)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: tls, tcp: tcp)
        // Match the low-latency service class already used by cable/legacy
        // streams, without changing routing, interface choice or TLS admission.
        parameters.serviceClass = .interactiveVideo
        // Also reach the peer over Apple peer-to-peer Wi-Fi (AWDL) when the access
        // point isolates clients. TLS-PSK still admits only the paired device.
        parameters.includePeerToPeer = true
        return parameters
    }
}
