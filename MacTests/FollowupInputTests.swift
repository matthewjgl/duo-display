import XCTest
import CoreGraphics

final class RemoteBitrateRecoveryTests: XCTestCase {
    func testDirectDesktopStartsAtTheRequestedRateAndStillReactsToCongestion() {
        for cap in [350_000, 10_000_000, 18_000_000] {
            var recovery = RemoteBitrateRecovery(needsReceiverFeedback: true, localDesktop: true)
            XCTAssertEqual(recovery.target(cap), cap)
            XCTAssertNil(recovery.receiverFeedback(median: 69, p95: 105, base: cap, now: 1))
            let reduced = recovery.receiverFeedback(median: 350, p95: 450, base: cap, now: 2)
            XCTAssertEqual(reduced, min(cap, max(500_000, cap / 2)))
            XCTAssertNil(recovery.recover(base: cap, now: 8))
        }
    }

    func testConsecutivePressureReducesRateAndOnlyQuietPeriodsRestoreIt() {
        var recovery = RemoteBitrateRecovery()
        let cap = 6_000_000
        XCTAssertNil(recovery.backpressure(base: cap, now: 10))
        XCTAssertEqual(recovery.backpressure(base: cap, now: 10.1), 3_000_000)
        XCTAssertNil(recovery.backpressure(base: cap, now: 10.6))
        XCTAssertEqual(recovery.backpressure(base: cap, now: 10.9), 1_500_000)
        XCTAssertNil(recovery.recover(base: cap, now: 13.8))
        XCTAssertEqual(recovery.recover(base: cap, now: 14), 3_000_000)
        XCTAssertNil(recovery.recover(base: cap, now: 16))
        XCTAssertEqual(recovery.recover(base: cap, now: 17), cap)
    }

    func testPhoneFrameAgeReducesRemoteRateEvenWhenLocalSendQueueIsEmpty() {
        let cap = 18_000_000
        var recovery = RemoteBitrateRecovery(needsReceiverFeedback: true)
        XCTAssertEqual(recovery.target(cap), 4_500_000)
        XCTAssertNil(recovery.recover(base: cap, now: 5), "Startup requires confirmation from the receiver")
        XCTAssertEqual(recovery.receiverFeedback(median: 995, p95: 1246, base: cap, now: 5), 2_250_000)
        XCTAssertEqual(recovery.receiverFeedback(median: 1642, p95: 1795, base: cap, now: 6), 1_125_000)
        XCTAssertEqual(recovery.receiverFeedback(median: 792, p95: 1635, base: cap, now: 7), 562_500)
        XCTAssertNil(recovery.recover(base: cap, now: 20), "A quiet sender is not evidence the phone caught up")
        XCTAssertNil(recovery.receiverFeedback(median: 88, p95: 420, base: cap, now: 21), "One slow tail does not cut the target")
        XCTAssertNil(recovery.recover(base: cap, now: 24))
        for time in 25...28 {
            XCTAssertNil(recovery.receiverFeedback(median: 95, p95: 178, base: cap, now: Double(time)))
        }
        XCTAssertEqual(recovery.recover(base: cap, now: 28), 1_125_000)
        XCTAssertNil(recovery.recover(base: cap, now: 31), "Stale reports cannot restore full quality")
    }

    func testReceiverCanCutBitrateImmediatelyAfterARecoveryStep() {
        let cap = 18_000_000
        var recovery = RemoteBitrateRecovery(needsReceiverFeedback: true)
        for time in 0...3 {
            XCTAssertNil(recovery.receiverFeedback(median: 82, p95: 150, base: cap, now: Double(time)))
        }
        XCTAssertEqual(recovery.recover(base: cap, now: 3), 9_000_000)
        XCTAssertEqual(recovery.receiverFeedback(median: 350, p95: 670, base: cap, now: 4), 4_500_000)
        XCTAssertNil(recovery.recover(base: cap, now: 6))
    }

    func testVeryLowUserCapIsNeverExceeded() {
        var recovery = RemoteBitrateRecovery()
        XCTAssertNil(recovery.backpressure(base: 350_000, now: 10))
        XCTAssertEqual(recovery.backpressure(base: 350_000, now: 10.2), 350_000)
        XCTAssertEqual(recovery.recover(base: 350_000, now: 14), 350_000)
    }

    func testDirectRecoversThroughWiFiJitterAfterABriefStall() {
        for tail in [140.0, 210, 249] {
            var recovery = RemoteBitrateRecovery(needsReceiverFeedback: true, localDesktop: true)
            stall(&recovery, base: 18_000_000)
            XCTAssertEqual(play(&recovery, base: 18_000_000, seconds: 3...15, p95: tail),
                           [4500, 4500, 4500, 9000, 9000, 9000] + Array(repeating: 18000, count: 7), "p95 \(tail)")
        }
    }

    func testRelayStillNeedsClearTailsToRecover() {
        var recovery = RemoteBitrateRecovery(needsReceiverFeedback: true)
        XCTAssertEqual(play(&recovery, base: 18_000_000, seconds: 0...20, p95: 210), Array(repeating: 4500, count: 21))
        XCTAssertEqual(play(&recovery, base: 18_000_000, seconds: 21...24, p95: 150), [4500, 4500, 4500, 9000])
    }

    func testDirectRecoveryNeedsFreshSafeReports() {
        let cap = 18_000_000
        var recovery = RemoteBitrateRecovery(needsReceiverFeedback: true, localDesktop: true)
        stall(&recovery, base: cap)
        XCTAssertEqual(play(&recovery, base: cap, seconds: 3...8, p95: 250), Array(repeating: 4500, count: 6), "Tail at the congestion line")
        XCTAssertEqual(play(&recovery, base: cap, seconds: 9...14, median: 121, p95: 150), Array(repeating: 4500, count: 6), "Slow median")
        XCTAssertEqual(play(&recovery, base: cap, seconds: 15...16, p95: 210), [4500, 4500])
        XCTAssertNil(recovery.recover(base: cap, now: 18.6), "Silence is not recovery")
        XCTAssertEqual(play(&recovery, base: cap, seconds: 19...22, p95: 210), [4500, 4500, 4500, 9000], "A gap restarts the streak")
        XCTAssertNil(recovery.recover(base: cap, now: 25), "Each increase needs a report after the last one")
        XCTAssertEqual(play(&recovery, base: cap, seconds: 26...29, p95: 210), [9000, 9000, 9000, 18000])
    }

    func testHigherDirectCeilingStartsAtTodaysRateAndBoostsOnlyOnSustainedClearReports() {
        for (base, boosted) in [(24_000_000, 24_000), (30_000_000, 30_000), (40_000_000, 30_000)] {
            var recovery = RemoteBitrateRecovery(needsReceiverFeedback: true, localDesktop: true)
            XCTAssertEqual(recovery.target(base), 18_000_000)
            XCTAssertNil(recovery.recover(base: base, now: 20), "No boost on silence")
            XCTAssertEqual(play(&recovery, base: base, seconds: 21...40, p95: 210), Array(repeating: 18000, count: 20), "No boost on jitter")
            XCTAssertEqual(play(&recovery, base: base, seconds: 41...50, median: 120, p95: 201), Array(repeating: 18000, count: 10))
            XCTAssertEqual(play(&recovery, base: base, seconds: 51...55, p95: 200), Array(repeating: 18000, count: 5))
            XCTAssertNil(recovery.recover(base: base, now: 58), "Stale clear reports do not boost")
            XCTAssertEqual(play(&recovery, base: base, seconds: 59...65, p95: 200), Array(repeating: 18000, count: 6) + [boosted])
            XCTAssertEqual(RemoteBitrateRecovery(needsReceiverFeedback: true, localDesktop: true).target(base), 18_000_000, "Encoder reset")
        }
    }

