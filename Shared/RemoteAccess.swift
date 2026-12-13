// Remote Control: cross-network access to an already-paired Mac.
//
// Authorization never comes from the network service. A rendezvous service only
// forwards opaque, sealed messages between pseudonymous routes, and the relay
// only splices bytes between two outbound TCP legs. Every video/input byte runs
// inside an end-to-end TLS 1.2 ECDHE-PSK session (RFC 7905, forward secrecy)
// keyed from the existing pairing key, with a purpose label separate from the
// local-network transport so a LAN session can never be replayed as remote (or
// the reverse). See PROTOCOL.md "Remote Control".
//
// Platform-neutral (Mac sender, iOS app, Mac test bundle). Foundation, CryptoKit
// and Network only.

import Foundation
import Network
import CryptoKit

enum RemoteCableControl {
    static let port = NWEndpoint.Port(rawValue: 9967)!
    static let freshness: TimeInterval = 4

    static func keys(_ pairingKey: SymmetricKey) -> RemoteAccess.Keys {
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: pairingKey,
            info: Data("SideExtend cable control v1".utf8), outputByteCount: 32)
        return RemoteAccess.Keys(pairingKey: key)
    }

    static func streamPort(_ candidates: [String]) -> UInt16? {
        guard candidates.count == 1, let port = UInt16(candidates[0]),
              port > 0, port != Self.port.rawValue, String(port) == candidates[0] else { return nil }
        return port
    }

    struct Intent {
        let peer: String
        let nonce: Data
        let port: UInt16
    }

    /// The caller supplies an OS-trusted USB socket. Until both proofs finish,
    /// a status poll cannot reserve a stream or provide a video port.
    @MainActor
    static func poll(on connection: NWConnection, mac: String, key lookup: (String) -> SymmetricKey?,
                     availability: (String) -> String?) async throws -> Intent? {
        try await TrustedConnections.send(["mac": mac], on: connection)
        let greeting = try await TrustedConnections.read(connection)
        guard let peer = greeting["phone"] as? String, let key = lookup(peer),
              let challenge = (greeting["challenge"] as? String).flatMap({ Data(base64Encoded: $0) }),
              challenge.count == 16 else { return nil }
        let keys = keys(key)
        let unavailable = availability(peer)
        let status = RemoteSignal(kind: .probe, from: mac, to: peer, nonce: RemoteSignal.freshNonce(),
                                  timestamp: Date().timeIntervalSince1970, reason: unavailable, replyTo: challenge,
                                  macLocked: unavailable == RemoteAccess.macLockedReason ? true : nil)
        try await TrustedConnections.send(["proof": status.seal(keys: keys, route: keys.phoneRoute)], on: connection)
        let proof = try await TrustedConnections.read(connection)
        var replay = RemoteReplayGuard()
        guard !Task.isCancelled, status.reason == nil, let current = lookup(peer), TrustedConnections.sameKey(current, key),
              let sealed = proof["proof"] as? String,
              let reply = try? RemoteSignal.open(sealed, keys: keys, route: keys.macRoute,
                                                 expectFrom: peer, expectTo: mac, replay: &replay),
              reply.kind == .probeOK, reply.replyTo == status.nonce, let port = streamPort(reply.candidates) else { return nil }
        return .init(peer: peer, nonce: reply.nonce, port: port)
    }
}

enum RemoteAccess {
    enum Mode: String {
        case desktop = "remote"
        case secondDisplay = "remote-extend"
        case trackpad = "remote-trackpad"
    }
    /// Wire `session` value carried in hello/welcome for a remote session.
    static let sessionValue = "remote"
    static let signalVersion = 1
    /// Clock skew / delivery window for a sealed signal.
    static let signalLifetime: TimeInterval = 60
    static let reconnectTimeout: TimeInterval = 30
    enum Failure: Error { case missingSession }
    static let serverDefaultsKey = "duo.remote.server.v1"
    static let macEnabledKey = "duo.remote.macEnabled.v1"
    static let requireTailscaleKey = "sideextend.remote.requireTailscale.v1"
    static let tailscalePostQuantumMinimumVersion = "1.106.3"
    /// Structured human-readable reason paired with `macLocked = true` on the wire.
    static let macLockedReason = "The Mac is locked. Unlock it at the Mac, then try again."

    static func isTailscaleAddress(_ address: String) -> Bool {
        guard !address.contains("%") else { return false }
        if let ipv4 = IPv4Address(address) {
            return ipv4.rawValue[0] == 100 && ipv4.rawValue[1] & 0xc0 == 0x40
        }
        if let ipv6 = IPv6Address(address) {
            return ipv6.rawValue.starts(with: [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0])
        }
        return false
    }

