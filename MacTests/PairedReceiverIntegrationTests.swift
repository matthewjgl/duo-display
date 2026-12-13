import XCTest
import CryptoKit
import Network
import AVFoundation

final class PairedReceiverIntegrationTests: XCTestCase {
    func testRevokedAdmissionClosesEvenCorrectTLSKeyBeforeReceiverHello() async throws {
        let receiver = StreamReceiver(displayLayer: AVSampleBufferDisplayLayer(), deviceKind: "iPhone", fallbackServiceName: "Revoked QA")
        let key = SymmetricKey(size: .bits256)
        var port: NWEndpoint.Port?
        let ready = expectation(description: "listener ready")
        try receiver.startPairedStream(key: key, identity: "revoked-stream", onReady: { port = $0; ready.fulfill() }, authorize: { false })
        await fulfillment(of: [ready], timeout: 5)
        let c = NWConnection(host: "127.0.0.1", port: try XCTUnwrap(port), using: PairedTransport.parameters(key: key, identity: "revoked-stream"))
        let unauthorizedHello = expectation(description: "revoked peer must receive no hello")
        unauthorizedHello.isInverted = true
        c.stateUpdateHandler = { state in
            if case .ready = state {
                c.receive(minimumIncompleteLength: 4, maximumLength: 4096) { data,_,_,_ in
                    if let data, !data.isEmpty { unauthorizedHello.fulfill() }
                }
            }
        }
        c.start(queue: .main)
        await fulfillment(of: [unauthorizedHello], timeout: 0.5)
        c.cancel()
        let stopped = expectation(description: "stopped"); receiver.stop { stopped.fulfill() }
        await fulfillment(of: [stopped], timeout: 5)
    }

    /// Review S1: after the device locks, a Mac redialing with the correct key
    /// must not be adopted (and so not rebuild its display on a locked phone);
    /// returning to the foreground restores admission on the same listener.
    func testLockedReceiverRefusesPairedRedialUntilForeground() async throws {
        let receiver = StreamReceiver(displayLayer: AVSampleBufferDisplayLayer(), deviceKind: "iPhone", fallbackServiceName: "Sleep QA")
        receiver.start(port: ReceiverRobustnessTests.freePort())
        let key = SymmetricKey(size: .bits256)
        var port: NWEndpoint.Port?
        let ready = expectation(description: "listener ready")
        try receiver.startPairedStream(key: key, identity: "sleep-stream", onReady: { port = $0; ready.fulfill() })
        await fulfillment(of: [ready], timeout: 5)
        let slept = expectation(description: "asleep"); receiver.enterSleep { slept.fulfill() }
        await fulfillment(of: [slept], timeout: 5)
        func dial(_ hello: XCTestExpectation) -> NWConnection {
            let c = NWConnection(host: "127.0.0.1", port: port!, using: PairedTransport.parameters(key: key, identity: "sleep-stream"))
            c.stateUpdateHandler = { state in
                if case .ready = state {
                    c.receive(minimumIncompleteLength: 4, maximumLength: 65536) { data,_,_,_ in if let data, data.count >= 4 { hello.fulfill() } }
                }
            }
            c.start(queue: DispatchQueue(label: "sleep-client"))
            return c
        }
        let asleepHello = expectation(description: "no hello while locked"); asleepHello.isInverted = true
        let first = dial(asleepHello)
        await fulfillment(of: [asleepHello], timeout: 1.5)
        first.cancel()
        receiver.ensureListening()
        let wokeHello = expectation(description: "hello after foreground")
        let second = dial(wokeHello)
        await fulfillment(of: [wokeHello], timeout: 5)
        second.cancel()
        let stopped = expectation(description: "stopped"); receiver.stop { stopped.fulfill() }
        await fulfillment(of: [stopped], timeout: 5)
    }