    func testExtraDetailNeedsTailMeasurementsAndStopsWhenMedianDelayClimbs() {
        let base = 30_000_000
        var recovery = RemoteBitrateRecovery(needsReceiverFeedback: true, localDesktop: true)
        for second in 0...12 {
            let now = Double(second)
            XCTAssertNil(recovery.receiverFeedback(median: 80, p95: nil, base: base, now: now))
            XCTAssertNil(recovery.recover(base: base, now: now))
        }
        XCTAssertEqual(play(&recovery, base: base, seconds: 13...19, p95: 100).last, 30_000)
        XCTAssertEqual(recovery.receiverFeedback(median: 155, p95: 220, base: base, now: 20), 18_000_000)
        XCTAssertEqual(recovery.receiverFeedback(median: 300, p95: 350, base: base, now: 21), 9_000_000)
    }

    func testCongestionWhileBoostedShedsTheBoostAndTakesANormalStep() {
        let base = 30_000_000
        var recovery = RemoteBitrateRecovery(needsReceiverFeedback: true, localDesktop: true)
        XCTAssertEqual(play(&recovery, base: base, seconds: 0...6, p95: 150).last, 30_000)
        XCTAssertEqual(recovery.receiverFeedback(median: 350, p95: 450, base: base, now: 7), 9_000_000)
        XCTAssertEqual(play(&recovery, base: base, seconds: 8...24, p95: 150),
                       [9000, 9000, 9000] + Array(repeating: 18000, count: 12) + [30000, 30000],
                       "Back to the normal rate, then a longer clear period before boosting again")

        var queued = RemoteBitrateRecovery(needsReceiverFeedback: true, localDesktop: true)
        XCTAssertEqual(play(&queued, base: base, seconds: 0...6, p95: 150).last, 30_000)
        XCTAssertNil(queued.backpressure(base: base, now: 7))
        XCTAssertEqual(queued.backpressure(base: base, now: 7.2), 9_000_000)
    }

    func testDirectRatesAtOrBelowTodaysCeilingNeverExceedTheirBase() {
        for cap in [350_000, 10_000_000, 18_000_000] {
            var recovery = RemoteBitrateRecovery(needsReceiverFeedback: true, localDesktop: true)
            let kbps = cap / 1000
            XCTAssertEqual(play(&recovery, base: cap, seconds: 0...30, p95: 150), Array(repeating: kbps, count: 31))
            XCTAssertEqual(recovery.receiverFeedback(median: 350, p95: 450, base: cap, now: 31), min(cap, max(500_000, cap / 2)))
            XCTAssertEqual(play(&recovery, base: cap, seconds: 32...60, p95: 150).last, kbps)
        }
    }

    private func stall(_ recovery: inout RemoteBitrateRecovery, base: Int) {
        XCTAssertNil(recovery.receiverFeedback(median: 69, p95: 105, base: base, now: 0))
        XCTAssertEqual(recovery.receiverFeedback(median: 350, p95: 350, base: base, now: 1), 9_000_000)
        XCTAssertEqual(recovery.receiverFeedback(median: 350, p95: 350, base: base, now: 2), 4_500_000)
    }

    /// One receiver report a second, each followed by a frame's recovery check.
    private func play(_ recovery: inout RemoteBitrateRecovery, base: Int, seconds: ClosedRange<Int>,
                      median: Double = 85, p95: Double) -> [Int] {
        seconds.map { second in
            let now = Double(second)
            XCTAssertNil(recovery.receiverFeedback(median: median, p95: p95, base: base, now: now))
            _ = recovery.recover(base: base, now: now)
            return recovery.target(base) / 1000
        }
    }
}