    /// Keys derived from a pairing key, one per purpose. The pairing key itself
    /// never leaves Keychain and is never used directly on the internet path.
    struct Keys {
        let transport: SymmetricKey
        let signal: SymmetricKey
        let route: SymmetricKey
        init(pairingKey: SymmetricKey) {
            func derive(_ info: String) -> SymmetricKey {
                HKDF<SHA256>.deriveKey(inputKeyMaterial: pairingKey, salt: Data("SideExtend remote v1".utf8),
                                       info: Data(info.utf8), outputByteCount: 32)
            }
            transport = derive("transport"); signal = derive("signal"); route = derive("route")
        }
        /// Pseudonymous mailbox names. Stable per pair, unlinkable to device IDs.
        var macRoute: String { Self.hex(HMAC<SHA256>.authenticationCode(for: Data("mac".utf8), using: route), 16) }
        var phoneRoute: String { Self.hex(HMAC<SHA256>.authenticationCode(for: Data("phone".utf8), using: route), 16) }
        /// One relay rendezvous tag per session nonce.
        func relayTag(nonce: Data) -> String {
            Self.hex(HMAC<SHA256>.authenticationCode(for: Data("relay".utf8) + nonce, using: signal), 16)
        }
        static func hex<D: Sequence>(_ bytes: D, _ count: Int) -> String where D.Element == UInt8 {
            bytes.prefix(count).map { String(format: "%02x", $0) }.joined()
        }
    }

