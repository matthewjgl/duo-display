import XCTest
import Network
import CryptoKit
import AVFoundation
import LocalAuthentication

/// Tests for the honest locked-Mac fallback flow:
/// - Public CoreGraphics lock-state parsing
/// - Face ID / Touch ID / unavailable / unenrolled / cancellation mapping
/// - Connect while locked (no capture/video/input, waits for BOTH unlock and approval)
/// - Lock during active stream (clears frame, stops capture/input, enters locked screen)
/// - Unpaired and revoked peers never learn lock state or resume
@MainActor
final class MacUnlockFlowTests: XCTestCase {
    private let pairKey = SymmetricKey(data: Data(repeating: 42, count: 32))
    private let macID = UUID().uuidString
    private let phoneID = UUID().uuidString
    private var cleanups: [() -> Void] = []
    private var frame: Data!

    override func setUp() async throws {
        frame = try Data(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/paired-frame.h264"))
    }

    override func tearDown() async throws {
        cleanups.reversed().forEach { $0() }
        cleanups = []
        try await Task.sleep(nanoseconds: 80_000_000)
    }

    // MARK: Unit tests — lock state & biometric mapping

    func testMacSessionLockStateParsesCoreGraphicsDictionary() {
        XCTAssertTrue(MacSessionLockState.from(sessionDictionary: nil).isInteractive)
        XCTAssertTrue(MacSessionLockState.from(sessionDictionary: [
            MacSessionLockState.screenLockedKey: false,
            MacSessionLockState.onConsoleKey: true,
        ]).isInteractive)

        let boolLocked = MacSessionLockState.from(sessionDictionary: [
            MacSessionLockState.screenLockedKey: true,
            MacSessionLockState.onConsoleKey: true,
        ])
        XCTAssertTrue(boolLocked.locked)
        XCTAssertFalse(boolLocked.isInteractive)

        let numberLocked = MacSessionLockState.from(sessionDictionary: [
            MacSessionLockState.screenLockedKey: NSNumber(value: 1),
            MacSessionLockState.onConsoleKey: NSNumber(value: 1),
        ])
        XCTAssertTrue(numberLocked.locked)
        XCTAssertFalse(numberLocked.isInteractive)

        let offConsole = MacSessionLockState.from(sessionDictionary: [
            MacSessionLockState.screenLockedKey: false,
            MacSessionLockState.onConsoleKey: false,
        ])
        XCTAssertFalse(offConsole.locked)
        XCTAssertFalse(offConsole.isInteractive)
    }

    func testBiometricMappingCoversFaceIDTouchIDUnavailableUnenrolledAndCancellation() {
        let faceID = SystemBiometricApprover.mapCapability(canEvaluate: true, biometryType: .faceID, errorCode: nil)
        XCTAssertEqual(faceID, .faceID)
        XCTAssertEqual(faceID.buttonTitle, "Continue with Face ID")
        XCTAssertTrue(faceID.authorizationExplanation.contains("does not unlock your Mac"))

        let touchID = SystemBiometricApprover.mapCapability(canEvaluate: true, biometryType: .touchID, errorCode: nil)
        XCTAssertEqual(touchID, .touchID)
        XCTAssertEqual(touchID.buttonTitle, "Continue with Touch ID")
        XCTAssertTrue(touchID.authorizationExplanation.contains("does not unlock your Mac"))

        let unenrolled = SystemBiometricApprover.mapCapability(canEvaluate: false, biometryType: .faceID, errorCode: .biometryNotEnrolled)
        XCTAssertFalse(unenrolled.isBiometric)
        XCTAssertEqual(unenrolled.buttonTitle, "Approve SideExtend connection")
        XCTAssertTrue(unenrolled.authorizationExplanation.contains("isn’t set up"))

        let lockout = SystemBiometricApprover.mapCapability(canEvaluate: false, biometryType: .touchID, errorCode: .biometryLockout)
        XCTAssertFalse(lockout.isBiometric)
        XCTAssertTrue(lockout.authorizationExplanation.contains("temporarily locked"))

        let unavailable = SystemBiometricApprover.mapCapability(canEvaluate: false, biometryType: .none, errorCode: .biometryNotAvailable)
        XCTAssertFalse(unavailable.isBiometric)
        XCTAssertEqual(unavailable.buttonTitle, "Approve SideExtend connection")

        if case .cancelled(let msg) = SystemBiometricApprover.mapError(.userCancel, biometryName: "Face ID") {
            XCTAssertTrue(msg.contains("canceled"))
        } else {
            XCTFail("Expected cancelled result for .userCancel")
        }
        if case .cancelled(let msg) = SystemBiometricApprover.mapError(.systemCancel, biometryName: "Touch ID") {
            XCTAssertTrue(msg.contains("Touch ID"))
        } else {
            XCTFail("Expected cancelled result for .systemCancel")
        }
    }

    // MARK: Test doubles

    private final class StubBiometricApprover: BiometricApproving, @unchecked Sendable {
        var cap: BiometricCapability
        var nextResult: BiometricApprovalResult
        var approveCalls = 0

        init(capability: BiometricCapability, result: BiometricApprovalResult = .approved) {
            self.cap = capability
            self.nextResult = result
        }

        func capability() -> BiometricCapability { cap }
        func approve(macName: String) async -> BiometricApprovalResult {
            approveCalls += 1
            return nextResult
        }
    }

    private final class MockStream {
        var connection: NWConnection?
        var stopped = false
        var locked = false
        var inputReceived = 0
        let request: RemoteHostCoordinator.StreamRequest
        let events: RemoteHostCoordinator.StreamEvents
        let params: NWParameters
        let frame: Data

        init(_ request: RemoteHostCoordinator.StreamRequest, _ events: RemoteHostCoordinator.StreamEvents,
             params: NWParameters, frame: Data) {
            self.request = request
            self.events = events
            self.params = params
            self.frame = frame
        }

        func dial() {
            guard !stopped else { return }
            let conn = NWConnection(to: request.endpoint, using: params)
            connection = conn
            var framing = InputControlFrames()
            func sendJSON(_ object: [String: Any]) {
                let body = try! JSONSerialization.data(withJSONObject: object)
                var n = UInt32(body.count).bigEndian
                var packet = Data(bytes: &n, count: 4)
                packet.append(body)
                conn.send(content: packet, completion: .contentProcessed { _ in })
            }
            func read() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
                    Task { @MainActor in
                        guard let self, self.connection === conn else { return }
                        for payload in (data.flatMap { try? framing.append($0) } ?? []) {
                            guard let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { continue }
                            if obj["type"] as? String == "hello" {
                                sendJSON(["type": WireMessage.welcome, "pv": WireProtocol.version,
                                          "trackpad": true, "session": self.request.mode.rawValue])
                                var n = UInt32(self.frame.count).bigEndian
                                var packet = Data(bytes: &n, count: 4)
                                packet.append(self.frame)
                                conn.send(content: packet, completion: .contentProcessed { _ in })
                                if case .hostPort(_, let port)? = conn.currentPath?.localEndpoint {
                                    self.events.established(port)
                                }
                            } else if obj["type"] as? String == "trackpad" {
                                if !self.locked { self.inputReceived += 1 }
                            }
                        }
                        if !done && error == nil { read() }
                    }
                }
            }
            conn.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self, self.connection === conn else { return }
                    if case .ready = state { read() }
                }
            }
            conn.start(queue: .main)
        }

        func notifyLocked() {
            locked = true
            guard let conn = connection else { return }
            let body = Data("{\"type\":\"\(WireMessage.hostLocked)\"}".utf8)
            var n = UInt32(body.count).bigEndian
            var packet = Data(bytes: &n, count: 4)
            packet.append(body)
            conn.send(content: packet, completion: .contentProcessed { _ in })
        }

        func stop() {
            stopped = true
            connection?.cancel()
            connection = nil
        }
    }

    private func until(_ timeout: TimeInterval = 8, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !condition() && Date() < end {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    private func makeFixture(locked initiallyLocked: Bool,
                             approver: StubBiometricApprover,
                             peerKeyActive: @escaping () -> Bool = { true }) throws -> (
        coordinator: RemoteHostCoordinator,
        client: RemoteAccessClient,
        receiver: StreamReceiver,
        trusted: TrustedConnections,
        setLocked: (Bool) -> Void,
        streams: () -> [MockStream]
    ) {
        var macLocked = initiallyLocked
        var createdStreams: [MockStream] = []

        let coordinator = RemoteHostCoordinator(.init(
            ownID: macID,
            server: { nil },
            peers: { [RemoteHostCoordinator.Peer(id: self.phoneID, name: "Phone")] },
            key: { [pairKey, phoneID] id in id == phoneID && peerKeyActive() ? pairKey : nil },
            allowed: { [phoneID] id in id == phoneID && peerKeyActive() },
            availability: { nil },
            isSessionLocked: { macLocked },
            startStream: { [pairKey, macID, frame] request, events in
                let stream = MockStream(request, events, params: RemoteAccess.transportParameters(
                    pairingKey: pairKey,
                    identity: TrustedConnections.identity(macID, request.peer.id),
                    session: request.nonce,
                    mode: request.mode), frame: frame!)
                createdStreams.append(stream)
                stream.dial()
                return .init(stop: { stream.stop() }, lock: { stream.notifyLocked() })
            },
            monitorInterval: 0.2
        ))
        coordinator.setEnabled(true)
        cleanups.append { coordinator.shutdown(reason: "test end") }

        let hostPrefs = try XCTUnwrap(UserDefaults(suiteName: "UnlockHost-\(UUID().uuidString)"))
        let lanHost = TrustedConnections(
            ownID: macID,
            lookup: { [phoneID, pairKey] id in id == phoneID && peerKeyActive() ? pairKey : nil },
            peers: { [phoneID] in peerKeyActive() ? [phoneID] : [] },
            preferences: hostPrefs)
        lanHost.remoteHandler = { peer, request in
            coordinator.handleLocal(peer, request: request)
        }
        lanHost.serve(name: "Test Mac \(macID.prefix(6))") { _, _, _ in "Unexpected legacy stream" }
        cleanups.append { lanHost.shutdown() }

        let phonePrefs = try XCTUnwrap(UserDefaults(suiteName: "UnlockPhone-\(UUID().uuidString)"))
        phonePrefs.set([macID], forKey: "duo.securePeers.v1")
        phonePrefs.set(macID, forKey: "duo.selectedPairedMac")
        let receiver = StreamReceiver(displayLayer: AVSampleBufferDisplayLayer(), deviceKind: "iPhone", fallbackServiceName: "Unlock QA")
        let trusted = TrustedConnections(
            ownID: phoneID,
            lookup: { [macID, pairKey] id in id == macID && peerKeyActive() ? pairKey : nil },
            peers: { [macID] in peerKeyActive() ? [macID] : [] },
            preferences: phonePrefs)
        trusted.browse(receiver: receiver)

        let client = RemoteAccessClient(.init(
            ownID: { self.phoneID },
            key: { [macID, pairKey] id in id == macID && peerKeyActive() ? pairKey : nil },
            trusted: { trusted },
            restoreLocal: { r, t in r?.disconnectForUser(); t.recoverAfterEnvironmentChange() },
            connectTimeout: 8,
            reconnectTimeout: 2,
            wifiDiscoveryTimeout: 5,
            defaults: phonePrefs,
            cableControlPort: .any,
            biometricApprover: approver,
            lockPollInterval: 0.1
        ))
        cleanups.append { client.cancel(); trusted.shutdown(); receiver.stop() }

        return (coordinator, client, receiver, trusted, { macLocked = $0 }, { createdStreams })
    }

    // MARK: Integration tests

    func testConnectToLockedMacWaitsForBothMacUnlockAndFaceIDApproval() async throws {
        let approver = StubBiometricApprover(capability: .faceID, result: .approved)
        let fixture = try makeFixture(locked: true, approver: approver)
        try await until { fixture.trusted.result(for: self.macID) != nil }

        fixture.client.connect(macID: macID, name: "Studio", receiver: fixture.receiver, route: .wifi)
        try await until {
            if case .macLocked = fixture.client.phase { return true }
            return false
        }

        // Locked session reveals no desktop content and starts no stream.
        XCTAssertTrue(fixture.streams().isEmpty, "No stream may start while Mac is locked")
        XCTAssertEqual(fixture.receiver.videoSize, .zero)
        guard case .macLocked(let lockedState) = fixture.client.phase else {
            return XCTFail("Expected .macLocked phase")
        }
        XCTAssertFalse(lockedState.interruptedActiveSession)
        XCTAssertFalse(lockedState.connectionApproved)
        XCTAssertFalse(lockedState.macUnlocked)

        // Face ID approval on iPhone does NOT unlock the Mac or start streaming yet.
        await fixture.client.approveLockedMacConnection()
        XCTAssertEqual(approver.approveCalls, 1)
        guard case .macLocked(let approvedState) = fixture.client.phase else {
            return XCTFail("Expected .macLocked phase while Mac is still locked")
        }
        XCTAssertTrue(approvedState.connectionApproved)
        XCTAssertFalse(approvedState.macUnlocked)
        XCTAssertTrue(fixture.streams().isEmpty)

        // Once macOS reports unlocked, SideExtend automatically resumes and streams.
        fixture.setLocked(false)
        try await until {
            if case .connected = fixture.client.phase { return fixture.receiver.videoSize == CGSize(width: 640, height: 360) }
            return false
        }
        XCTAssertEqual(fixture.streams().count, 1)
        XCTAssertEqual(fixture.receiver.videoSize, CGSize(width: 640, height: 360))
    }

    func testCancelledFaceIDKeepsSessionPausedEvenAfterMacUnlocks() async throws {
        let approver = StubBiometricApprover(
            capability: .faceID,
            result: .cancelled("Face ID was canceled. SideExtend stays paused until you approve."))
        let fixture = try makeFixture(locked: true, approver: approver)
        try await until { fixture.trusted.result(for: self.macID) != nil }

        fixture.client.connect(macID: macID, name: "Studio", receiver: fixture.receiver, route: .wifi)
        try await until { if case .macLocked = fixture.client.phase { return true }; return false }

        await fixture.client.approveLockedMacConnection()
        guard case .macLocked(let afterCancel) = fixture.client.phase else {
            return XCTFail("Expected .macLocked after cancel")
        }
        XCTAssertFalse(afterCancel.connectionApproved)
        XCTAssertNotNil(afterCancel.approvalNotice)

        // Unlock the Mac while approval is still false: must NOT auto-stream!
        fixture.setLocked(false)
        try await until {
            if case .macLocked(let s) = fixture.client.phase { return s.macUnlocked }
            return false
        }
        XCTAssertTrue(fixture.streams().isEmpty, "Never resume without explicit iPhone approval")

        // Now user approves with Face ID: resumes immediately since Mac is already unlocked.
        approver.nextResult = .approved
        await fixture.client.approveLockedMacConnection()
        try await until {
            if case .connected = fixture.client.phase { return fixture.receiver.videoSize != .zero }
            return false
        }
        XCTAssertEqual(fixture.streams().count, 1)
    }

    func testUnavailableBiometricsAllowsExplicitManualApprovalAndResumesOnUnlock() async throws {
        let approver = StubBiometricApprover(
            capability: .unavailable(reason: "Face ID or Touch ID isn’t set up on this device."))
        let fixture = try makeFixture(locked: true, approver: approver)
        try await until { fixture.trusted.result(for: self.macID) != nil }

        fixture.client.connect(macID: macID, name: "Studio", receiver: fixture.receiver, route: .wifi)
        try await until { if case .macLocked = fixture.client.phase { return true }; return false }

        await fixture.client.approveLockedMacConnection()
        XCTAssertEqual(approver.approveCalls, 0, "Unavailable biometrics should not invoke LAContext")
        fixture.setLocked(false)
        try await until {
            if case .connected = fixture.client.phase { return fixture.receiver.videoSize != .zero }
            return false
        }
        XCTAssertEqual(fixture.streams().count, 1)
    }

    func testLockDuringActiveStreamStopsCaptureHidesVideoBlocksInputAndResumesAfterUnlock() async throws {
        let approver = StubBiometricApprover(capability: .touchID, result: .approved)
        let fixture = try makeFixture(locked: false, approver: approver)
        try await until { fixture.trusted.result(for: self.macID) != nil }

        // Start a live stream first.
        fixture.client.connect(macID: macID, name: "Studio", receiver: fixture.receiver, route: .wifi)
        try await until {
            if case .connected = fixture.client.phase { return fixture.receiver.videoSize == CGSize(width: 640, height: 360) }
            return false
        }
        let firstStream = try XCTUnwrap(fixture.streams().first)
        fixture.receiver.sendTrackpad(.move(3, 0))
        try await until { firstStream.inputReceived >= 1 }

        // Mac locks mid-stream!
        fixture.setLocked(true)
        fixture.coordinator.notifySessionLocked()

        try await until {
            if case .macLocked(let state) = fixture.client.phase { return state.interruptedActiveSession }
            return false
        }

        // Video cleared, capture stopped, and no further input accepted while locked.
        XCTAssertEqual(fixture.receiver.videoSize, .zero)
        XCTAssertTrue(firstStream.stopped)
        XCTAssertTrue(firstStream.locked)
        let beforeInput = firstStream.inputReceived
        fixture.receiver.sendTrackpad(.move(10, 0))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(firstStream.inputReceived, beforeInput)

        // Unlock Mac + approve with Touch ID -> fresh session resumes cleanly.
        fixture.setLocked(false)
        await fixture.client.approveLockedMacConnection()
        try await until {
            if case .connected = fixture.client.phase {
                return fixture.streams().count == 2 && fixture.receiver.videoSize == CGSize(width: 640, height: 360)
            }
            return false
        }
        XCTAssertEqual(fixture.streams().count, 2)
    }

    func testUnpairedAndRevokedPeersNeverLearnMacLockStateOrResume() async throws {
        // 1. Unpaired / revoked peer calling handleLocal gets generic rejection, NOT macLocked.
        var keyActive = true
        let approver = StubBiometricApprover(capability: .faceID, result: .approved)
        let fixture = try makeFixture(locked: true, approver: approver, peerKeyActive: { keyActive })

        let strangerReply = fixture.coordinator.handleLocal("unpaired-phone-id", request: .init())
        XCTAssertNotNil(strangerReply.error)
        XCTAssertFalse(strangerReply.macLocked, "Unpaired devices must never learn lock state")

        // 2. Paired peer enters .macLocked, then gets revoked while waiting -> exits into .failed and never resumes.
        try await until { fixture.trusted.result(for: self.macID) != nil }
        fixture.client.connect(macID: macID, name: "Studio", receiver: fixture.receiver, route: .wifi)
        try await until { if case .macLocked = fixture.client.phase { return true }; return false }

        keyActive = false
        try await until {
            if case .failed = fixture.client.phase { return true }
            return false
        }
        XCTAssertTrue(fixture.streams().isEmpty)
    }
}