final class TrackpadSpeedTests: XCTestCase {
    func testFasterCurveKeepsPrecisionAndMakesDefaultAndMaximumSubstantial() {
        let old:[Double] = [0.25,0.4,0.65,1,1.5,2.25,3.5]
        XCTAssertEqual(TrackpadSpeed.defaultLevel,4)
        XCTAssertLessThan(TrackpadSpeed.gains[0],1,"Slow end remains sub-point precision")
        for index in 0..<7 { XCTAssertGreaterThan(TrackpadSpeed.gains[index],old[index]) }
        for pair in zip(TrackpadSpeed.gains,TrackpadSpeed.gains.dropFirst()) { XCTAssertLessThan(pair.0,pair.1) }
        XCTAssertEqual(TrackpadSpeed.gains[3]/old[3],4)
        XCTAssertEqual(TrackpadSpeed.gains[6]/old[6],4)
        XCTAssertEqual(TrackpadSpeed.apply(.move(100,0),level:7),.move(1400,0))
    }
    func testAllLevelsDefaultAndOnlyMovementChanges() {
        let commands: [TrackpadCommand] = [.scroll(2,3),.click(1),.click(2),.secondaryClick,.dragBegan,.dragEnded]
        for level in 1...7 {
            let gain = TrackpadSpeed.gains[level-1]
            XCTAssertEqual(TrackpadSpeed.apply(.move(10,-4),level:level),.move(10*gain,-4*gain))
            for command in commands { XCTAssertEqual(TrackpadSpeed.apply(command,level:level),command) }
        }
        XCTAssertEqual(TrackpadSpeed.gains,[0.75,1.5,2.5,4,6,9,14])
        XCTAssertEqual(TrackpadSpeed.apply(.move(10,20),level:4),.move(40,80))
        XCTAssertEqual(TrackpadSpeed.gains.sorted(),TrackpadSpeed.gains)
        XCTAssertEqual(Set(TrackpadSpeed.gains).count,7)
    }
    func testPersistenceResetInvalidValuesAndLiveChanges() {
        let name = "DuoSpeedTests."+UUID().uuidString
        let defaults = UserDefaults(suiteName:name)!
        defer { defaults.removePersistentDomain(forName:name) }
        XCTAssertEqual(TrackpadSpeed.load(defaults),4)
        for level in 1...7 {
            TrackpadSpeed.save(level,to:defaults)
            XCTAssertEqual(TrackpadSpeed.load(defaults),level)
            XCTAssertEqual(TrackpadSpeed.load(UserDefaults(suiteName:name)!),level)
            XCTAssertEqual(TrackpadSpeed.apply(.move(1,0),level:TrackpadSpeed.load(defaults)),.move(TrackpadSpeed.gains[level-1],0))
        }
        TrackpadSpeed.save(4,to:defaults); XCTAssertEqual(TrackpadSpeed.load(defaults),4)
        TrackpadSpeed.save(99,to:defaults); XCTAssertEqual(TrackpadSpeed.load(defaults),4)
    }
    func testAllGainsAcrossArrangedScaledRotatedBoundsAndCleanup() {
        for level in 1...7 {
            for screens in [[CGRect(x:-1728,y:0,width:1728,height:1117),CGRect(x:0,y:0,width:500,height:900)],
                            [CGRect(x:0,y:-600,width:900,height:600),CGRect(x:0,y:0,width:1728,height:1117)]] {
                let current = CGPoint(x:0,y:0)
                guard case .move(let dx,let dy) = TrackpadSpeed.apply(.move(10,10),level:level) else { return XCTFail() }
                XCTAssertEqual(PointerMapping.relative(from:current,dx:dx,dy:dy,displays:screens),CGPoint(x:dx,y:dy))
            }
            var gesture = TrackpadGestureState()
            _ = gesture.update(points:[.zero],time:0); _ = gesture.advance(time:0.5)
            XCTAssertEqual(TrackpadSpeed.apply(gesture.cancel()[0],level:level),.dragEnded)
            XCTAssertEqual(gesture.update(points:[],time:0.6),[])
        }
        guard case .move(let x,let y) = TrackpadSpeed.apply(.move(1000,-500),level:7) else { return XCTFail() }
        XCTAssertLessThanOrEqual(abs(x),2048); XCTAssertEqual(y/x,-0.5)
        XCTAssertNil(TrackpadSpeed.apply(.move(.nan,1),level:4))
    }
    func testSlowMovementSurvivesCursorQuantizationAndPreservesPhysicalMouse() {
        for level in 1...7 {
            var pointer = CGPoint(x:100,y:100)
            let input = InputInjector(displayID:CGMainDisplayID(),cursorProvider:{pointer},
                displaysProvider:{[CGRect(x:0,y:0,width:4000,height:2000)]},post:{pointer = $0.location})
            for _ in 0..<100 {
                guard case .move(let dx,let dy) = TrackpadSpeed.apply(.move(1,0),level:level) else { return XCTFail() }
                input.handleTrackpad(action:"move",dx:dx,dy:dy)
            }
            XCTAssertEqual(pointer.x,100+100*TrackpadSpeed.gains[level-1],accuracy:0.001)
            pointer = CGPoint(x:2000,y:800) // Independent physical Mac input.
            for _ in 0..<4 { input.handleTrackpad(action:"move",dx:0.25,dy:0) }
            XCTAssertEqual(pointer,CGPoint(x:2001,y:800))
            input.handleTrackpad(action:"move",dx:0.25,dy:0); input.releaseAll()
            input.handleTrackpad(action:"move",dx:0.75,dy:0)
            XCTAssertEqual(pointer,CGPoint(x:2001,y:800),"Mode/session cleanup retires fractional movement too")
        }
    }

}
final class MacConnectionOptionsTests: XCTestCase {
    let peer = TrustedPeerRegistry.Record(id:"mac",name:"My Mac")
    func testNewMacPairingIsPrimaryAndVisibleDespiteOtherRememberedMacs() {
        let rows = MacConnectionOption.make(remembered:[peer],available:[],nearby:[.init(token:"new",name:"New Mac")])
        XCTAssertEqual(rows.count,2); XCTAssertEqual(rows.last?.action,.pair("new"))
        XCTAssertEqual(rows.last?.title,"Pair & Connect")
    }
    func testOfflineRememberedMacDoesNotHideANewNearbyMacWithTheSameName() {
        let rows = MacConnectionOption.make(remembered:[peer],available:[],nearby:[.init(token:"near",name:"My Mac")])
        XCTAssertEqual(rows.map(\.action), [.connect("mac"), .pair("near")])
        XCTAssertTrue(rows[0].detail.contains("refresh"))
    }
    func testTrustedRouteWinsAndDuplicatePairingIsRemoved() {
        let rows = MacConnectionOption.make(remembered:[peer],available:["mac"],nearby:[.init(token:"near",name:"My Mac")])
        XCTAssertEqual(rows.count,1); XCTAssertEqual(rows[0].action,.connect("mac"))
        XCTAssertTrue(rows[0].enabled(busy:false,connected:false))
        XCTAssertFalse(rows[0].enabled(busy:true,connected:false))
        XCTAssertFalse(rows[0].enabled(busy:false,connected:true))
    }
    func testStaleDiscoveryRetryConnectedAndAmbiguousNames() {
        let ready = MacConnectionOption.make(remembered:[peer],available:["mac"],nearby:[])[0]
        let lost = MacConnectionOption.make(remembered:[peer],available:[],nearby:[])[0]
        XCTAssertEqual(ready.action,lost.action); XCTAssertEqual(lost.action,.connect("mac"))
        XCTAssertNotEqual(ready.detail,lost.detail)
        let retry = MacConnectionOption.make(remembered:[peer],available:["mac"],nearby:[])[0]
        XCTAssertEqual(retry.action,.connect("mac"))
        XCTAssertEqual(MacConnectionOption.make(remembered:[peer],available:["mac"],nearby:[],connected:true)[0].action,.none)
        let ambiguous = MacConnectionOption.make(remembered:[peer],available:[],nearby:[.init(token:"a",name:"My Mac"),.init(token:"b",name:"My Mac")])
        XCTAssertEqual(ambiguous.count,3); XCTAssertEqual(ambiguous[0].action,.connect("mac"))
    }
}
final class RemoteKeyboardTests: XCTestCase {
    func testFocusChangeDuringPointerHoldDefersOnlyPresentation() {
        var state = KeyboardPresentationState()
        let editor = KeyboardFocusReport(token: "editor", kind: .editable, interaction: 1, phoneIntent: true)
        state.receive(editor)
        state.setPointerPress(.touch, down: true)
        state.setPointerPress(.trackpad, down: true)
        state.receive(.init(token: "protected", kind: .secure, interaction: 1))
        XCTAssertEqual(state.focus?.kind, .secure)
        XCTAssertTrue(state.presented)
        XCTAssertFalse(state.acceptsNativeText)
        state.setPointerPress(.touch, down: false)
        XCTAssertTrue(state.presented)
        state.setPointerPress(.trackpad, down: false)
        XCTAssertFalse(state.presented)
        XCTAssertFalse(state.acceptsNativeText)

        state.setPointerPress(.trackpad, down: true)
        state.receive(.init(token: "next", kind: .editable, interaction: 2, phoneIntent: true))
        XCTAssertFalse(state.presented)
        XCTAssertFalse(state.acceptsNativeText)
        state.releasePointerPresses()
        XCTAssertTrue(state.presented)
        XCTAssertTrue(state.acceptsNativeText)
    }