    /// TLS 1.2 TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256 ONLY. No PSK-only
    /// suite is offered, so neither side can be downgraded to a suite without
    /// ephemeral key agreement. (Network.framework does not support TLS 1.3
    /// external PSK; verified on loopback 2026-11-16.)
    static let cipherSuite: UInt16 = 0xCCAC
    /// `session` is the 16-byte nonce of the CURRENT connect attempt. The PSK and
    /// its identity are derived from it, so a stream (video/input/control) can only
    /// authenticate for the attempt both sides agreed on; any other attempt's
    /// stream fails the TLS handshake.
    static func sessionKey(pairingKey: SymmetricKey, session: Data, mode: Mode = .desktop) -> SymmetricKey {
        let purpose: String
        switch mode {
        case .desktop: purpose = "SideExtend remote session v1"
        case .secondDisplay: purpose = "SideExtend remote extend session v1"
        case .trackpad: purpose = "SideExtend remote trackpad session v1"
        }
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: Keys(pairingKey: pairingKey).transport, salt: session,
                               info: Data(purpose.utf8), outputByteCount: 32)
    }
    static func transportParameters(pairingKey: SymmetricKey, identity: String, session: Data,
                                    mode: Mode = .desktop) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let secret = sessionKey(pairingKey: pairingKey, session: session, mode: mode).withUnsafeBytes { DispatchData(bytes: $0) }
        let label = Data((mode.rawValue + "-v1:" + identity + ":" + Keys.hex(session, session.count)).utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(tls.securityProtocolOptions, tls_ciphersuite_t(rawValue: cipherSuite)!)
        sec_protocol_options_set_tls_pre_shared_key_identity_hint(tls.securityProtocolOptions, label as __DispatchData)
        sec_protocol_options_add_pre_shared_key(tls.securityProtocolOptions, secret as __DispatchData, label as __DispatchData)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.serviceClass = .interactiveVideo
        // Reach the peer over AWDL when the access point isolates clients, as
        // PairedTransport does. TLS-PSK still admits only the paired device.
        parameters.includePeerToPeer = true
        return parameters
    }

    static func lowLatencyTCPParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.serviceClass = .interactiveVideo
        return parameters
    }

    static func localStreamServiceName(session: Data) -> String {
        PairedTransport.streamService("remote:" + Keys.hex(session, session.count))
    }

    /// The peer can offer a Bonjour rendezvous for the negotiated stream. The
    /// name is derived from the session and the dial still authenticates TLS.
    static func localStreamEndpoint(peer: NWEndpoint, session: Data, advertised: Bool,
                                    interfaceName: String?) -> NWEndpoint {
        guard advertised, let interfaceName,
              interfaceName.hasPrefix("awdl") || interfaceName.hasPrefix("llw") else { return peer }
        return .service(name: localStreamServiceName(session: session),
                        type: PairedTransport.serviceType, domain: "local.", interface: nil)
    }

    /// Rendezvous/relay service location. Not a secret and not authorization.
    struct Server: Equatable, Codable {
        let host: String
        let port: UInt16
        let webSocketURL: URL?
        var endpoint: NWEndpoint {
            if let webSocketURL { return .url(webSocketURL) }
            return .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!)
        }
        init?(host: String, port: UInt16) {
            self.init(host: host, port: port, webSocketURL: nil)
        }
        private init?(host: String, port: UInt16, webSocketURL: URL?) {
            let trimmed = host.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, trimmed.utf8.count <= 253, port > 0,
                  trimmed.allSatisfy({ $0.isLetter || $0.isNumber || ".-:".contains($0) }) else { return nil }
            self.host = trimmed; self.port = port; self.webSocketURL = webSocketURL
        }
        init?(_ text: String) {
            if text.contains("://") {
                guard let parts = URLComponents(string: text), let host = parts.host,
                      parts.scheme == "wss" || (parts.scheme == "ws" && Self.loopback(host)),
                      parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
                      parts.percentEncodedPath == "/v1/relay", let url = parts.url,
                      let port = UInt16(exactly: parts.port ?? (parts.scheme == "wss" ? 443 : 80)) else { return nil }
                let address = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
                self.init(host: address, port: port, webSocketURL: url)
                return
            }
            guard let colon = text.lastIndex(of: ":"), let port = UInt16(text[text.index(after: colon)...]) else { return nil }
            var host = String(text[..<colon])
            if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
            self.init(host: host, port: port)
        }
        var text: String { webSocketURL?.absoluteString ?? (host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)") }
        /// Only a loopback test service may be reached without outer TLS.
        var isLoopback: Bool { Self.loopback(host) }
        private static func loopback(_ host: String) -> Bool {
            ["127.0.0.1", "::1", "[::1]", "localhost"].contains(host.lowercased())
        }
        /// Outer transport to the rendezvous/relay. Public servers: standard TLS with
        /// the system trust store and hostname validation (SNI = host); there is no
        /// plaintext or unvalidated fallback. This protects route registration and
        /// relay tags in transit; the INNER attempt-bound ECDHE-PSK session still runs
        /// end to end inside, so the service never sees screen or input plaintext.
        func outerParameters(keepalive: Bool = false) -> NWParameters {
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            if keepalive { tcp.enableKeepalive = true; tcp.keepaliveIdle = 25 }
            let tls: NWProtocolTLS.Options?
            if webSocketURL?.scheme == "wss" || (webSocketURL == nil && !isLoopback) {
                let options = NWProtocolTLS.Options()
                sec_protocol_options_set_min_tls_protocol_version(options.securityProtocolOptions, .TLSv12)
                sec_protocol_options_set_tls_server_name(options.securityProtocolOptions, host)
                tls = options
            } else { tls = nil }
            let parameters = NWParameters(tls: tls, tcp: tcp)
            if webSocketURL != nil {
                let webSocket = NWProtocolWebSocket.Options()
                webSocket.autoReplyPing = true
                webSocket.maximumMessageSize = RemoteSplice.chunk
                parameters.defaultProtocolStack.applicationProtocols.insert(webSocket, at: 0)
            }
            return parameters
        }
        func connect(keepalive: Bool = false) -> RemoteByteChannel {
            RemoteByteChannel(NWConnection(to: endpoint, using: outerParameters(keepalive: keepalive)),
                              webSocket: webSocketURL != nil)
        }
        static func bundledRelay(in bundle: Bundle = .main) -> Server? {
            guard let address = bundle.object(forInfoDictionaryKey: "SideExtendRemoteRelay") as? String,
                  let relay = Server(address), !relay.isLoopback else { return nil }
            return relay
        }
    }
}

// MARK: - Sealed signalling

/// What travels through the rendezvous mailbox. The service sees only the route
/// and an AEAD box; contents (identities, nonces, addresses) are confidential
/// and authenticated with a pair-derived key.
struct RemoteSignal: Equatable {
    /// `probe`/`probeOK`: an already-paired phone verifies, with its EXISTING key,
    /// that the Mac on a newly scanned relay holds the same key (no session starts).
    /// `preview`: the phone asks the Mac to carry one authenticated screen-preview
    /// exchange (`widgetSnapshotV1` over the pairing's TLS-PSK) through the relay.
    enum Kind: String {
        case connect, extend, trackpad, accepted, declined, probe, probeOK, preview

        init(mode: RemoteAccess.Mode) {
            switch mode {
            case .desktop: self = .connect
            case .secondDisplay: self = .extend
            case .trackpad: self = .trackpad
            }
        }

        var requestedMode: RemoteAccess.Mode? {
            switch self {
            case .connect: return .desktop
            case .extend: return .secondDisplay
            case .trackpad: return .trackpad
            case .accepted, .declined, .probe, .probeOK, .preview: return nil
            }
        }