    func testReadyListenerIsReusedForSamePair() async throws {
        let receiver = StreamReceiver(displayLayer: AVSampleBufferDisplayLayer(), deviceKind: "iPhone", fallbackServiceName: "QA")
        let key = SymmetricKey(size: .bits256)
        var first: NWEndpoint.Port?, second: NWEndpoint.Port?
        let a = expectation(description: "first listener")
        try receiver.startPairedStream(key: key, identity: "reuse") { first = $0; a.fulfill() }
        await fulfillment(of: [a], timeout: 5)
        let b = expectation(description: "reused listener")
        try receiver.startPairedStream(key: key, identity: "reuse") { second = $0; b.fulfill() }
        await fulfillment(of: [b], timeout: 5)
        XCTAssertEqual(first, second)
        let stopped = expectation(description: "stopped")
        receiver.stop { stopped.fulfill() }
        await fulfillment(of: [stopped], timeout: 5)
    }

    func testRealReceiverAdmitsOnlyMatchingTLSKey() throws {
        let receiver = StreamReceiver(displayLayer: AVSampleBufferDisplayLayer(), deviceKind: "iPhone", fallbackServiceName: "QA")
        let key = SymmetricKey(size: .bits256)
        let ready = expectation(description: "secure receiver listening")
        var port: NWEndpoint.Port?
        try receiver.startPairedStream(key: key, identity: "integration", onReady: { p in port = p; ready.fulfill() })
        wait(for: [ready], timeout: 5)
        let rejected = expectation(description: "wrong peer cannot reach receiver hello")
        rejected.isInverted = true
        let intruder = NWConnection(host: "127.0.0.1", port: try XCTUnwrap(port),
            using: PairedTransport.parameters(key: SymmetricKey(size: .bits256), identity: "integration"))
        intruder.stateUpdateHandler = { state in
            if case .ready = state { rejected.fulfill() }
        }
        intruder.start(queue: DispatchQueue(label: "receiver-wrong-key"))
        wait(for: [rejected], timeout: 2)
        intruder.cancel()
        let client = NWConnection(host: "127.0.0.1", port: try XCTUnwrap(port), using: PairedTransport.parameters(key: key, identity: "integration"))
        let hello = expectation(description: "real receiver hello after authentication")
        client.stateUpdateHandler = { state in
            if case .ready = state {
                client.receive(minimumIncompleteLength: 4, maximumLength: 65536) { data, _, _, _ in
                    if let data, data.count >= 4 { hello.fulfill() }
                }
            }
        }
        client.start(queue: DispatchQueue(label: "receiver-integration"))
        wait(for: [hello], timeout: 5)
        client.cancel()
        let stopped = expectation(description: "stopped")
        receiver.stop { stopped.fulfill() }
        wait(for: [stopped], timeout: 5)
    }
}

extension PairedReceiverIntegrationTests {
    func testPhonePlainChannelsNeverAdmitLANEvenBeforeFirstPair() {
        for address in ["192.168.1.20", "10.0.0.4", "fe80::1", "100.70.1.2"] {
            XCTAssertFalse(StreamReceiver.allowsPlainChannel(endpoint: .hostPort(host: NWEndpoint.Host(address), port: 9000), requiresPairing: true))
        }
        for address in ["127.0.0.1", "::1"] {
            XCTAssertTrue(StreamReceiver.allowsPlainChannel(endpoint: .hostPort(host: NWEndpoint.Host(address), port: 9000), requiresPairing: true))
        }
    }
}

