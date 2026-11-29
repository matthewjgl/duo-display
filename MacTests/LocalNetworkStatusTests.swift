import XCTest
import SwiftUI
import Network
import dnssd

@MainActor
final class LocalNetworkStatusTests: XCTestCase {
    private final class Probe: LocalNetworkChecking {
        var state: ((NWBrowser.State) -> Void)?
        var found: (() -> Void)?
        var cancelled = false
        func start(state: @escaping (NWBrowser.State) -> Void, foundDevice: @escaping () -> Void) {
            self.state = state; found = foundDevice
        }
        func cancel() { cancelled = true }
    }
    private func monitor(_ probe: Probe, timeout: Double = 0.03) -> LocalNetworkPermissionMonitor {
        LocalNetworkPermissionMonitor(timeout: timeout, observeActivation: false, makeProbe: { probe })
    }
    private func settle() async throws { try await Task.sleep(nanoseconds: 80_000_000) }

    func testReadyWithNoResultsIsUnknownNotDeniedOrAllowed() async throws {
        let p = Probe(), m = monitor(Probe())
        XCTAssertEqual(m.status, .unknown)
        let check = monitor(p); check.recheck(); XCTAssertEqual(check.status, .checking)
        p.state?(.ready)
        try await settle()
        XCTAssertEqual(check.status, .unknown)
        XCTAssertTrue(p.cancelled)
        XCTAssertTrue(check.status.detail.contains("does not mean permission was denied"))
    }
    func testExplicitBonjourPolicyDenialOnly() {
        for state: NWBrowser.State in [.waiting(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))), .failed(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied)))] {
            let p = Probe(), m = monitor(p); m.recheck(); p.state?(state)
            XCTAssertEqual(m.status, .denied); XCTAssertTrue(p.cancelled)
        }
    }
    func testOrdinaryErrorsAreNotPermissionDenials() {
        for error: NWError in [.posix(.ETIMEDOUT), .posix(.ENETDOWN), .posix(.ECONNREFUSED), .dns(DNSServiceErrorType(kDNSServiceErr_NoSuchName))] {
            let p = Probe(), m = monitor(p); m.recheck(); p.state?(.waiting(error))
            guard case .unavailable = m.status else { return XCTFail("Wrong classification: \(m.status)") }
            XCTAssertTrue(p.cancelled)
        }
    }
    func testStartupTimeoutRemainsUnconfirmedAndBounded() async throws {
        let p = Probe(), m = monitor(p); m.recheck(); try await settle()
        guard case .unavailable = m.status else { return XCTFail("Startup timeout is not a denial") }
        XCTAssertTrue(p.cancelled)
    }
    func testDiscoveredDeviceVerifiesDiscoveryButNotPairing() async throws {
        let p = Probe(), m = monitor(p); m.recheck(); p.found?()
        XCTAssertEqual(m.status, .available); XCTAssertTrue(p.cancelled)
        try await settle(); XCTAssertEqual(m.status, .available)
        XCTAssertTrue(m.status.detail.contains("not pairing"))
    }
    func testFreshRecheckReplacesProbeAndIgnoresOldCallbacks() {
        let old = Probe(), new = Probe(); var created = 0
        let m = LocalNetworkPermissionMonitor(observeActivation: false, makeProbe: {
            created += 1; return created == 1 ? old : new
        })
        m.recheck(); old.state?(.waiting(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))))
        XCTAssertEqual(m.status, .denied)
        m.recheck(); XCTAssertEqual(created, 2); XCTAssertEqual(m.status, .checking)
        old.found?(); old.state?(.failed(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))))
        XCTAssertEqual(m.status, .checking)
        new.found?(); XCTAssertEqual(m.status, .available)
        m.stop()
    }
    func testRecheckUsesCurrentConnectionEvidenceNotCachedGrant() {
        let p = Probe(); var connected = true, created = 0
        let m = LocalNetworkPermissionMonitor(observeActivation: false, makeProbe: { created += 1; return p })
        m.recheck(connectionEvidence: { connected })
        XCTAssertEqual(m.status, .connected); XCTAssertEqual(created, 0)
        connected = false; m.recheck()
        XCTAssertEqual(m.status, .checking); XCTAssertEqual(created, 1)
        m.stop()
    }
    func testReturningFromSettingsStartsFreshCheckOnlyWhileVisible() async throws {
        var probes: [Probe] = []
        let m = LocalNetworkPermissionMonitor(timeout: 0.2, makeProbe: { let p = Probe(); probes.append(p); return p })
        m.recheck(); probes[0].state?(.waiting(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))))
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        XCTAssertEqual(probes.count, 2); XCTAssertEqual(m.status, .checking)
        XCTAssertTrue(probes[0].cancelled)
        m.stop()
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        XCTAssertEqual(probes.count, 2)
        probes[1].found?(); XCTAssertEqual(m.status, .checking, "hidden view cannot accept stale success")
        try await settle()
    }
    func testProbeTeardownCannotChangeCompletedResult() {
        let p = Probe(), m = monitor(p); m.recheck(); p.found?()
        p.state?(.cancelled); p.state?(.failed(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))))
        XCTAssertEqual(m.status, .available)
        m.stop()
    }
    func testStatusSurfaceRendersAllStatesAtNarrowAndNormalWidths() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/local-network-status-20261117/previews")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let states: [LocalNetworkStatus] = [.unknown, .checking, .available, .connected, .denied, .unavailable("Network is unavailable.")]
        for (i, status) in states.enumerated() {
            for width: CGFloat in [360, 620] {
                let view = LocalNetworkPermissionRow(status: status, openSettings: {})
                    .padding(20).frame(width: width).background(Color(nsColor: .windowBackgroundColor))
                let renderer = ImageRenderer(content: view); renderer.scale = 2
                let image = try XCTUnwrap(renderer.nsImage)
                XCTAssertGreaterThan(image.size.height, 60)
                let bitmap = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: folder.appendingPathComponent("state-\(i)-\(Int(width)).png"))
            }
        }
    }
}