        /// Sent by the phone to start something; every other kind answers one.
        var isRequest: Bool { requestedMode != nil || self == .probe || self == .preview }
    }
    var kind: Kind
    var from: String
    var to: String
    var nonce: Data
    var timestamp: TimeInterval
    /// Direct-path candidates (host:port) offered by the phone; may be empty.
    var candidates: [String] = []
    var reason: String?
    /// accepted/declined: the nonce of the connect request being answered.
    var replyTo: Data?
    var supportsSecondDisplay: Bool? = nil
    var supportsTrackpad: Bool? = nil
    /// probeOK: the Mac answers `preview` requests.
    var supportsPreview: Bool? = nil
    var requiresTailscale = false
    /// declined / probeOK / USB probe: true when the paired Mac's user session is currently locked.
    var macLocked: Bool? = nil
    /// probeOK: the Mac's private LAN addresses. The phone only tries them on
    /// Wi-Fi with the paired TLS check, so Wi-Fi / LAN works without Bonjour.
    var lanAddresses: [String] = []
    /// probeOK: this phone's paired listener port on the Mac, when known.
    var lanPort: UInt16? = nil

    enum Failure: Error, Equatable { case malformed, wrongKeyOrRoute, expired, replayed, wrongPeer }

    func seal(keys: RemoteAccess.Keys, route: String) throws -> String {
        var object: [String: Any] = ["v": RemoteAccess.signalVersion, "k": kind.rawValue, "f": from, "t": to,
                                     "n": nonce.base64EncodedString(), "ts": timestamp]
        if !candidates.isEmpty { object["c"] = Array(candidates.prefix(8)) }
        if let reason { object["r"] = String(reason.prefix(200)) }
        if let replyTo { object["q"] = replyTo.base64EncodedString() }
        if let supportsSecondDisplay { object["e"] = supportsSecondDisplay }
        if let supportsTrackpad { object["pad"] = supportsTrackpad }
        if let supportsPreview { object["snap"] = supportsPreview }
        if requiresTailscale { object["tailscale"] = true }
        if let macLocked { object["macLocked"] = macLocked }
        let lan = PairingDiscovery.addressHints(from: lanAddresses)
        if !lan.isEmpty { object["lan"] = lan }
        if let lanPort, lanPort > 0 { object["lanPort"] = Int(lanPort) }
        let plain = try JSONSerialization.data(withJSONObject: object)
        let box = try ChaChaPoly.seal(plain, using: keys.signal, authenticating: Self.aad(route))
        return box.combined.base64EncodedString()
    }

    /// Opens and validates freshness, replay and the expected peers.
    static func open(_ text: String, keys: RemoteAccess.Keys, route: String, expectFrom: String, expectTo: String,
                     replay: inout RemoteReplayGuard, now: TimeInterval = Date().timeIntervalSince1970) throws -> RemoteSignal {
        guard text.utf8.count <= 8192, let combined = Data(base64Encoded: text) else { throw Failure.malformed }
        let plain: Data
        do { plain = try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: combined), using: keys.signal, authenticating: aad(route)) }
        catch { throw Failure.wrongKeyOrRoute }
        guard let o = try? JSONSerialization.jsonObject(with: plain) as? [String: Any],
              o["v"] as? Int == RemoteAccess.signalVersion,
              let kind = (o["k"] as? String).flatMap(Kind.init), let from = o["f"] as? String, let to = o["t"] as? String,
              let nonce = (o["n"] as? String).flatMap({ Data(base64Encoded: $0) }), nonce.count == 16,
              let ts = o["ts"] as? Double, ts.isFinite else { throw Failure.malformed }
        guard from == expectFrom, to == expectTo else { throw Failure.wrongPeer }
        guard abs(now - ts) <= RemoteAccess.signalLifetime else { throw Failure.expired }
        guard replay.admit(nonce, now: now) else { throw Failure.replayed }
        let candidates = (o["c"] as? [String] ?? []).prefix(8).filter { $0.utf8.count <= 64 }
        let replyTo = (o["q"] as? String).flatMap { Data(base64Encoded: $0) }
        if !kind.isRequest { guard replyTo?.count == 16 else { throw Failure.malformed } }
        return RemoteSignal(kind: kind, from: from, to: to, nonce: nonce, timestamp: ts,
                            candidates: Array(candidates), reason: o["r"] as? String, replyTo: replyTo,
                            supportsSecondDisplay: o["e"] as? Bool, supportsTrackpad: o["pad"] as? Bool,
                            supportsPreview: o["snap"] as? Bool,
                            requiresTailscale: o["tailscale"] as? Bool == true,
                            macLocked: o["macLocked"] as? Bool,
                            lanAddresses: PairingDiscovery.addressHints(from: (o["lan"] as? [String] ?? []).filter { $0.utf8.count <= 64 }),
                            lanPort: (o["lanPort"] as? Int).flatMap { (1...65535).contains($0) ? UInt16($0) : nil })
    }

    static func aad(_ route: String) -> Data { Data("SideExtend signal v1\0".utf8) + Data(route.utf8) }
    static func freshNonce() -> Data { SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) } }
}