#if DEBUG
extension PairedReceiverIntegrationTests {
    @MainActor
    func testPairedInputWriteCompletionsDoNotWaitForVideoProcessing() async throws { try await measureVideoBlockedInput(paired:true) }
    @MainActor
    func testUSBEquivalentInputWriteCompletionsDoNotWaitForVideoProcessing() async throws { try await measureVideoBlockedInput(paired:false) }
    @MainActor
    private func measureVideoBlockedInput(paired:Bool) async throws {
        let receiver = StreamReceiver(displayLayer:AVSampleBufferDisplayLayer(),deviceKind:"iPhone",fallbackServiceName:"Input pacing QA")
        receiver.trackpadSpeedLevel = { 4 }
        let key = SymmetricKey(size:.bits256)
        var port:NWEndpoint.Port?
        if paired {
            let ready = expectation(description:"paired TLS listener")
            try receiver.startPairedStream(key:key,identity:"input-video-pacing",onReady:{ port=$0;ready.fulfill() })
            await fulfillment(of:[ready],timeout:5)
        } else {
            let plainPort = ReceiverRobustnessTests.freePort();port=NWEndpoint.Port(rawValue:plainPort)!
            receiver.start(port:plainPort)
            for _ in 0..<200 where !receiver.discoveryDiagnostic.contains("registered") { try await Task.sleep(nanoseconds:10_000_000) }
            XCTAssertTrue(receiver.discoveryDiagnostic.contains("registered"))
        }
        let c = NWConnection(host:"127.0.0.1",port:try XCTUnwrap(port),using:paired ? PairedTransport.parameters(key:key,identity:"input-video-pacing") : .tcp)
        var framing = InputControlFrames(), arrivals:[Double] = [], displacement = 0.0
        func framed(_ object:[String:Any]) throws -> Data {
            let payload = try JSONSerialization.data(withJSONObject:object);var n=UInt32(payload.count).bigEndian
            var bytes=Data(bytes:&n,count:4);bytes.append(payload);return bytes
        }
        func read() {
            c.receive(minimumIncompleteLength:1,maximumLength:65536) { data,_,complete,error in
                Task { @MainActor in
                if let data, let frames = try? framing.append(data) {
                    for payload in frames {
                        guard let object = try? JSONSerialization.jsonObject(with:payload) as? [String:Any] else { continue }
                        if object["type"] as? String == "hello" {
                            c.send(content:try! framed(["type":WireMessage.welcome,"pv":WireProtocol.version,"trackpad":true]),completion:.contentProcessed{_ in})
                        }
                        if object["type"] as? String == "trackpad",object["action"] as? String == "move" {
                            arrivals.append(ProcessInfo.processInfo.systemUptime);displacement += object["dx"] as? Double ?? 0
                        }
                    }
                }
                if !complete,error == nil { read() }
                }
            }
        }
        c.stateUpdateHandler = { state in Task { @MainActor in if case .ready = state { read() } } }
        c.start(queue:.main)
        for _ in 0..<100 where !receiver.macSupportsTrackpad { try await Task.sleep(nanoseconds:10_000_000) }
        XCTAssertTrue(receiver.macSupportsTrackpad)
        let blocked = expectation(description:"controlled video queue stall")
        let release = DispatchSemaphore(value:0)
        defer { release.signal();c.cancel();receiver.stop() }
        receiver.debugEnqueueVideoWork { blocked.fulfill();_ = release.wait(timeout:.now()+3) }
        await fulfillment(of:[blocked],timeout:2)
        let start = ProcessInfo.processInfo.systemUptime
        for _ in 0..<12 {
            receiver.sendTrackpad(.move(1,0))
            try await Task.sleep(nanoseconds:5_000_000)
        }
        try await Task.sleep(nanoseconds:40_000_000)
        let beforeRelease = arrivals.count
        let elapsed = ProcessInfo.processInfo.systemUptime-start
        release.signal()
        for _ in 0..<100 where displacement < 48 { try await Task.sleep(nanoseconds:5_000_000) }
        XCTAssertEqual(displacement,48,accuracy:0.001,"No lost or duplicated relative movement")
        let gaps=zip(arrivals.dropFirst(),arrivals).map{($0-$1)*1000}.sorted()
        let report:[String:Any] = ["scenario":"Real \(paired ? "paired TLS" : "USB-equivalent plain") loopback; video/state queue deliberately held while12 main-thread moves arrive5ms apart. Not physical Wi-Fi latency.","sent_moves":12,"arrived_before_video_unblock":beforeRelease,"held_window_ms":elapsed*1000,"wire_writes":arrivals.count,"displacement":displacement,"max_arrival_gap_ms":gaps.last ?? 0]
        let root=URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/trackpad-regression17-20261115")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:root.appendingPathComponent(paired ? "paired-video-stall-measurement.json" : "usb-video-stall-measurement.json"))
        XCTAssertGreaterThanOrEqual(beforeRelease,8,"Video processing must not stall phone-to-Mac pointer writes on an otherwise healthy authenticated connection")
    }
}