    func testExplicitKeyboardDismissalAndDisconnectClearHeldPresentation() {
        var state = KeyboardPresentationState()
        state.receive(.init(token: "editor", kind: .editable, interaction: 1))
        state.openManually()
        state.setPointerPress(.touch, down: true)
        XCTAssertTrue(state.presentedManually)
        state.dismiss()
        XCTAssertFalse(state.presented)
        XCTAssertFalse(state.acceptsNativeText)
        state.disconnect()
        XCTAssertFalse(state.pointerHeld)
        XCTAssertFalse(state.presented)
    }
    func testControlsManualFallbackAndAccessoryDismissalRequireFreshIntent() {
        var state = KeyboardPresentationState()
        state.receive(report("editor",.unsupported,1,false))
        XCTAssertFalse(state.visible)
        state.openManually() // Existing controls action after sheet dismissal.
        XCTAssertTrue(state.visible); XCTAssertTrue(state.manual)
        state.recordInteraction(5); state.dismiss() // Native accessory Hide keyboard.
        for id in 1...5 { state.receive(report("editor",.editable,id,true)); XCTAssertFalse(state.visible) }
        state.receive(report("editor",.editable,6,false)); XCTAssertFalse(state.visible)
        state.receive(report("editor",.editable,6,true)); XCTAssertTrue(state.visible)
        state.receive(report("other-app",.notEditable,6,false)); XCTAssertFalse(state.visible)
        var gate = KeyboardAdmission()
        let queued = KeyboardCommand(sequence:1,focus:"editor",action:.text,text:"stale",manual:true)
        XCTAssertFalse(gate.accept(queued,focus:report("other-app",.notEditable,6,false),authenticated:true))
        state.receive(report("password",.secure,7,true)); state.openManually(); XCTAssertFalse(state.visible)
    }
    func report(_ token:String = "field", _ kind:KeyboardFocusReport.Kind = .editable,_ interaction:Int = 1,_ intent:Bool = true) -> KeyboardFocusReport {
        .init(token:token,kind:kind,interaction:interaction,phoneIntent:intent)
    }
    func testFocusRequiresRealWritableRoleAndSecureInputAlwaysWins() {
        for role in ["AXTextField","AXTextArea","AXComboBox"] {
            XCTAssertEqual(KeyboardFocusPolicy.kind(role:role,subrole:nil,writable:true,enabled:true,secureInput:false,permission:true),.editable)
            XCTAssertEqual(KeyboardFocusPolicy.kind(role:role,subrole:nil,writable:false,enabled:true,secureInput:false,permission:true),.unsupported)
        }
        XCTAssertEqual(KeyboardFocusPolicy.kind(role:"AXTextField",subrole:"AXSecureTextField",writable:true,enabled:true,secureInput:false,permission:true),.secure)
        XCTAssertEqual(KeyboardFocusPolicy.kind(role:"AXTextField",subrole:nil,writable:true,enabled:true,secureInput:true,permission:true),.secure)
        XCTAssertEqual(KeyboardFocusPolicy.kind(role:nil,subrole:nil,writable:false,enabled:false,secureInput:false,permission:false),.permissionRequired)
    }
    func testFocusLookupAsksTheFrontmostAppOnlyWhenTheSystemWideQueryFails() {
        var asked: [String] = []
        let fallback = KeyboardFocusLookup.first(system: { asked.append("system"); return nil as String? },
                                                 application: { asked.append("application"); return "app field" })
        XCTAssertEqual(fallback?.element, "app field")
        XCTAssertEqual(fallback?.path, .application)
        XCTAssertEqual(asked, ["system", "application"])
        asked = []
        let direct = KeyboardFocusLookup.first(system: { asked.append("system"); return "system field" },
                                               application: { asked.append("application"); return "app field" })
        XCTAssertEqual(direct?.element, "system field")
        XCTAssertEqual(direct?.path, .systemWide)
        XCTAssertEqual(asked, ["system"])
        XCTAssertNil(KeyboardFocusLookup.first(system: { nil as String? }, application: { nil }))
    }
    func testAutomaticPresentationDismissalSameFieldNewClickAndDelayedFocus() {
        var state = KeyboardPresentationState()
        state.receive(report("button",.notEditable)); XCTAssertFalse(state.visible)
        state.receive(report()); XCTAssertTrue(state.visible)
        state.dismiss(); state.receive(report()); XCTAssertFalse(state.visible)
        state.receive(report("field",.editable,1,false)); XCTAssertFalse(state.visible)
        state.receive(report("field",.editable,2)); XCTAssertTrue(state.visible)
        state.dismiss(); state.openManually(); XCTAssertTrue(state.visible)
    }
    func testAppSwitchDisconnectReconnectAndSecureManualFallback() {
        var state = KeyboardPresentationState(); state.receive(report()); XCTAssertTrue(state.visible)
        state.receive(report("other-app",.editable,1,false)); XCTAssertFalse(state.visible)
        state.openManually(); XCTAssertTrue(state.visible)
        state.receive(report("password",.secure,2)); XCTAssertFalse(state.visible)
        state.openManually(); XCTAssertFalse(state.visible)
        state.disconnect(); XCTAssertNil(state.focus)
        state.receive(report("new-connection",.editable,0,false)); XCTAssertFalse(state.visible)
        state.receive(report("manual-app",.unsupported,0,false)); state.openManually(); XCTAssertTrue(state.visible)
    }
    func testAdmissionBindsFocusAndSequenceAndRejectsSecureOrUnauthenticated() {
        var gate = KeyboardAdmission()
        let c = KeyboardCommand(sequence:1,focus:"field",action:.text,text:"hello 👋🏽")
        XCTAssertFalse(gate.accept(c,focus:report(),authenticated:false))
        XCTAssertFalse(gate.accept(c,focus:report("other"),authenticated:true))
        XCTAssertFalse(gate.accept(c,focus:report("field",.secure),authenticated:true))
        XCTAssertTrue(gate.accept(c,focus:report(),authenticated:true))
        XCTAssertFalse(gate.accept(c,focus:report(),authenticated:true))
        XCTAssertTrue(gate.accept(.init(sequence:2,focus:"field",action:.backspace,text:nil),focus:report(),authenticated:true))
    }
    func testCompositionUnicodeEmojiAndNoDuplicateCommit() {
        XCTAssertNil(KeyboardText.committed(KeyboardText.sentinel+"に",marked:true))
        let value = "日本語 👨‍👩‍👧‍👦 cafe\u{301}  \n next"
        XCTAssertEqual(KeyboardText.committed(KeyboardText.sentinel+value,marked:false),value)
        XCTAssertNil(KeyboardText.committed(KeyboardText.sentinel,marked:false))
        for limit in [2,20,1024] {
            let chunks = KeyboardText.chunks(value,maxUnits:limit)
            XCTAssertTrue(chunks.allSatisfy { $0.count <= limit })
            XCTAssertEqual(chunks.map { String(decoding:$0,as:UTF16.self) }.joined(),value)
        }
    }
    func testOnlyAnInteriorHorizontalFoldEnablesDeskLayout() {
        let window = CGSize(width: 720, height: 650)
        XCTAssertTrue(ReceiverViewport.isSidewaysDeskFold(CGRect(x: 0, y: 315, width: 720, height: 20), in: window))
        XCTAssertFalse(ReceiverViewport.isSidewaysDeskFold(CGRect(x: 350, y: 0, width: 20, height: 650), in: window))
        XCTAssertFalse(ReceiverViewport.isSidewaysDeskFold(CGRect(x: 0, y: 315, width: 720, height: 0), in: window))
        XCTAssertFalse(ReceiverViewport.isSidewaysDeskFold(CGRect(x: 0, y: 4, width: 140, height: 10), in: window))
        XCTAssertFalse(ReceiverViewport.isSidewaysDeskFold(CGRect(x: 0, y: 640, width: 720, height: 20), in: window))
    }