/// Remembers nonces for twice the signal lifetime; bounded memory.
struct RemoteReplayGuard {
    private var seen: [Data: TimeInterval] = [:]
    let capacity: Int
    init(capacity: Int = 4096) { self.capacity = capacity }
    mutating func admit(_ nonce: Data, now: TimeInterval) -> Bool {
        seen = seen.filter { now - $0.value <= RemoteAccess.signalLifetime * 2 }
        guard seen[nonce] == nil, seen.count < capacity else { return false }
        seen[nonce] = now
        return true
    }
}

// MARK: - QR invitation (account-free first pairing)

/// Shown by the Mac as a QR code. It carries the Mac's pairing-v2 COMMITMENT,
/// so a phone that scanned it rejects any other key the network presents: the
/// rendezvous/relay cannot substitute itself. The secret only locates the
/// invitation and expires; it never authorizes on its own — both devices still
/// show the derived code and the Mac user must explicitly approve.
struct RemoteInvitation: Equatable {
    static let scheme = "sideextend"
    static let lifetime: TimeInterval = 300
    let macID: String
    let macName: String
    let server: RemoteAccess.Server
    let invitation: Data       // 16 random bytes: mailbox/relay locator
    let commitment: Data       // SHA-256 of the Mac's pairing-v2 opening
    let expires: TimeInterval

    enum Failure: Error, Equatable { case malformed, expired, unsupported }

    var url: URL {
        var c = URLComponents()
        c.scheme = Self.scheme; c.host = "pair"
        c.queryItems = [.init(name: "v", value: server.webSocketURL == nil ? "1" : "2"), .init(name: "m", value: macID), .init(name: "n", value: macName),
                        .init(name: "s", value: server.text), .init(name: "i", value: Self.b64(invitation)),
                        .init(name: "c", value: Self.b64(commitment)), .init(name: "e", value: String(Int(expires)))]
        return c.url!
    }

    static func parse(_ text: String, now: TimeInterval = Date().timeIntervalSince1970) throws -> RemoteInvitation {
        guard text.utf8.count <= 2048, let c = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              c.scheme == scheme, c.host == "pair" else { throw Failure.malformed }
        func q(_ n: String) -> String? { c.queryItems?.first { $0.name == n }?.value }
        let version = q("v")
        guard version == "1" || version == "2" else { throw Failure.unsupported }
        guard let mac = q("m"), !mac.isEmpty, mac.utf8.count <= 256,
              let name = q("n"), let server = q("s").flatMap(RemoteAccess.Server.init),
              let inv = q("i").flatMap(unb64), inv.count == 16,
              let com = q("c").flatMap(unb64), com.count == 32,
              let exp = q("e").flatMap(Double.init) else { throw Failure.malformed }
        guard (server.webSocketURL != nil) == (version == "2") else { throw Failure.malformed }
        guard now <= exp, exp - now <= lifetime + 5 else { throw Failure.expired }
        return RemoteInvitation(macID: mac, macName: PairingV2.displayName(name), server: server,
                                invitation: inv, commitment: com, expires: exp)
    }

    /// Mailbox where the Mac waits for this invitation; relay tag for the exchange.
    var mailbox: String { RemoteAccess.Keys.hex(SHA256.hash(data: Data("SideExtend invite mailbox\0".utf8) + invitation), 16) }
    var relayTag: String { RemoteAccess.Keys.hex(SHA256.hash(data: Data("SideExtend invite relay\0".utf8) + invitation), 16) }