#endif

extension PairedReceiverIntegrationTests {
    @MainActor
    func testLateRetiredPairedCallbacksCannotDisconnectReplacementOrRouteItsInput() async throws {
        let receiver = StreamReceiver(displayLayer:AVSampleBufferDisplayLayer(),deviceKind:"iPhone",fallbackServiceName:"Retirement QA")
        receiver.trackpadSpeedLevel = {4}
        let key=SymmetricKey(size:.bits256)
        var port:NWEndpoint.Port?
        let ready=expectation(description:"paired listener")
        try receiver.startPairedStream(key:key,identity:"retired-io",onReady:{port=$0;ready.fulfill()})
        await fulfillment(of:[ready],timeout:5)
        let firstHello=expectation(description:"first hello"),secondHello=expectation(description:"replacement hello")
        let secondMove=expectation(description:"input routed to replacement")
        let firstMove=expectation(description:"no new input routed to retired peer");firstMove.isInverted=true
        func frame(_ object:[String:Any]) throws -> Data {
            let payload=try JSONSerialization.data(withJSONObject:object);var n=UInt32(payload.count).bigEndian
            var data=Data(bytes:&n,count:4);data.append(payload);return data
        }
        func make(_ index:Int) -> NWConnection {
            let c=NWConnection(host:"127.0.0.1",port:port!,using:PairedTransport.parameters(key:key,identity:"retired-io"))
            var frames=InputControlFrames()
            func read() {
                c.receive(minimumIncompleteLength:1,maximumLength:65536) { data,_,complete,error in
                    Task { @MainActor in
                        if let data,let payloads=try? frames.append(data) {
                            for p in payloads {
                                guard let o=try? JSONSerialization.jsonObject(with:p) as? [String:Any] else {continue}
                                if o["type"] as? String == "hello" {
                                    (index == 1 ? firstHello : secondHello).fulfill()
                                    c.send(content:try! frame(["type":WireMessage.welcome,"pv":WireProtocol.version,"trackpad":true]),completion:.contentProcessed{_ in})
                                }
                                if o["type"] as? String == "trackpad" { (index == 1 ? firstMove : secondMove).fulfill() }
                            }
                        }
                        if !complete,error == nil {read()}
                    }
                }
            }
            c.stateUpdateHandler = {state in Task { @MainActor in if case .ready=state {read()} } }
            c.start(queue:.main);return c
        }
        let a=make(1)
        await fulfillment(of:[firstHello],timeout:5)
        let b=make(2)
        defer {a.cancel();b.cancel();receiver.stop()}
        await fulfillment(of:[secondHello],timeout:5)
        a.cancel() // its late EOF/state callbacks must be harmless after adoption
        for _ in 0..<100 where !receiver.macSupportsTrackpad {try await Task.sleep(nanoseconds:5_000_000)}
        try await Task.sleep(nanoseconds:50_000_000)
        XCTAssertTrue(receiver.connected)
        receiver.sendTrackpad(.move(2,0))
        await fulfillment(of:[secondMove],timeout:3)
        await fulfillment(of:[firstMove],timeout:0.1)
        XCTAssertTrue(receiver.connected)
    }
}