    func testKeyboardViewportPreservesAspectRatioAndTouchMapping() {
        let video = CGSize(width:2668,height:1876)
        for size in [CGSize(width:430,height:900),CGSize(width:430,height:500),CGSize(width:900,height:200),CGSize(width:900,height:430)] {
            let bounds = CGRect(origin:.zero,size:size), rect = KeyboardZoomViewport().rect(video:video,in:bounds)!
            XCTAssertTrue(rect.contains(bounds)); XCTAssertEqual(rect.width/rect.height,video.width/video.height,accuracy:0.0001)
            XCTAssertEqual((rect.midX-rect.minX)/rect.width,0.5,accuracy:0.000001)
            XCTAssertEqual((rect.midY-rect.minY)/rect.height,0.5,accuracy:0.000001)
        }
    }
    func testUnicodeBackspaceAndReturnPostPairedKeyEventsWithoutChangingFocus() {
        var events:[CGEvent] = []
        let injector = InputInjector(displayID:CGMainDisplayID(),post:{_ in XCTFail("Must not touch real pointer")})
        let text = "Hello 🌎 e\u{301}"
        injector.handleKeyboard(.init(sequence:1,focus:"field",action:.text,text:text),to:1,post:{events.append($0)})
        XCTAssertEqual(events.map(\.type),[.keyDown,.keyUp])
        var length = 0, chars = [UniChar](repeating:0,count:64)
        events[0].keyboardGetUnicodeString(maxStringLength:64,actualStringLength:&length,unicodeString:&chars)
        XCTAssertEqual(String(decoding:chars.prefix(length),as:UTF16.self),text)
        injector.handleKeyboard(.init(sequence:2,focus:"field",action:.backspace,text:nil),to:1,post:{events.append($0)})
        XCTAssertEqual(events.last?.getIntegerValueField(.keyboardEventKeycode),51)
        injector.handleKeyboard(.init(sequence:3,focus:"field",action:.enter,text:nil),to:1,post:{events.append($0)})
        XCTAssertEqual(events.last?.getIntegerValueField(.keyboardEventKeycode),36)
    }
    func testManualIntentIsRequiredForUnsupportedEditorsAndDeliveryLedgerNeverReplays() {
        var gate = KeyboardAdmission()
        let focus = report("manual",.unsupported)
        XCTAssertFalse(gate.accept(.init(sequence:1,focus:"manual",action:.text,text:"hi"),focus:focus,authenticated:true))
        XCTAssertTrue(gate.accept(.init(sequence:1,focus:"manual",action:.text,text:"hi",manual:true),focus:focus,authenticated:true))
        var ledger = KeyboardDeliveryLedger()
        XCTAssertTrue(ledger.register(1,focus:"field"))
        XCTAssertFalse(ledger.complete(1,focus:"wrong-session"))
        XCTAssertTrue(ledger.complete(1,focus:"field"))
        XCTAssertFalse(ledger.complete(1,focus:"field"))
        XCTAssertEqual(ledger.count,0)
        _ = ledger.register(2,focus:"field"); ledger.reset(); XCTAssertEqual(ledger.count,0)
    }

    func testKeyboardJobsCannotOutliveTheirStreamOrDeadline() {
        let gate = KeyboardSessionGuard(), first = UUID()
        XCTAssertFalse(gate.perform(first,expires:.infinity) { XCTFail(); return true })
        let session = gate.begin()
        XCTAssertTrue(gate.perform(session,expires:ProcessInfo.processInfo.systemUptime+1) { true })
        XCTAssertFalse(gate.perform(session,expires:0) { XCTFail(); return true })
        gate.invalidate()
        XCTAssertFalse(gate.perform(session,expires:.infinity) { XCTFail(); return true })
        let replacement = gate.begin()
        XCTAssertNotEqual(session,replacement); XCTAssertFalse(gate.matches(session))
    }

    func testDismissalAlsoSuppressesReportsFromAnAlreadySentClick() {
        var state = KeyboardPresentationState()
        state.receive(report()); XCTAssertTrue(state.visible)
        state.recordInteraction(2) // Phone click sent, Mac's AX report still in flight.
        state.dismiss()
        state.receive(report("field",.editable,2)); XCTAssertFalse(state.visible)
        state.recordInteraction(3)
        state.receive(report("field",.editable,3)); XCTAssertTrue(state.visible)
        state.recordInteraction(4) // Return deliberately moves to a new form field.
        state.receive(report("next-field",.editable,4)); XCTAssertTrue(state.visible)
    }

}

final class KeyboardZoomViewportTests:XCTestCase {
    func testRemoteDesktopShowsTheWholeMacAndMapsOnlyThePicture() throws {
        let state = RemoteViewportState()
        state.prepare(session: Data([9]), fitDesktop: true)
        let phone = CGRect(x: 0, y: 0, width: 440, height: 956)
        let wide = CGSize(width: 2810, height: 1816)
        let content = DisplayViewMapping.unit
        let original = try XCTUnwrap(state.videoRect(video: wide, content: content, in: phone))
        XCTAssertEqual(original.width, phone.width, accuracy: 0.001)
        XCTAssertEqual(original.midY, phone.midY, accuracy: 0.001)
        XCTAssertNil(ReceiverViewport.normalized(.zero, in: original, inside: content))
        XCTAssertEqual(ReceiverViewport.normalized(CGPoint(x: original.maxX, y: original.minY),
                                                   in: original, inside: content), CGPoint(x: 1, y: 0))
        state.pinch(2, from: CGPoint(x: 220, y: 478), to: CGPoint(x: 220, y: 478),
                    video: wide, content: content, in: phone)
        XCTAssertTrue(state.canPan(video: wide, content: content, in: phone))
        state.updatePanel(size: phone.size)
        state.updatePanel(size: CGSize(width: 956, height: 440))
        XCTAssertEqual(state.videoRect(video: wide, content: content, in: phone), original)
        let native = CGSize(width: 1320, height: 2868)
        XCTAssertEqual(state.videoRect(video: native, content: content, in: phone), phone)
        state.prepare(session: Data([10]), fitDesktop: false)
        XCTAssertGreaterThan(try XCTUnwrap(state.videoRect(video: wide, content: content, in: phone)).width,
                             phone.width, "Second Display keeps its existing framing")
    }

    func testFreshTouchRequiresPictureButAReleaseMayClampToTheEdge() {
        let fit = CGRect(x: 0, y: 310, width: 390, height: 219)
        let margin = CGPoint(x: fit.midX, y: fit.minY - 10)
        XCTAssertNil(ReceiverViewport.normalized(margin, in: fit, inside: DisplayViewMapping.unit))
        XCTAssertEqual(ReceiverViewport.normalized(margin, in: fit), CGPoint(x: 0.5, y: 0))
        XCTAssertEqual(ReceiverViewport.normalized(CGPoint(x: fit.midX, y: fit.midY), in: fit,
                                                   inside: DisplayViewMapping.unit), CGPoint(x: 0.5, y: 0.5))
        XCTAssertNil(ReceiverViewport.normalized(CGPoint(x: fit.midX, y: fit.minY + fit.height * 0.1), in: fit,
                                                 inside: CGRect(x: 0, y: 0.2, width: 1, height: 0.6)))
    }
    func testKeyboardAvoidanceTracksCurrentOrientationAndIgnoresAccessoryOnly() {
        XCTAssertTrue(ReceiverViewport.hasSoftwareKeyboard(window:CGRect(x:0,y:0,width:430,height:900),viewport:CGRect(x:0,y:0,width:430,height:550)))
        XCTAssertTrue(ReceiverViewport.hasSoftwareKeyboard(window:CGRect(x:0,y:0,width:678,height:466),viewport:CGRect(x:0,y:0,width:678,height:225)))
        XCTAssertFalse(ReceiverViewport.hasSoftwareKeyboard(window:CGRect(x:0,y:0,width:430,height:900),viewport:CGRect(x:0,y:0,width:430,height:850)))
        XCTAssertFalse(ReceiverViewport.hasSoftwareKeyboard(window:CGRect(x:0,y:0,width:678,height:466),viewport:CGRect(x:0,y:0,width:678,height:466)))
    }