    static func b64(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    static func unb64(_ s: String) -> Data? {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        return Data(base64Encoded: t)
    }
}

// MARK: - Rendezvous/relay client

/// Line protocol shared with tools/remote-relay (RemoteRelayCore.swift):
///   signalling:  "SXS1 <ownRoute>\n" -> "REG <ownRoute>\n"; then "SEND <route> <b64>\n" up, "MSG <b64>\n" down
///   relay:       "SXR1 <tag> <role>\n" -> "OK\n" once both roles arrive -> raw byte splice
enum RemoteWire {
    static let maxLine = 12 * 1024
    static func validToken(_ s: String) -> Bool {
        (8...64).contains(s.utf8.count) && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

/// The same relay byte stream can travel directly over TLS or in bounded binary
/// WebSocket messages. Neither carrier changes authentication or the inner TLS.
struct RemoteByteChannel {
    let connection: NWConnection
    let webSocket: Bool

    init(_ connection: NWConnection, webSocket: Bool = false) {
        self.connection = connection
        self.webSocket = webSocket
    }

    func send(_ data: Data, completion: @escaping @Sendable (NWError?) -> Void) {
        if webSocket {
            let context = NWConnection.ContentContext(identifier: "relay-data",
                metadata: [NWProtocolWebSocket.Metadata(opcode: .binary)])
            connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed(completion))
        } else {
            connection.send(content: data, completion: .contentProcessed(completion))
        }
    }

    func receive(maximumLength: Int, completion: @escaping @Sendable (Data?, Bool, NWError?) -> Void) {
        if webSocket {
            connection.receiveMessage { data, context, _, error in
                let opcode = (context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata)?.opcode
                if let error { completion(nil, true, error); return }
                switch opcode {
                case .binary: completion(data, false, nil)
                case .ping, .pong: receive(maximumLength: maximumLength, completion: completion)
                default: completion(nil, true, nil)
                }
            }
        } else {
            connection.receive(minimumIncompleteLength: 1, maximumLength: maximumLength) { data, _, done, error in
                completion(data, done, error)
            }
        }
    }
}

/// Persistent mailbox connection. Callback properties and registration state
/// are owned by the main queue; the receive buffer is owned by the socket queue.
final class RemoteMailbox: @unchecked Sendable {
    private let channel: RemoteByteChannel
    private var connection: NWConnection { channel.connection }
    private var buffer = Data()
    private let queue = DispatchQueue(label: "SideExtend.remote-mailbox")
    var onMessage: ((String) -> Void)?
    var onState: ((NWConnection.State) -> Void)?
    /// The service confirmed this mailbox ("REG <route>"); only then can mail arrive.
    var onRegistered: (() -> Void)?
    /// The service had no mailbox for a route we sent to (peer offline/not yet registered).
    var onNoRoute: ((String) -> Void)?
    private(set) var registered = false
    private var pendingHeartbeat: String?
    var isAwaitingHeartbeat: Bool { pendingHeartbeat != nil }
    let route: String

    init(server: RemoteAccess.Server, route: String) {
        self.route = route
        channel = server.connect(keepalive: true)
    }
    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .ready = state { self.write("SXS1 \(self.route)\n"); self.read() }
            DispatchQueue.main.async { self.onState?(state) }
        }
        connection.start(queue: queue)
    }
    func send(to route: String, _ payload: String) {
        guard RemoteWire.validToken(route), !payload.contains("\n") else { return }
        write("SEND \(route) \(payload)\n")
    }
    /// Echo through the existing relay protocol so a working TLS socket alone
    /// cannot pass the check. The token never carries peer or session data.
    func sendHeartbeat() {
        let token = "heartbeat:" + RemoteSignal.freshNonce().base64EncodedString()
        pendingHeartbeat = token
        send(to: route, token)
    }
    func cancel() { onMessage = nil; onState = nil; onRegistered = nil; onNoRoute = nil; connection.cancel() }
    private func write(_ line: String) { channel.send(Data(line.utf8)) { _ in } }
    private func read() {
        channel.receive(maximumLength: 16384) { [weak self] data, done, error in
            guard let self else { return }
            if let data { self.buffer.append(data) }
            while let nl = self.buffer.firstIndex(of: 10) {
                guard nl - self.buffer.startIndex <= RemoteWire.maxLine else { self.connection.cancel(); return }
                let line = String(decoding: self.buffer[self.buffer.startIndex..<nl], as: UTF8.self)
                self.buffer = Data(self.buffer[self.buffer.index(after: nl)...])
                if line.hasPrefix("MSG ") {
                    let payload = String(line.dropFirst(4))
                    DispatchQueue.main.async {
                        if payload.hasPrefix("heartbeat:") {
                            if self.pendingHeartbeat == payload { self.pendingHeartbeat = nil }
                        } else { self.onMessage?(payload) }
                    }
                } else if line == "REG \(self.route)" {
                    DispatchQueue.main.async { self.registered = true; self.onRegistered?() }
                } else if line.hasPrefix("NOROUTE ") {
                    let route = String(line.dropFirst(8))
                    DispatchQueue.main.async { self.onNoRoute?(route) }
                }
            }
            if self.buffer.count > RemoteWire.maxLine { self.connection.cancel(); return }
            // EOF/error: close so the owner sees .cancelled and reopens (service restart).
            if done || error != nil { self.connection.cancel(); return }
            self.read()
        }
    }
}

/// One isolated registration using a throwaway route. A TCP/TLS connection by
/// itself is insufficient: a valid `REG` reply proves this is a SideExtend relay.
@MainActor
final class RemoteRelayProbe {
    private let mailbox: RemoteMailbox
    private var deadline: Task<Void, Never>?
    private var onResult: ((Bool) -> Void)?