/// A Disconnect the user taps keeps the cable disconnected: the Mac's own USB
/// dials (plug-in auto-connect, moving a Wi-Fi session onto the cable) are
/// turned away until the user chooses the cable again. An unexpected drop
/// keeps reconnecting as before. usbmux-forwarded cable sockets reach the
/// phone from loopback, so a loopback dial here stands in for the Mac's USB
/// dial and a TLS-PSK paired dial stands in for Second Display.
final class CableHoldTests: XCTestCase {
    private var receivers: [StreamReceiver] = []
    private var sockets: [NWConnection] = []

    override func tearDown() {
        sockets.forEach { $0.cancel() }
        receivers.forEach { receiver in
            let stopped = expectation(description: "receiver stopped")
            receiver.stop { stopped.fulfill() }
            wait(for: [stopped], timeout: 5)
        }
        super.tearDown()
    }

    func testExhaustedReceiverDeclinesBothCableAndPairedRedialsUntilAccessReturns() throws {
        let (receiver, port) = makeReceiver()
        receiver.setSessionsAllowed(false)
        let decline = readFrames(dialUSB(port), timeout: 5) { _ in false }
        XCTAssertEqual(decline.objects.first?["type"] as? String, "closing")
        XCTAssertFalse(decline.objects.contains { $0["type"] as? String == "hello" })

        let key = SymmetricKey(size: .bits256)
        let ready = expectation(description: "paired discovery stays available")
        var pairedPort: NWEndpoint.Port?
        try receiver.startPairedStream(key: key, identity: "access-test", onReady: { pairedPort = $0; ready.fulfill() })
        wait(for: [ready], timeout: 5)
        func dial() throws -> NWConnection {
            let socket = NWConnection(host: "127.0.0.1", port: try XCTUnwrap(pairedPort),
                                      using: PairedTransport.parameters(key: key, identity: "access-test"))
            sockets.append(socket)
            socket.start(queue: DispatchQueue(label: "access-test"))
            return socket
        }
        XCTAssertNil(firstHello(try dial()))
        XCTAssertFalse(receiver.connected)
        receiver.setSessionsAllowed(true)
        XCTAssertNotNil(firstHello(try dial()))
        XCTAssertTrue(waitUntil { receiver.connected })
    }