    func testFocusedViewportCoversEveryOrientationWithoutStretching() throws {
        for video in [CGSize(width:1440,height:900),CGSize(width:900,height:1440)] {
            for size in [CGSize(width:430,height:480),CGSize(width:900,height:160),CGSize(width:950,height:600)] {
                let bounds = CGRect(origin:.zero,size:size)
                var viewport = KeyboardZoomViewport()
                viewport.focus(CGRect(x:0.2,y:0.75,width:0.5,height:0.06),fallback:.zero)
                let rect = try XCTUnwrap(viewport.rect(video:video,in:bounds))
                XCTAssertLessThanOrEqual(rect.minX,bounds.minX);XCTAssertLessThanOrEqual(rect.minY,bounds.minY)
                XCTAssertGreaterThanOrEqual(rect.maxX,bounds.maxX);XCTAssertGreaterThanOrEqual(rect.maxY,bounds.maxY)
                XCTAssertEqual(rect.width/rect.height,video.width/video.height,accuracy:0.00001)
                let field = CGPoint(x:rect.minX+0.45*rect.width,y:rect.minY+0.78*rect.height)
                XCTAssertTrue(bounds.contains(field),"Focused edit area remains visible")
            }
        }
    }
    func testKeyboardFocusUsesThePictureInsideAPaddedVideoFrame() throws {
        let video = CGSize(width: 1600, height: 900)
        let display = CGSize(width: 900, height: 900)
        let content = DisplayViewMapping.aspectFit(display: display, video: video)
        let focus = CGPoint(x: 0.85, y: 0.7)
        let mapping = DisplayViewMapping(displayID: 1, content: content)
        let videoFocus = mapping.videoNormalized(focus)
        let bounds = CGRect(x: 12, y: 24, width: 350, height: 600)
        var viewport = KeyboardZoomViewport()
        viewport.focus(nil, fallback: videoFocus, content: content)
        XCTAssertEqual(viewport.center.x, focus.x, accuracy: 0.00001)
        XCTAssertEqual(viewport.center.y, focus.y, accuracy: 0.00001)
        let frame = try XCTUnwrap(viewport.videoRect(video: video, content: content, in: bounds))
        let activePicture = CGRect(x: frame.minX + content.minX * frame.width,
                                   y: frame.minY + content.minY * frame.height,
                                   width: content.width * frame.width, height: content.height * frame.height)
        let visiblePicture = activePicture.intersection(bounds)
        XCTAssertEqual(visiblePicture.width, bounds.width, accuracy: 0.00001)
        XCTAssertEqual(visiblePicture.height, bounds.height, accuracy: 0.00001)
        let target = CGPoint(x: frame.minX + videoFocus.x * frame.width, y: frame.minY + videoFocus.y * frame.height)
        XCTAssertTrue(bounds.contains(target))
        for point in [CGPoint(x: bounds.minX + 1, y: bounds.midY), CGPoint(x: bounds.maxX - 1, y: bounds.midY)] {
            XCTAssertNotNil(ReceiverViewport.normalized(point, in: frame, inside: content))
        }
    }

    func testPinchKeepsAnchorAndMapsDirectTouchIntoDesktop() throws {
        let video = CGSize(width:1440,height:900),bounds = CGRect(x:0,y:0,width:400,height:300)
        let point = CGPoint(x:200,y:150)
        var viewport = KeyboardZoomViewport();viewport.focus(nil,fallback:CGPoint(x:0.5,y:0.5))
        let before = try XCTUnwrap(viewport.rect(video:video,in:bounds))
        let x = (point.x-before.minX)/before.width,y = (point.y-before.minY)/before.height
        viewport.pinch(2,at:point,video:video,in:bounds)
        let after = try XCTUnwrap(viewport.rect(video:video,in:bounds))
        XCTAssertEqual((point.x-after.minX)/after.width,x,accuracy:0.00001)
        XCTAssertEqual((point.y-after.minY)/after.height,y,accuracy:0.00001)
        viewport.pan(CGPoint(x:20,y:-30),video:video,in:bounds)
        let panned = try XCTUnwrap(viewport.rect(video:video,in:bounds))
        XCTAssertEqual(panned.minX-after.minX,20,accuracy:0.00001)
        XCTAssertEqual(panned.minY-after.minY,-30,accuracy:0.00001)
    }
    func testBoundsClampingZoomLimitsAndBadMetadata() throws {
        var viewport = KeyboardZoomViewport()
        let video = CGSize(width:1000,height:2000),bounds = CGRect(x:0,y:0,width:400,height:300)
        viewport.focus(CGRect(x:CGFloat.nan,y:0,width:1,height:1),fallback:CGPoint(x:0.5,y:0.5))
        viewport.pinch(100,at:CGPoint(x:200,y:150),video:video,in:bounds)
        XCTAssertEqual(viewport.zoom,6)
        viewport.pan(CGPoint(x:1e6,y:-1e6),video:video,in:bounds)
        let rect = try XCTUnwrap(viewport.rect(video:video,in:bounds))
        XCTAssertTrue(rect.contains(bounds))
        viewport.pinch(0.001,at:.zero,video:video,in:bounds);XCTAssertEqual(viewport.zoom,1)
        viewport.pinch(.nan,at:.zero,video:video,in:bounds);XCTAssertEqual(viewport.zoom,1)
        XCTAssertNil(viewport.rect(video:.zero,in:bounds))
        viewport.focus(nil,fallback:CGPoint(x:0.2,y:0.8));XCTAssertEqual(viewport.zoom,1)
    }