    init(server: RemoteAccess.Server) {
        let route = RemoteSignal.freshNonce().map { String(format: "%02x", $0) }.joined()
        mailbox = RemoteMailbox(server: server, route: route)
    }

    func start(timeout: TimeInterval = 5, onResult: @escaping (Bool) -> Void) {
        self.onResult = onResult
        mailbox.onRegistered = { [weak self] in self?.finish(true) }
        mailbox.onState = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.finish(false)
            default: break
            }
        }
        deadline = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)) } catch { return }
            self?.finish(false)
        }
        mailbox.start()
    }

    func cancel() {
        onResult = nil
        deadline?.cancel(); deadline = nil
        mailbox.cancel()
    }

    private func finish(_ reachable: Bool) {
        let report = onResult
        cancel()
        report?(reachable)
    }
}

/// Joins one outbound relay leg (or a direct TCP path) to a local connection and
/// copies bytes both ways. Never inspects or terminates the TLS it carries.
/// Mutable state is initialized before startup and then owned by `queue`.
final class RemoteSplice: @unchecked Sendable {
    enum Role: String { case mac, phone }
    private let queue = DispatchQueue(label: "SideExtend.remote-splice")
    private var legs: [NWConnection] = []
    private var finished = false
    /// Callbacks are fixed at construction, BEFORE any socket starts, and delivered
    /// on the main queue exactly once each (joined at most once, end exactly once).
    /// They receive the splice so owners can check identity without late registration.
    typealias EndHandler = (RemoteSplice, String) -> Void
    typealias JoinHandler = (RemoteSplice) -> Void
    private let endHandler: EndHandler?
    private let joinHandler: JoinHandler?
    let isDirect: Bool
    private init(direct: Bool, onJoined: JoinHandler?, onEnd: EndHandler?) {
        isDirect = direct; joinHandler = onJoined; endHandler = onEnd
    }
    static let pairingTimeoutReason = "relay pairing timed out"
    /// The service refused the relay (capacity/monthly budget): don't retry blindly.
    static let busyReason = "relay busy"
    static let busyGuidance = "The relay service is at capacity right now. Try again later, or connect on the same Wi-Fi or with USB."

    /// Splice-queue only.
    private var bytesUp = 0, bytesDown = 0

    /// Relay leg: connects, sends the header and waits for "OK\n" before splicing.
    static func relay(server: RemoteAccess.Server, tag: String, role: Role, local: NWConnection,
                      timeout: TimeInterval = 30, onJoined: JoinHandler? = nil, onEnd: EndHandler? = nil) -> RemoteSplice {
        let splice = RemoteSplice(direct: false, onJoined: onJoined, onEnd: onEnd)
        let remote = server.connect()
        splice.legs = [remote.connection, local]
        remote.connection.stateUpdateHandler = { [weak splice] state in
            guard let splice else { return }
            switch state {
            case .ready:
                remote.send(Data("SXR1 \(tag) \(role.rawValue)\n".utf8)) { _ in }
                splice.awaitRelayOK(remote: remote, local: RemoteByteChannel(local))
            case .failed(let e): splice.end("relay unreachable: \(e)")
            case .waiting(let e): splice.end("relay unreachable: \(e)")
            default: break
            }
        }
        remote.connection.start(queue: splice.queue)
        splice.queue.asyncAfter(deadline: .now() + timeout) { [weak splice] in
            guard let splice, !splice.joined else { return }
            splice.end(RemoteSplice.pairingTimeoutReason)
        }
        return splice
    }

    private func awaitRelayOK(remote: RemoteByteChannel, local: RemoteByteChannel, header: Data = Data()) {
        remote.receive(maximumLength: 64) { [weak self] data, done, error in
            guard let self, !self.finished else { return }
            var received = header
            if let data { received.append(data) }
            if let newline = received.firstIndex(of: 10) {
                let answer = received[..<newline]
                guard answer == Data("OK".utf8) else {
                    self.end(answer == Data("BUSY".utf8) ? Self.busyReason : "relay refused")
                    return
                }
                self.start(remote: remote, local: local, pending: Data(received[received.index(after: newline)...]))
            } else if done || error != nil || received.count > 64 {
                self.end("relay closed before pairing")
            } else {
                self.awaitRelayOK(remote: remote, local: local, header: received)
            }
        }
    }

    /// Direct path: an already-ready network connection to the peer.
    static func direct(remote: NWConnection, local: NWConnection, onEnd: EndHandler? = nil) -> RemoteSplice {
        let splice = RemoteSplice(direct: true, onJoined: nil, onEnd: onEnd)
        splice.legs = [remote, local]
        splice.queue.async { splice.start(remote: RemoteByteChannel(remote), local: RemoteByteChannel(local), pending: Data()) }
        return splice
    }

