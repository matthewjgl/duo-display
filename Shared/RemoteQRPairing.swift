import Foundation
import Network

/// One side of account-free QR first pairing over the relay (Mac or phone).
///
/// The strict pairing-v2 exchange (5 s first-commit deadline, ≤120 s overall)
/// is created and started ONLY when the relay has actually joined the peer:
/// the relay splice dials the local loopback port after the service's "OK", and
/// that accepted socket is what the exchange runs on. So a phone may scan the
/// Mac's QR at any time within its 5-minute lifetime. While nobody has joined,
/// a relay leg that lapses is re-armed (same invitation, new leg) as long as the
/// owner allows it. Every async callback is bound to the session AND the leg
/// generation; anything late is cancelled, never resurrected.
@MainActor
final class RemoteQRPairingSession {
    enum Role {
        case mac(PairingExchange.PreparedOpening)
        case phone(expectedCommitment: Data)
    }
    struct Config {
        let server: RemoteAccess.Server
        let tag: String
        let role: Role
        let ownID: String
        let name: String
        let coordinator: PairingApprovalCoordinator
        var legTimeout: TimeInterval = 28
        var exchangeTimeout: TimeInterval = 120
        /// May an unjoined leg be re-armed (e.g. the QR is still unexpired)?
        var canRearm: () -> Bool = { false }
    }

    var onPrompt: (() -> Void)?
    var onComplete: ((String) -> Void)?
    var onFailure: ((String) -> Void)?
    private let config: Config
    private var alive = false
    private var leg = UUID()
    private var port: RemoteLoopbackPort?
    private var splice: RemoteSplice?
    private var exchange: PairingExchange?
    private(set) var legsArmed = 0
    var exchangeStarted: Bool { exchange != nil }

    init(_ config: Config) { self.config = config }

    func start() { guard !alive else { return }; alive = true; arm() }

    func cancel() {
        alive = false; leg = UUID()
        splice?.cancel(); splice = nil
        port?.cancel(); port = nil
        exchange?.cancel(); exchange = nil
        onPrompt = nil; onComplete = nil; onFailure = nil
    }

    private func arm() {
        guard alive, exchange == nil else { return }
        splice?.cancel(); port?.cancel()
        let current = UUID(); leg = current; legsArmed += 1
        let role: RemoteSplice.Role
        switch config.role { case .mac: role = .mac; case .phone: role = .phone }
        do {
            port = try RemoteLoopbackPort(onConnection: { [weak self] accepted in
                Task { @MainActor in
                    guard let self, self.alive, self.leg == current, self.exchange == nil else { accepted.cancel(); return }
                    self.startExchange(on: accepted, leg: current)
                }
            }, onReady: { [weak self] p in
                Task { @MainActor in
                    guard let self, self.alive, self.leg == current else { return }
                    // The local dial happens only after the relay's OK (RemoteSplice.start).
                    let dial = NWConnection(host: "127.0.0.1", port: p, using: .tcp)
                    self.splice = RemoteSplice.relay(server: self.config.server, tag: self.config.tag, role: role, local: dial,
                                                     timeout: self.config.legTimeout,
                                                     onEnd: { [weak self] ended, reason in Task { @MainActor in
                                                         self?.legEnded(ended, reason: reason, leg: current)
                                                     } })
                }
            })
        } catch { fail("Couldn’t open a local port for pairing.") }
    }

    private func legEnded(_ ended: RemoteSplice, reason: String, leg current: UUID) {
        guard alive, leg == current, splice === ended else { return }
        if exchange != nil { return }               // the exchange reports its own outcome
        if reason == RemoteSplice.pairingTimeoutReason, config.canRearm() { arm(); return }
        fail(reason == RemoteSplice.busyReason ? RemoteSplice.busyGuidance
             : "Couldn’t reach the other device through the relay. Keep the QR code open and try again.")
    }

    private func startExchange(on connection: NWConnection, leg current: UUID) {
        let exchange: PairingExchange
        switch config.role {
        case .mac(let prepared):
            exchange = PairingExchange(connection: connection, coordinator: config.coordinator, ownID: config.ownID,
                                       name: config.name, initiator: false, prepared: prepared)
        case .phone(let commitment):
            exchange = PairingExchange(connection: connection, coordinator: config.coordinator, ownID: config.ownID,
                                       name: config.name, initiator: true, expectedPeerCommitment: commitment)
        }
        self.exchange = exchange
        exchange.onPrompt = { [weak self] in
            guard let self, self.alive, self.leg == current else { return }
            self.onPrompt?()
        }
        exchange.onComplete = { [weak self] peer, _ in
            guard let self, self.alive, self.leg == current else { return }
            let done = self.onComplete
            self.cancel(); done?(peer)
        }
        exchange.onFailure = { [weak self] error in
            guard let self, self.alive, self.leg == current else { return }
            self.fail(error.localizedDescription)
        }
        exchange.start(timeout: config.exchangeTimeout)
    }

    private func fail(_ message: String) {
        let failure = onFailure
        cancel(); failure?(message)
    }
}