    func testUserDisconnectHoldsTheCableThroughSecondDisplayUntilCableIsChosenAgain() throws {
        let (receiver, port) = makeReceiver()

        // Cable Mode connects.
        let cable = dialUSB(port)
        XCTAssertNotNil(firstHello(cable), "the receiver greets the Mac's USB dial")
        XCTAssertTrue(waitUntil { receiver.connected }, "the USB session is live")
        XCTAssertFalse(receiver.isCableHeld())

        // The user taps Disconnect (DisplayViewSwitcher: holdCable, then disconnect).
        let disconnected = expectation(description: "user disconnect finished")
        receiver.holdCable()
        receiver.disconnectForUser { disconnected.fulfill() }
        let goodbye = readFrames(cable, timeout: 5) { $0["type"] as? String == "closing" }
        let closing = try XCTUnwrap(goodbye.objects.last { $0["type"] as? String == "closing" })
        XCTAssertEqual(closing["cableHold"] as? Bool, true, "the Mac is told to leave the cable alone")
        wait(for: [disconnected], timeout: 5)
        XCTAssertFalse(receiver.connected)

        // The Mac's plug-in auto-connect dials again while the cable stays plugged in.
        for attempt in 1...2 {
            let redial = try dialWhenListening(port)
            let reply = readFrames(redial, timeout: 5) { _ in false }
            XCTAssertTrue(reply.closed, "redial \(attempt) is closed")
            XCTAssertFalse(reply.objects.contains { $0["type"] as? String == "hello" },
                           "redial \(attempt) never gets a session")
            XCTAssertEqual(reply.objects.first?["type"] as? String, "closing")
            XCTAssertEqual(reply.objects.first?["cableHold"] as? Bool, true)
        }
        XCTAssertFalse(waitUntil(0.5) { receiver.connected }, "it stays disconnected")
        XCTAssertTrue(receiver.isCableHeld())

        // Second Display starts on the paired route (as after the mode picker).
        let key = SymmetricKey(size: .bits256)
        let ready = expectation(description: "paired listener ready")
        var pairedPort: NWEndpoint.Port?
        try receiver.startPairedStream(key: key, identity: "cable-hold-second-display", onReady: { pairedPort = $0; ready.fulfill() })
        wait(for: [ready], timeout: 5)
        let secondDisplay = NWConnection(host: "127.0.0.1", port: try XCTUnwrap(pairedPort),
                                         using: PairedTransport.parameters(key: key, identity: "cable-hold-second-display"))
        secondDisplay.start(queue: DispatchQueue(label: "cable-hold.second-display")); sockets.append(secondDisplay)
        let pairedHello = try XCTUnwrap(firstHello(secondDisplay), "Second Display starts")
        XCTAssertEqual(pairedHello["cableHold"] as? Bool, true, "the Mac is told not to move it onto USB")
        XCTAssertTrue(waitUntil { receiver.connected })

        // The Mac tries to move Second Display onto the cable anyway.
        let upgrade = dialUSB(port)
        let refused = readFrames(upgrade, timeout: 5) { _ in false }
        XCTAssertTrue(refused.closed)
        XCTAssertTrue(refused.objects.isEmpty, "a cable upgrade is refused without ending the session")
        XCTAssertTrue(receiver.connected, "Second Display keeps running")
        XCTAssertTrue(stillOpen(secondDisplay), "the Second Display socket is still the live session")

        // The user ends Second Display and explicitly chooses Cable Mode again.
        let ended = expectation(description: "second display ended")
        receiver.holdCable()
        receiver.disconnectForUser { ended.fulfill() }
        wait(for: [ended], timeout: 5)
        receiver.releaseCable()
        XCTAssertFalse(receiver.isCableHeld())
        let hello = try XCTUnwrap(helloFromRetryingDial(port), "Cable Mode reconnects normally")
        XCTAssertNil(hello["cableHold"])
        XCTAssertTrue(waitUntil { receiver.connected })
    }

    func testUnexpectedCableDropStillReconnectsWithoutAHold() throws {
        let (receiver, port) = makeReceiver()
        let cable = dialUSB(port)
        XCTAssertNotNil(firstHello(cable))
        XCTAssertTrue(waitUntil { receiver.connected })

        cable.forceCancel()   // the link drops; nobody tapped Disconnect
        XCTAssertFalse(receiver.isCableHeld())
        let redial = try dialWhenListening(port)
        let hello = try XCTUnwrap(firstHello(redial), "the Mac's reconnect is adopted")
        XCTAssertNil(hello["cableHold"])
        XCTAssertTrue(waitUntil { receiver.connected })
        XCTAssertFalse(receiver.isCableHeld())
    }