    private var joined = false
    private var pathLoss: DispatchWorkItem?
    /// Directions still open (read side). The splice ends when both finish
    /// or on the first error; every leg is cancelled exactly once.
    private var openDirections = 2
    private func start(remote: RemoteByteChannel, local: RemoteByteChannel, pending: Data) {
        guard !finished else { return }
        joined = true
        // The stream itself sees a loopback socket. Watch the actual carrier
        // so a Wi-Fi/cellular change can recover ahead of the stream watchdog.
        remote.connection.viabilityUpdateHandler = { [weak self] viable in
            self?.queue.async { [weak self] in self?.carrierViabilityChanged(viable) }
        }
        if let joinHandler { DispatchQueue.main.async { joinHandler(self) } }
        let begin = { [weak self] in
            guard let self, !self.finished else { return }
            let go = {
                self.pump(from: remote, to: local, up: false)
                self.pump(from: local, to: remote, up: true)
            }
            // Bytes that arrived with the relay's OK go first, in order.
            if pending.isEmpty { go() }
            else {
                self.bytesDown += pending.count
                local.send(pending) { [weak self] error in
                    self?.queue.async { if error != nil { self?.end("local send failed") } else { go() } }
                }
            }
        }
        if local.connection.state == .ready { queue.async(execute: begin) }
        else {
            local.connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready: self?.queue.async(execute: begin)
                case .failed, .cancelled: self?.queue.async { self?.end("local side closed") }
                default: break
                }
            }
            if local.connection.state == .setup { local.connection.start(queue: queue) }
        }
    }

    private func carrierViabilityChanged(_ viable: Bool) {
        guard !finished else { return }
        pathLoss?.cancel()
        pathLoss = nil
        guard !viable else { return }
        let loss = DispatchWorkItem { [weak self] in self?.end("network path lost") }
        pathLoss = loss
        queue.asyncAfter(deadline: .now() + .milliseconds(750), execute: loss)
    }
    /// Backpressure: the next read on a leg is issued only after the previous
    /// chunk was handed to the other leg's kernel buffer (send completion), so
    /// at most one 64 KiB chunk per direction is ever queued in this process.
    static let chunk = 64 * 1024
    private func pump(from a: RemoteByteChannel, to b: RemoteByteChannel, up: Bool) {
        a.receive(maximumLength: Self.chunk) { [weak self] data, done, error in
            self?.queue.async {
                guard let self, !self.finished else { return }
                if error != nil { self.end("transport error"); return }
                let forward = { (next: @escaping () -> Void) in
                    guard let data, !data.isEmpty else { next(); return }
                    if up { self.bytesUp += data.count } else { self.bytesDown += data.count }
                    b.send(data) { [weak self] sendError in
                        self?.queue.async {
                            guard let self, !self.finished else { return }
                            if sendError != nil { self.end("send failed") } else { next() }
                        }
                    }
                }
                forward {
                    if done {
                        // WebSocket close ends the whole channel. TCP retains half-close semantics.
                        if a.webSocket || b.webSocket { self.end("relay closed"); return }
                        // Half-close: propagate EOF, keep the other direction alive.
                        b.connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
                        self.openDirections -= 1
                        if self.openDirections <= 0 { self.end("both sides closed") }
                    } else {
                        self.pump(from: a, to: b, up: up)
                    }
                }
            }
        }
    }
    func cancel() { queue.async { self.end("cancelled") } }
    private func end(_ reason: String) {
        guard !finished else { return }
        finished = true
        pathLoss?.cancel(); pathLoss = nil
        legs.forEach { $0.cancel() }
        legs = []
        if let endHandler { DispatchQueue.main.async { endHandler(self, reason) } }
    }
}

/// Local plaintext loopback listener that hands each accepted connection to a
/// callback. Used so the existing TLS client (Mac) can dial a local port whose
/// bytes are spliced onto a relay/direct leg. Bound to 127.0.0.1 only.
final class RemoteLoopbackPort {
    let listener: NWListener
    init(onConnection: @escaping (NWConnection) -> Void, onReady: @escaping (NWEndpoint.Port) -> Void) throws {
        let params = RemoteAccess.lowLatencyTCPParameters()
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        params.acceptLocalOnly = true
        listener = try NWListener(using: params)
        listener.newConnectionHandler = onConnection
        listener.stateUpdateHandler = { [weak listener] state in
            if case .ready = state, let port = listener?.port { onReady(port) }
        }
        listener.start(queue: DispatchQueue(label: "SideExtend.remote-loopback"))
    }
    func cancel() { listener.cancel() }
}
