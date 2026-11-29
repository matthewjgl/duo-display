// Reference rendezvous + opaque relay for SideExtend Remote Control.
//
// LOCAL TEST SERVICE. It is not deployed anywhere. It never sees plaintext:
// mailbox payloads are AEAD-sealed by the devices and relayed streams carry
// end-to-end TLS (ECDHE-PSK). It learns pseudonymous routes, relay tags, peer
// IP addresses, timing and byte counts — the unavoidable metadata of any relay.
//
// Wire (one TCP port, first line selects the mode):
//   SXS1 <route>\n                  register a mailbox; then
//      SEND <route> <b64>\n  ->  delivered to that route as  MSG <b64>\n
//      (unknown route -> NOROUTE <route>\n)
//   SXR1 <tag> <role>\n             wait for the other role with the same tag,
//      then both get OK\n and bytes are spliced until either side closes.

import Foundation
import Network

final class RemoteRelayServer {
    struct Limits {
        var maxConnections = 512
        var maxPendingRelays = 256
        var relayPairTimeout: TimeInterval = 30
        var headerTimeout: TimeInterval = 10
        var maxLine = 12 * 1024
        var maxMessagesPerMinute = 120
        /// Per joined relay: total bytes (both directions), lifetime and idle caps.
        var maxRelayBytes: Int = 16 * 1024 * 1024 * 1024
        var maxRelaySeconds: TimeInterval = 8 * 3600
        var relayIdleSeconds: TimeInterval = 120
        /// Test switch: answer every relay with BUSY (like an exhausted monthly budget).
        var refuseRelays = false
    }
    struct Stats { var mailboxes = 0, delivered = 0, noRoute = 0, relaysJoined = 0, relaysExpired = 0, rejected = 0, bytesSpliced = 0
        var relaysCapped = 0, open = 0 }