    func testRemoteZoomStartsAtFillAndPinchAndPanKeepCoordinatesAligned() throws {
        let video = CGSize(width: 1600, height: 900)
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 320)
        let anchor = CGPoint(x: 240, y: 175)
        var viewport = KeyboardZoomViewport()
        let before = try XCTUnwrap(viewport.rect(video: video, in: bounds))
        XCTAssertEqual(before.height, bounds.height)
        XCTAssertGreaterThan(before.width, bounds.width)
        viewport.pinch(2, at: anchor, video: video, in: bounds)
        let after = try XCTUnwrap(viewport.rect(video: video, in: bounds))
        XCTAssertEqual((anchor.x - after.minX) / after.width, (anchor.x - before.minX) / before.width, accuracy: 0.00001)
        XCTAssertEqual((anchor.y - after.minY) / after.height, (anchor.y - before.minY) / before.height, accuracy: 0.00001)
        viewport.pan(CGPoint(x: 30, y: -20), video: video, in: bounds)
        let panned = try XCTUnwrap(viewport.rect(video: video, in: bounds))
        XCTAssertEqual(panned.minX - after.minX, 30, accuracy: 0.00001)
        XCTAssertEqual(panned.minY - after.minY, -20, accuracy: 0.00001)
        viewport.pinch(0.1, at: anchor, video: video, in: bounds)
        let minimum = try XCTUnwrap(viewport.rect(video: video, in: bounds))
        XCTAssertEqual(minimum.size, before.size)
        XCTAssertTrue(minimum.contains(bounds), "Zooming out keeps the display filled after panning")
    }

    func testRemotePinchFollowsMovingCentroidAndSeparatePanKeepsManualCrop() throws {
        let state = RemoteViewportState()
        let session = Data([1])
        state.prepare(session: session)
        let video = CGSize(width: 1600, height: 900)
        let content = DisplayViewMapping.aspectFit(display: CGSize(width: 1200, height: 900), video: video)
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
        let origin = CGPoint(x: 198, y: 142), moved = CGPoint(x: 232, y: 163)
        let first = try XCTUnwrap(state.videoRect(video: video, content: content, in: bounds))
        XCTAssertFalse(state.canPan(video: video, content: content, in: bounds))
        state.pinch(2, from: origin, to: moved, video: video, content: content, in: bounds)
        let zoomed = try XCTUnwrap(state.videoRect(video: video, content: content, in: bounds))
        XCTAssertEqual((origin.x - first.minX) / first.width, (moved.x - zoomed.minX) / zoomed.width, accuracy: 0.00001)
        XCTAssertEqual((origin.y - first.minY) / first.height, (moved.y - zoomed.minY) / zoomed.height, accuracy: 0.00001)
        XCTAssertTrue(state.canPan(video: video, content: content, in: bounds))
        state.pan(CGPoint(x: -25, y: 20), video: video, content: content, in: bounds)
        let panned = try XCTUnwrap(state.videoRect(video: video, content: content, in: bounds))
        XCTAssertEqual(panned.minX, zoomed.minX - 25, accuracy: 0.00001)
        XCTAssertEqual(panned.minY, zoomed.minY + 20, accuracy: 0.00001)
        state.prepare(session: session)
        XCTAssertEqual(state.videoRect(video: video, content: content, in: bounds), panned)
        state.pinch(0.01, from: moved, to: moved, video: video, content: content, in: bounds)
        XCTAssertFalse(state.canPan(video: video, content: content, in: bounds))
        XCTAssertEqual(state.videoRect(video: video, content: content, in: bounds), first)
    }

    func testConnectedFramingFillsBothDuoPanelsAndMapsTouches() throws {
        let video = CGSize(width: 1600, height: 900)
        let display = CGSize(width: 1024, height: 768)
        let content = DisplayViewMapping.aspectFit(display: display, video: video)
        let portraitVideo = CGSize(width: 900, height: 1600)
        let portraitContent = DisplayViewMapping.aspectFit(display: display, video: portraitVideo)
        let points = [CGPoint.zero, CGPoint(x: 1, y: 0), CGPoint(x: 0, y: 1),
                      CGPoint(x: 1, y: 1), CGPoint(x: 0.5, y: 0.5)]
        for session in [nil, Data([1]), Data([2])] {
            let state = RemoteViewportState()
            state.prepare(session: session)
            for size in [CGSize(width: 1398, height: 2034), CGSize(width: 2034, height: 1398),
                         CGSize(width: 2008, height: 2854), CGSize(width: 2854, height: 2008),
                         CGSize(width: 390, height: 844), display] {
                let viewport = CGRect(origin: CGPoint(x: 12, y: 24), size: size)
                state.updatePanel(size: size)
                for (source, picture) in [(video, content), (portraitVideo, portraitContent),
                                          (display, DisplayViewMapping.unit)] {
                    let frame = try XCTUnwrap(state.videoRect(video: source, content: picture, in: viewport))
                    XCTAssertEqual(frame.width / source.width, frame.height / source.height, accuracy: 0.00001)
                    let desktop = CGRect(x: frame.minX + picture.minX * frame.width,
                                         y: frame.minY + picture.minY * frame.height,
                                         width: picture.width * frame.width, height: picture.height * frame.height)
                    let visible = viewport.intersection(desktop)
                    XCTAssertEqual(visible.width, viewport.width, accuracy: 0.00001)
                    XCTAssertEqual(visible.height, viewport.height, accuracy: 0.00001)
                    if size == display {
                        XCTAssertEqual(desktop.width, viewport.width, accuracy: 0.00001)
                        XCTAssertEqual(desktop.height, viewport.height, accuracy: 0.00001)
                    }
                    let mapping = DisplayViewMapping(displayID: 1, content: picture)
                    for point in points {
                        let hit = CGPoint(x: visible.minX + point.x * visible.width,
                                          y: visible.minY + point.y * visible.height)
                        let videoPoint = try XCTUnwrap(ReceiverViewport.normalized(hit, in: frame))
                        let mapped = mapping.displayNormalized(x: videoPoint.x, y: videoPoint.y)
                        XCTAssertEqual(mapped.x, (hit.x - desktop.minX) / desktop.width, accuracy: 0.00001)
                        XCTAssertEqual(mapped.y, (hit.y - desktop.minY) / desktop.height, accuracy: 0.00001)
                    }
                }
            }
        }
    }

    func testRemoteReconnectKeepsCropUntilANewSessionStarts() {
        let state = RemoteViewportState()
        let session = Data([1])
        let display = CGSize(width: 1024, height: 768)
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 800)
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        state.prepare(session: session)
        state.pinch(2, from: center, to: center, video: display, content: DisplayViewMapping.unit, in: bounds)
        state.prepare(session: nil)
        state.prepare(session: session)
        XCTAssertEqual(state.zoom.zoom, 2, "temporary disconnect keeps the crop")
        state.prepare(session: Data([2]))
        XCTAssertEqual(state.zoom.zoom, 1, "another session starts at its default")
        XCTAssertEqual(RemoteViewportState.pictureRect(CGRect(x: -1, y: 0, width: 1, height: 1)), DisplayViewMapping.unit)
    }

    func testRemoteMatchPinchKeepsProportionsAndReturnsToEdgeToEdge() throws {
        let state = RemoteViewportState()
        state.prepare(session: Data([1]))
        let video = CGSize(width: 4112, height: 2658)
        let bounds = CGRect(x: 0, y: 0, width: 2008, height: 2854)
        let origin = CGPoint(x: bounds.midX, y: bounds.midY)
        let destination = CGPoint(x: origin.x + 35, y: origin.y - 25)
        let content = DisplayViewMapping.unit
        let frame = try XCTUnwrap(state.videoRect(video: video, content: content, in: bounds))
        XCTAssertEqual(frame.height, bounds.height, accuracy: 0.00001)
        XCTAssertGreaterThan(frame.width, bounds.width)
        XCTAssertEqual(frame.width / frame.height, video.width / video.height, accuracy: 0.00001)
        state.pinch(1.2, from: origin, to: destination, video: video, content: content, in: bounds)
        let firstZoom = try XCTUnwrap(state.videoRect(video: video, content: content, in: bounds))
        XCTAssertEqual((destination.x - firstZoom.minX) / firstZoom.width, 0.5, accuracy: 0.00001)
        XCTAssertEqual((destination.y - firstZoom.minY) / firstZoom.height, 0.5, accuracy: 0.00001)
        XCTAssertTrue(state.canPan(video: video, content: content, in: bounds))
        XCTAssertEqual(firstZoom.width / firstZoom.height, video.width / video.height, accuracy: 0.00001)
        state.pan(CGPoint(x: 100, y: 100), video: video, content: content, in: bounds)
        state.pinch(0.01, from: destination, to: destination, video: video, content: content, in: bounds)
        XCTAssertFalse(state.canPan(video: video, content: content, in: bounds))
        let zoomedOut = try XCTUnwrap(state.videoRect(video: video, content: content, in: bounds))
        XCTAssertEqual(zoomedOut.size, frame.size)
        XCTAssertEqual(zoomedOut.intersection(bounds).width, bounds.width, accuracy: 0.00001)
        XCTAssertEqual(zoomedOut.intersection(bounds).height, bounds.height, accuracy: 0.00001)
    }

    func testRemoteMatchFollowsPointerAtMinimumZoomWithoutTakingOverManualZoom() throws {
        let state = RemoteViewportState()
        state.prepare(session: Data([1]))
        let video = CGSize(width: 4112, height: 2658)
        let bounds = CGRect(x: 0, y: 0, width: 2008, height: 2854)
        let content = DisplayViewMapping.unit
        let pointer = CGPoint(x: 0.94, y: 0.5)
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        XCTAssertFalse(state.canPan(video: video, content: content, in: bounds))
        XCTAssertTrue(state.reveal(pointer: pointer, video: video, content: content, in: bounds))
        let following = try XCTUnwrap(state.videoRect(video: video, content: content, in: bounds))
        XCTAssertTrue(bounds.contains(CGPoint(x: following.minX + pointer.x * following.width, y: bounds.midY)))
        XCTAssertFalse(state.canPan(video: video, content: content, in: bounds), "two-finger scrolling stays available at minimum zoom")
        state.pinch(1.2, from: center, to: center, video: video, content: content, in: bounds)
        XCTAssertFalse(state.reveal(pointer: CGPoint(x: 0.05, y: 0.5), video: video, content: content, in: bounds))
    }

    func testTrackpadPointerPansAManuallyZoomedViewportOnlyWhenAsked() throws {
        let state = RemoteViewportState()
        state.prepare(session: Data([1]))
        let video = CGSize(width: 1920, height: 1080), bounds = CGRect(x: 0, y: 0, width: 844, height: 390)
        let content = DisplayViewMapping.unit, center = CGPoint(x: bounds.midX, y: bounds.midY)
        state.pinch(3, from: center, to: center, video: video, content: content, in: bounds)
        let zoomed = try XCTUnwrap(state.videoRect(video: video, content: content, in: bounds))
        let pointer = CGPoint(x: 0.95, y: 0.5)
        func shown(_ frame: CGRect) -> Bool { bounds.contains(CGPoint(x: frame.minX + pointer.x * frame.width, y: frame.minY + pointer.y * frame.height)) }
        XCTAssertFalse(shown(zoomed))
        XCTAssertFalse(state.reveal(pointer: pointer, video: video, content: content, in: bounds))
        XCTAssertEqual(state.videoRect(video: video, content: content, in: bounds), zoomed)
        XCTAssertTrue(state.reveal(pointer: pointer, video: video, content: content, in: bounds, followingManualZoom: true))
        XCTAssertTrue(shown(try XCTUnwrap(state.videoRect(video: video, content: content, in: bounds))))
        XCTAssertTrue(state.manuallyZoomed)
    }

    func testCroppedPaneCanRevealPointerNearBothCroppedEdges() throws {
        for panel in [CGSize(width: 1000, height: 750), CGSize(width: 872, height: 600)] {
            let pane = CGRect(x: 0, y: 0, width: panel.width, height: (panel.height * 0.5).rounded())
            let bounds = CGRect(origin: .zero, size: pane.size)
            let state = RemoteViewportState()
            state.updatePanel(size: bounds.size)
            for y in [0.05, 0.95] {
                let pointer = CGPoint(x: 0.5, y: y)
                XCTAssertTrue(state.reveal(pointer: pointer, video: panel, content: DisplayViewMapping.unit, in: bounds))
                let frame = try XCTUnwrap(state.videoRect(video: panel, content: DisplayViewMapping.unit, in: bounds))
                XCTAssertTrue(bounds.contains(CGPoint(x: frame.midX, y: frame.minY + y * frame.height)))
                XCTAssertEqual(frame.intersection(bounds).height, bounds.height, accuracy: 0.01)
            }
        }
    }

    func testRemoteFramingResetsWhenChangingPanelsAndKeepsZoomOnSamePanel() throws {
        let state = RemoteViewportState()
        let session = Data([1])
        let source = CGSize(width: 4112, height: 2658)
        let panels = [CGSize(width: 1398, height: 2034), CGSize(width: 1878, height: 2670),
                      CGSize(width: 2670, height: 1878), CGSize(width: 2034, height: 1398)]
        state.prepare(session: session)
        for panel in panels + [panels[0]] {
            state.updatePanel(size: panel)
            XCTAssertEqual(state.zoom.zoom, 1)
            XCTAssertFalse(state.manuallyZoomed)
            let bounds = CGRect(origin: .zero, size: panel)
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            let frame = try XCTUnwrap(state.videoRect(video: source, content: DisplayViewMapping.unit, in: bounds))
            XCTAssertEqual(frame.width / frame.height, source.width / source.height, accuracy: 0.00001)
            XCTAssertEqual(frame.intersection(bounds).width, bounds.width, accuracy: 0.01)
            XCTAssertEqual(frame.intersection(bounds).height, bounds.height, accuracy: 0.01)
            state.pinch(2, from: center, to: center, video: source, content: DisplayViewMapping.unit, in: bounds)
            state.updatePanel(size: panel)
            state.prepare(session: session)
            XCTAssertEqual(state.zoom.zoom, 2)
            XCTAssertTrue(state.manuallyZoomed)
        }
    }

    func testFocusGeometryIsOptionalForExistingPeersAndDoesNotBypassIntent() throws {
        let old = Data(#"{"token":"field","kind":"editable","interaction":1,"phoneIntent":true}"#.utf8)
        let report = try JSONDecoder().decode(KeyboardFocusReport.self,from:old)
        XCTAssertNil(report.region)
        let new = KeyboardFocusReport(token:"field",kind:.editable,interaction:1,phoneIntent:true,region:CGRect(x:0.2,y:0.8,width:0.5,height:0.05))
        XCTAssertEqual(try JSONDecoder().decode(KeyboardFocusReport.self,from:JSONEncoder().encode(new)),new)
        var state = KeyboardPresentationState();state.receive(new);XCTAssertTrue(state.visible)
        state.dismiss();state.receive(new);XCTAssertFalse(state.visible)
        state.receive(.init(token:"secure",kind:.secure,interaction:2,phoneIntent:true,region:.zero));XCTAssertFalse(state.visible)
    }
}