    func testClosingReleasesTheListeningPortBeforeCompleting() throws {
        let (receiver, port) = makeReceiver()
        receiver.retryDiscovery()
        receiver.retryDiscovery()
        let stopped = expectation(description: "receiver stopped")
        receiver.stop { stopped.fulfill() }
        wait(for: [stopped], timeout: 5)

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let rebind = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port)!)
        rebind.newConnectionHandler = { $0.cancel() }
        let settled = expectation(description: "rebind settled")
        var bound = false
        rebind.stateUpdateHandler = { state in
            switch state {
            case .ready: bound = true; settled.fulfill()
            case .failed: settled.fulfill()
            default: break
            }
        }
        rebind.start(queue: DispatchQueue(label: "cable-hold.rebind"))
        wait(for: [settled], timeout: 5)
        rebind.cancel()
        XCTAssertTrue(bound, "the port is free when stop() completes")
    }

    // MARK: - Helpers

    private func makeReceiver() -> (StreamReceiver, UInt16) {
        let receiver = StreamReceiver(displayLayer: AVSampleBufferDisplayLayer(), deviceKind: "iPhone",
                                      fallbackServiceName: "Cable Hold QA " + UUID().uuidString.prefix(6))
        receiver.setPanel(pixelsWide: 1170, pixelsHigh: 2532, scale: 3)
        let port = ReceiverRobustnessTests.freePort()
        receiver.start(port: port)
        receivers.append(receiver)
        Thread.sleep(forTimeInterval: 0.5)
        return (receiver, port)
    }

    private func dialUSB(_ port: UInt16) -> NWConnection {
        let c = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        c.start(queue: DispatchQueue(label: "cable-hold.usb"))
        sockets.append(c)
        return c
    }

    /// The listener restarts after a disconnect; dial once it accepts again.
    private func dialWhenListening(_ port: UInt16) throws -> NWConnection {
        for _ in 0..<40 {
            let c = dialUSB(port)
            let ready = DispatchSemaphore(value: 0)
            var ok = false
            c.stateUpdateHandler = { state in
                switch state {
                case .ready: ok = true; ready.signal()
                case .failed, .waiting, .cancelled: ready.signal()
                default: break
                }
            }
            _ = ready.wait(timeout: .now() + 1)
            c.stateUpdateHandler = nil
            if ok { return c }
            c.cancel()
            Thread.sleep(forTimeInterval: 0.1)
        }
        struct ListenerDidNotReturn: Error {}
        throw ListenerDidNotReturn()
    }

    /// Dials like the Mac's auto-connect, which retries while the phone's
    /// listener restarts after a disconnect.
    private func helloFromRetryingDial(_ port: UInt16, attempts: Int = 20) -> [String: Any]? {
        for _ in 0..<attempts {
            let c = dialUSB(port)
            if let hello = readFrames(c, timeout: 1, until: { $0["type"] as? String == "hello" })
                .objects.first(where: { $0["type"] as? String == "hello" }) { return hello }
            c.cancel()
            Thread.sleep(forTimeInterval: 0.2)
        }
        return nil
    }

    private func firstHello(_ c: NWConnection) -> [String: Any]? {
        readFrames(c, timeout: 5) { $0["type"] as? String == "hello" }.objects.first { $0["type"] as? String == "hello" }
    }

    private func stillOpen(_ c: NWConnection) -> Bool {
        !readFrames(c, timeout: 0.5) { _ in false }.closed
    }

    /// Runs on the main thread, where the receiver publishes `connected`.
    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return condition()
    }

    /// Reads length-prefixed JSON frames until `until` returns true, EOF, or timeout.
    private func readFrames(_ c: NWConnection, timeout: TimeInterval,
                            until: @escaping ([String: Any]) -> Bool) -> (objects: [[String: Any]], closed: Bool) {
        var buffer = Data(), objects: [[String: Any]] = [], closed = false
        let done = DispatchSemaphore(value: 0)
        let lock = NSLock()
        func next() {
            c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, complete, error in
                lock.lock(); defer { lock.unlock() }
                if let data { buffer.append(data) }
                while buffer.count >= 4 {
                    let n = buffer.prefix(4).withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
                    guard buffer.count >= 4 + n else { break }
                    let payload = buffer.subdata(in: (buffer.startIndex + 4)..<(buffer.startIndex + 4 + n))
                    buffer = Data(buffer.dropFirst(4 + n))
                    if let o = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] {
                        objects.append(o); if until(o) { done.signal(); return }
                    }
                }
                if complete || error != nil { closed = true; done.signal(); return }
                next()
            }
        }
        next()
        _ = done.wait(timeout: .now() + timeout)
        lock.lock(); defer { lock.unlock() }
        return (objects, closed)
    }
}