    static func validToken(_ s: String) -> Bool {
        (8...64).contains(s.utf8.count) && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    fileprivate let queue = DispatchQueue(label: "SideExtend.relay-server")
    private let listener: NWListener
    fileprivate let limits: Limits
    private var connections = 0
    private var mailboxes: [String: NWConnection] = [:]
    private var pending: [String: (role: String, conn: NWConnection, buffered: Data)] = [:]
    private var rate: [ObjectIdentifier: (minute: Int, count: Int)] = [:]
    fileprivate(set) var stats = Stats()
    var log: (String) -> Void = { _ in }

    /// `host` defaults to loopback: binding a public interface is an explicit choice.
    init(host: String = "127.0.0.1", port: UInt16 = 0, limits: Limits = Limits()) throws {
        self.limits = limits
        let tcp = NWProtocolTCP.Options(); tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host),
                                                 port: port == 0 ? .any : NWEndpoint.Port(rawValue: port)!)
        params.allowLocalEndpointReuse = true
        listener = try NWListener(using: params)
    }

    func start(onReady: @escaping (UInt16) -> Void) {
        listener.stateUpdateHandler = { [weak self] state in
            if case .ready = state, let port = self?.listener.port?.rawValue { onReady(port) }
            if case .failed(let e) = state { self?.log("listener failed: \(e)") }
        }
        listener.newConnectionHandler = { [weak self] c in self?.accept(c) }
        listener.start(queue: queue)
    }
    /// Every accepted socket, closed exactly once (stop, error, cap or peer close).
    private var all: [ObjectIdentifier: NWConnection] = [:]
    /// Joined relays are owned here until they end.
    fileprivate var relays: [ObjectIdentifier: RelayPair] = [:]
    func stop() {
        queue.sync {
            listener.cancel()
            for c in all.values { c.cancel() }
        }
    }
    func snapshot() -> Stats { queue.sync { var s = stats; s.open = all.count; return s } }

    private func accept(_ c: NWConnection) {
        guard connections < limits.maxConnections else { stats.rejected += 1; c.cancel(); return }
        connections += 1
        all[ObjectIdentifier(c)] = c
        c.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed: self?.queue.async { self?.closed(c) }
            default: break
            }
        }
        c.start(queue: queue)
        var buffer = Data()
        var headed = false
        queue.asyncAfter(deadline: .now() + limits.headerTimeout) { if !headed { c.cancel() } }
        func readHeader() {
            c.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, done, error in
                guard let self else { return }
                if let data { buffer.append(data) }
                if let nl = buffer.firstIndex(of: 10) {
                    headed = true
                    let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
                    let rest = Data(buffer[buffer.index(after: nl)...])
                    self.dispatch(c, header: line, rest: rest)
                } else if done || error != nil || buffer.count > 256 { c.cancel() }
                else { readHeader() }
            }
        }
        readHeader()
    }

    private var mailboxOf: [ObjectIdentifier: String] = [:]
    private func closed(_ c: NWConnection) {
        guard all.removeValue(forKey: ObjectIdentifier(c)) != nil else { return }   // exactly once
        connections = max(0, connections - 1)
        if let route = mailboxOf.removeValue(forKey: ObjectIdentifier(c)), mailboxes[route] === c { mailboxes[route] = nil }
        pending = pending.filter { $0.value.conn !== c }
        rate[ObjectIdentifier(c)] = nil
    }

    private func dispatch(_ c: NWConnection, header: String, rest: Data) {
        let parts = header.split(separator: " ").map(String.init)
        if parts.count == 2, parts[0] == "SXS1", Self.validToken(parts[1]) {
            let route = parts[1]
            if let old = mailboxes[route], old !== c { old.cancel() }
            mailboxes[route] = c; mailboxOf[ObjectIdentifier(c)] = route; stats.mailboxes += 1
            c.send(content: Data("REG \(route)\n".utf8), completion: .contentProcessed { _ in })
            readLines(c, buffer: rest)
        } else if parts.count == 3, parts[0] == "SXR1", Self.validToken(parts[1]), ["mac", "phone"].contains(parts[2]) {
            relay(c, tag: parts[1], role: parts[2], rest: rest)
        } else {
            stats.rejected += 1; c.cancel()
        }
    }

    private func readLines(_ c: NWConnection, buffer start: Data) {
        var buffer = start
        func drain() {
            while let nl = buffer.firstIndex(of: 10) {
                let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
                buffer = Data(buffer[buffer.index(after: nl)...])
                let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
                guard parts.count == 3, parts[0] == "SEND", Self.validToken(parts[1]), !parts[2].isEmpty,
                      parts[2].utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else { stats.rejected += 1; c.cancel(); return }
                let minute = Int(Date().timeIntervalSince1970 / 60), id = ObjectIdentifier(c)
                var r = rate[id] ?? (minute, 0); if r.minute != minute { r = (minute, 0) }; r.count += 1; rate[id] = r
                guard r.count <= limits.maxMessagesPerMinute else { stats.rejected += 1; c.cancel(); return }
                if let target = mailboxes[parts[1]] {
                    target.send(content: Data("MSG \(parts[2])\n".utf8), completion: .contentProcessed { _ in })
                    stats.delivered += 1
                } else {
                    c.send(content: Data("NOROUTE \(parts[1])\n".utf8), completion: .contentProcessed { _ in })
                    stats.noRoute += 1
                }
            }
        }
        drain()
        guard buffer.count <= limits.maxLine else { c.cancel(); return }
        c.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, done, error in
            guard let self else { return }
            if let data { buffer.append(data) }
            if done || error != nil { c.cancel(); return }
            self.readLines(c, buffer: buffer)
        }
    }

    private func relay(_ c: NWConnection, tag: String, role: String, rest: Data) {
        if limits.refuseRelays {
            c.send(content: Data("BUSY\n".utf8), completion: .contentProcessed { _ in c.cancel() }); return
        }
        if let waiting = pending[tag], waiting.role == role {
            // Re-armed leg, same role: the newer replaces the older unjoined leg (as the Rust service).
            pending[tag] = nil; waiting.conn.cancel()
        }
        if let waiting = pending[tag] {
            pending[tag] = nil
            stats.relaysJoined += 1
            let pair = RelayPair(a: waiting.conn, b: c, server: self)
            relays[ObjectIdentifier(pair)] = pair
            let ok = Data("OK\n".utf8)
            // Order: OK, then bytes each side sent before the join, then the splice.
            waiting.conn.send(content: ok + rest, completion: .contentProcessed { _ in })
            c.send(content: ok + waiting.buffered, completion: .contentProcessed { [weak self] _ in
                self?.queue.async { pair.start() }
            })
        } else {
            guard pending.count < limits.maxPendingRelays else { stats.rejected += 1; c.cancel(); return }
            pending[tag] = (role, c, rest)
            queue.asyncAfter(deadline: .now() + limits.relayPairTimeout) { [weak self] in
                guard let self, let p = self.pending[tag], p.conn === c else { return }
                self.pending[tag] = nil; self.stats.relaysExpired += 1; c.cancel()
            }
        }
    }

    /// One joined relay. Backpressured (next read only after the previous chunk's
    /// send completed), half-close aware, capped by bytes/lifetime/idle.
    fileprivate final class RelayPair {
        let a: NWConnection, b: NWConnection
        weak var server: RemoteRelayServer?
        var bytes = 0, open = 2, ended = false
        var lastActivity = Date()
        init(a: NWConnection, b: NWConnection, server: RemoteRelayServer) { self.a = a; self.b = b; self.server = server }
        func start() {
            guard let server else { end(); return }
            pump(a, b); pump(b, a)
            server.queue.asyncAfter(deadline: .now() + server.limits.maxRelaySeconds) { [weak self] in self?.cap() }
            watchIdle()
        }
        func watchIdle() {
            guard let server, !ended else { return }
            server.queue.asyncAfter(deadline: .now() + min(5, server.limits.relayIdleSeconds)) { [weak self] in
                guard let self, let server = self.server, !self.ended else { return }
                if Date().timeIntervalSince(self.lastActivity) >= server.limits.relayIdleSeconds { self.cap() } else { self.watchIdle() }
            }
        }
        func cap() { guard !ended else { return }; server?.stats.relaysCapped += 1; end() }
        func end() {
            guard !ended else { return }
            ended = true; a.cancel(); b.cancel()
            server?.relays[ObjectIdentifier(self)] = nil
        }
        func pump(_ from: NWConnection, _ to: NWConnection) {
            from.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, done, error in
                guard let self, let server = self.server else { return }
                server.queue.async {
                    guard !self.ended else { return }
                    if error != nil { self.end(); return }
                    let count = data?.count ?? 0
                    self.bytes += count; server.stats.bytesSpliced += count
                    if count > 0 { self.lastActivity = Date() }
                    guard self.bytes <= server.limits.maxRelayBytes else { self.cap(); return }
                    let next = {
                        if done {
                            to.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
                            self.open -= 1
                            if self.open <= 0 { self.end() }
                        } else { self.pump(from, to) }
                    }
                    guard let data, !data.isEmpty else { next(); return }
                    to.send(content: data, completion: .contentProcessed { error in
                        server.queue.async { if error != nil { self.end() } else if !self.ended { next() } }
                    })
                }
            }
        }
    }
}
