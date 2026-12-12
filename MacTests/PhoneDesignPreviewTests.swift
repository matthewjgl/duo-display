import XCTest
import SwiftUI
import Network
import dnssd

@MainActor final class PhoneDesignPreviewTests:XCTestCase {
    func testCompactAndAccessibleLayoutPolicies() {
        XCTAssertEqual(PhoneLayoutPolicy.columns(width:402,height:874,accessibility:false),1)
        XCTAssertEqual(PhoneLayoutPolicy.columns(width:874,height:402,accessibility:false),2)
        XCTAssertEqual(PhoneLayoutPolicy.columns(width:874,height:402,accessibility:true),1)
        XCTAssertEqual(PhoneLayoutPolicy.columns(width:600,height:320,accessibility:false),1)
        func homeLayout(_ width: CGFloat, _ height: CGFloat, _ size: DynamicTypeSize = .large) -> PhoneDashboardLayout {
            PhoneDashboardLayout(size: CGSize(width: width, height: height), textSize: size)
        }
        XCTAssertFalse(homeLayout(466, 678).roomy)
        XCTAssertFalse(homeLayout(780, 350).roomy)
        XCTAssertTrue(homeLayout(669, 951).roomy)
        XCTAssertTrue(homeLayout(951, 669).roomy)
        XCTAssertFalse(homeLayout(951, 669, .accessibility1).roomy)
    }
    func testHumanErrorCopyKeepsTechnicalDetailsOutOfNormalFlow() {
        XCTAssertTrue(PhoneErrorCopy.summary("Pairing rejected").contains("approved"))
        XCTAssertTrue(PhoneErrorCopy.summary("NWError.posix timeout").contains("awake"))
        XCTAssertFalse(PhoneErrorCopy.summary("NWError -65570 at 192.168.1.1").contains("192.168"))
        XCTAssertTrue(PhoneErrorCopy.summary("Unknown failure").contains("Diagnostics"))
    }

    func testFirstRunDiscoveryErrorsDistinguishPermissionAndOrdinaryNetworkFailures() {
        let denied = DiscoveryGuidance.failure(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied)), on: .phone)
        XCTAssertEqual(PhoneErrorCopy.summary(denied), "Local discovery is blocked. Check Local Network access in Settings.")
        for error in [NWError.posix(.ENETDOWN), .posix(.ETIMEDOUT)] {
            XCTAssertEqual(PhoneErrorCopy.summary(DiscoveryGuidance.failure(error, on: .phone)),
                           "Local discovery is unavailable. Check the network and refresh Nearby Macs.")
        }
    }
    func testNarrowSpeedControlAndAccessiblePrimaryActionRender() throws {
        let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/build10-ui-fixes-20261111/native-previews")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        for width in [240.0,280.0,330.0,600.0] {
            try render(TrackpadSpeedControl().padding(16).frame(width:width)
                .background(Color(nsColor:.windowBackgroundColor)),to:root.appendingPathComponent("speed-\(Int(width)).png"))
        }
        for size in [DynamicTypeSize.large,.xxxLarge,.accessibility5] {
            try render(PhoneMacChoiceRow(name:"Matthew’s MacBook Pro with a long name",detail:"Ready to connect",actionTitle:"Connect",enabled:true,busy:false,action:{})
                .padding(16).frame(width:320).environment(\.dynamicTypeSize,size)
                .background(Color(nsColor:.windowBackgroundColor)),to:root.appendingPathComponent("connect-\(size).png"))
        }
    }
    func testNativeDirectionPreviewsPortraitLandscapeAndLargeText() throws {
        let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/iphone-ui-polish-20261111/direction")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        for (name,width,height,size) in [("home-portrait",402.0,760.0,DynamicTypeSize.large),("home-landscape",820,340,.large),("home-accessibility",402,1000,.accessibility2)] {
            let header = PhoneWorkspaceHeader(name:"Matthew’s iPhone",title:"Choose your Mac",detail:"Your desktop, with a little more room.",compact:height<540)
            let rows = VStack(alignment:.leading,spacing:12) {
                Text("Available Macs").font(.headline)
                PhoneMacChoiceRow(name:"Matthew’s MacBook Pro",detail:"Ready to connect",actionTitle:"Connect",enabled:true,busy:false,action:{})
                Divider()
                PhoneMacChoiceRow(name:"Studio Mac with a longer name",detail:"Approval required",actionTitle:"Pair & Connect",enabled:true,busy:false,action:{})
            }.padding(20).background(Color.primary.opacity(0.04),in:RoundedRectangle(cornerRadius:16))
            let content = Group {
                if height<540 { HStack(alignment:.top,spacing:28) { header.frame(width:260);rows } }
                else { VStack(alignment:.leading,spacing:28) { header;rows;Spacer(minLength:0) } }
            }.padding(24).frame(width:width,height:height,alignment:.top).background(Color(nsColor:.windowBackgroundColor)).environment(\.dynamicTypeSize,size)
            try render(content,to:root.appendingPathComponent(name+".png"))
        }
        for (name,width,height) in [("pairing-portrait",402.0,620.0),("pairing-landscape",820,340)] {
            try render(PhonePairingContent(name:"Matthew’s MacBook Pro",code:"417 829",approved:false,approve:{},cancel:{})
                .frame(width:width,height:height).background(Color(nsColor:.windowBackgroundColor)),to:root.appendingPathComponent(name+".png"))
        }
    }
    func testHomeDashboardRendersAtDuoSizes() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let root = repo.appendingPathComponent("build/home-dashboard-20261127/native-previews")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let logo = try XCTUnwrap(NSImage(contentsOf: repo.appendingPathComponent("iOS/Assets.xcassets/AppLogo.imageset/applogo.png")))
        let mockup = PhoneHomeSnapshot.mockup
        let examples: [(String, CGFloat, CGFloat, DynamicTypeSize, PhoneHomeSnapshot)] = [
            ("front", 402, 590, .large, mockup),
            ("inner-portrait", 700, 900, .large, mockup),
            ("inner-landscape", 900, 620, .large, mockup),
            ("front-accessibility3", 402, 1500, .accessibility3, mockup),
            ("front-remote-only", 402, 590, .large, PhoneHomeSnapshot(
                mac: .init(name: "JGL’s MacBook Pro", presence: .online, latencyMs: 160),
                ready: [.remoteAccess, .secondDisplay])),
            ("front-unknown", 402, 590, .large, PhoneHomeSnapshot(
                mac: .init(name: "Studio Mac mini with a long device name", presence: .checking),
                alerts: ["Couldn’t verify this Mac on your local network."])),
            ("front-empty", 402, 590, .large, PhoneHomeSnapshot())
        ]
        for (name, width, height, type, snapshot) in examples {
            try renderHosted(PhoneHomeDashboard(snapshot: snapshot, logo: Image(nsImage: logo), canConnect: true) { EmptyView() }
                .environment(\.dynamicTypeSize, type),
                size: CGSize(width: width, height: height), to: root.appendingPathComponent(name + ".png"))
        }
    }

    func testStudioHomeRendersEachPreviewAndConnectionState() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let root = repo.appendingPathComponent("build/studio-home/native-previews")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let logo = try XCTUnwrap(NSImage(contentsOf: repo.appendingPathComponent("iOS/Assets.xcassets/AppLogo.imageset/applogo.png")))
        // A drawn stand-in desktop, never a capture or the mockup's artwork.
        let picture = MacScreenPicture(image: try XCTUnwrap(MacScreenPreview.fixtureImage()),
                                       capturedAt: Date().addingTimeInterval(-11 * 60))
        let online = PhoneHomeSnapshot(mac: .init(name: "JGL’s MacBook Pro", presence: .online, latencyMs: 23),
                                       ready: [.wifi, .secondDisplay, .remoteAccess],
                                       unavailable: [.wiredUSB: "Unverified"])
        var offline = PhoneHomeSnapshot(mac: .init(name: "JGL’s MacBook Pro", presence: .offline),
                                        unavailable: [.wifi: "Mac not found", .remoteAccess: "Not set up", .wiredUSB: "Unverified",
                                                      .secondDisplay: "Mac not reachable"])
        offline.trackpadUnavailable = "Mac not reachable"
        var connected = online
        connected.session = .connected(.wifi)
        let failure = MacWidgetSnapshot.Failure("Keep SideExtend open on your Mac.", kind: .unreachable)
        let offOnMac = MacWidgetSnapshot.Failure("On your Mac, turn on Remote Control and Allow widget snapshots in SideExtend.")
        let examples: [(String, CGFloat, CGFloat, DynamicTypeSize, PhoneHomeSnapshot, PhoneHomeScreenPreview)] = [
            ("fresh", 402, 874, .large, online, .init(picture: picture, previewsOn: true)),
            ("refreshing", 402, 874, .large, online, .init(picture: picture, refreshing: true, previewsOn: true)),
            ("stale-failed", 402, 874, .large, online, .init(picture: picture, failure: failure, previewsOn: true)),
            ("offline-stale", 402, 874, .large, offline, .init(picture: picture, previewsOn: true)),
            ("missing", 402, 874, .large, online, .init(previewsOn: true)),
            ("previews-off", 402, 874, .large, online, .init(previewsOn: false)),
            ("previews-off-small", 402, 590, .large, online, .init(previewsOn: false)),
            ("off-on-mac", 402, 874, .large, online, .init(picture: picture, failure: offOnMac, previewsOn: true)),
            ("connected", 402, 874, .large, connected, .init(picture: picture, previewsOn: true)),
            ("no-mac", 402, 874, .large, PhoneHomeSnapshot(), .init()),
            ("small-front", 402, 590, .large, online, .init(picture: picture, previewsOn: true)),
            ("se-width", 320, 568, .large, offline, .init(picture: picture, failure: failure, previewsOn: true)),
            ("accessibility3", 402, 2200, .accessibility3, online, .init(picture: picture, previewsOn: true)),
            ("inner-landscape", 900, 620, .large, online, .init(picture: picture, previewsOn: true)),
        ]
        for (name, width, height, type, snapshot, preview) in examples {
            try renderHosted(PhoneHomeStudio(snapshot: snapshot, preview: preview, logo: Image(nsImage: logo), canConnect: true) { EmptyView() }
                .environment(\.dynamicTypeSize, type),
                size: CGSize(width: width, height: height), to: root.appendingPathComponent(name + ".png"))
        }
    }

    /// Studio at real screen sizes (safe areas removed). Each render must fit
    /// without scrolling; `studio-fit/native-previews` holds the evidence.
    func testStudioHomeFitsCommonScreensWithoutScrolling() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let root = repo.appendingPathComponent("build/studio-fit/native-previews")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let logo = try XCTUnwrap(NSImage(contentsOf: repo.appendingPathComponent("iOS/Assets.xcassets/AppLogo.imageset/applogo.png")))
        let picture = MacScreenPicture(image: try XCTUnwrap(MacScreenPreview.fixtureImage()),
                                       capturedAt: Date().addingTimeInterval(-6 * 3600))
        // The owner's reported state: reachable only through Remote Access.
        var relayOnly = PhoneHomeSnapshot(mac: .init(name: "JGL’s MacBook Pro", presence: .online, latencyMs: 195),
                                          ready: [.secondDisplay, .remoteAccess],
                                          unavailable: [.wifi: "Mac not found", .wiredUSB: "Unverified"])
        relayOnly.trackpadUnavailable = nil
        var offline = PhoneHomeSnapshot(mac: .init(name: "JGL’s MacBook Pro", presence: .offline),
                                        unavailable: [.wifi: "Mac not found", .remoteAccess: "Checking…", .wiredUSB: "Unverified",
                                                      .secondDisplay: "Mac not reachable"])
        offline.trackpadUnavailable = "Mac not reachable"
        var connecting = relayOnly
        connecting.session = .connecting(.awayFromHome)
        let preview = PhoneHomeScreenPreview(picture: picture, previewsOn: true)
        typealias Example = (String, CGFloat, CGFloat, DynamicTypeSize, PhoneHomeSnapshot, PhoneHomeScreenPreview, Bool)
        let examples: [Example] = [
            ("duo-cover", 388, 678, .large, relayOnly, preview, false),
            ("duo-cover-connecting", 388, 678, .large, connecting, preview, true),
            ("duo-cover-xlarge", 388, 678, .xLarge, relayOnly, preview, false),
            ("duo-cover-no-mac", 388, 678, .large, PhoneHomeSnapshot(), .init(), false),
            ("iphone-portrait", 402, 778, .large, relayOnly, preview, false),
            ("iphone-se", 375, 647, .large, offline, preview, false),
            ("iphone-se-1st", 320, 548, .large, offline, preview, false),
            ("iphone-landscape", 750, 381, .large, relayOnly, preview, false),
            ("duo-inner-portrait", 744, 980, .large, relayOnly, preview, false),
            ("duo-inner-landscape", 980, 700, .large, relayOnly, preview, false),
            ("ipad-landscape", 1376, 980, .large, relayOnly, preview, false),
            ("accessibility2", 402, 778, .accessibility2, relayOnly, preview, false),
        ]
        for (name, width, height, type, snapshot, preview, card) in examples {
            try renderHosted(PhoneHomeStudio(snapshot: snapshot, preview: preview, logo: Image(nsImage: logo), canConnect: true) {
                if card {
                    PhoneHomeCard {
                        HStack { ProgressView(); Text("JGL’s MacBook Pro: Contacting the relay service…").font(.subheadline); Spacer() }
                    }
                }
            }
            .environment(\.dynamicTypeSize, type),
            size: CGSize(width: width, height: height), to: root.appendingPathComponent(name + ".png"))
        }
    }

    func testStudioTilesFitOrFallBackToRows() {
        XCTAssertEqual(StudioTileWidth(contentWidth: 349, spacing: 8, textSize: .large)?.single, 81)
        XCTAssertNotNil(StudioTileWidth(contentWidth: 292, spacing: 8, textSize: .large), "320-point screens keep the grid")
        XCTAssertNil(StudioTileWidth(contentWidth: 349, spacing: 8, textSize: .xxxLarge))
        XCTAssertNil(StudioTileWidth(contentWidth: 900, spacing: 8, textSize: .accessibility1), "Accessibility sizes use rows")
        XCTAssertEqual(StudioLayout(size: CGSize(width: 377, height: 650), textSize: .large), .stacked)
        XCTAssertEqual(StudioLayout(size: CGSize(width: 750, height: 381), textSize: .large), .sideBySide)
        XCTAssertEqual(StudioLayout(size: CGSize(width: 744, height: 980), textSize: .large), .stacked)
        XCTAssertEqual(StudioLayout(size: CGSize(width: 750, height: 381), textSize: .accessibility1), .stacked)
    }

    func testStudioPreviewKeepsTheMacScreenShape() {
        XCTAssertEqual(StudioFit.heroAspect(width: nil, height: nil), 1.6, "16:10 before the first picture")
        XCTAssertEqual(StudioFit.heroAspect(width: 3024, height: 1964), 3024 / 1964, accuracy: 0.0001)
        XCTAssertEqual(StudioFit.heroAspect(width: 1920, height: 1080), 16 / 9, accuracy: 0.0001)
        XCTAssertEqual(StudioFit.heroAspect(width: 5120, height: 1440), 2.4, "32:9 is shown whole in a 2.4:1 frame")
        XCTAssertEqual(StudioFit.heroAspect(width: 1440, height: 2560), 1.25, "Portrait is shown whole in a 5:4 frame")
        // The screen area inside the frame's border keeps the shape both ways.
        let height = StudioFit.heroHeight(width: 352, aspect: 1.6)
        XCTAssertEqual((352 - 18) / (height - 18), 1.6, accuracy: 0.01)
        XCTAssertEqual(StudioFit.heroWidth(height: height, aspect: 1.6), 352, accuracy: 1)
    }

    func testHomeLatencyQualityAndHeadlineUseMeasuredValuesOnly() {
        func mac(_ ms: Double?) -> PhoneHomeSnapshot.Mac { .init(name: "Mac", presence: .online, latencyMs: ms) }
        XCTAssertEqual(mac(12).latencyQuality, "Ultra-low latency")
        XCTAssertEqual(mac(20).latencyQuality, "Low latency")
        XCTAssertEqual(mac(49.9).latencyQuality, "Low latency")
        XCTAssertEqual(mac(50).latencyQuality, "Moderate latency")
        XCTAssertEqual(mac(120).latencyQuality, "High latency")
        XCTAssertNil(mac(nil).latencyQuality)
        XCTAssertEqual(PhoneHomeSnapshot.Action.wifi.title, "Wi-Fi / LAN")
        XCTAssertEqual(PhoneHomeSnapshot.Action.wifi.tileTitle, "Wi-Fi / LAN")
        XCTAssertEqual(PhoneHomeSnapshot.Action.wifi.desktopRoute, .wifi)
        XCTAssertEqual(PhoneHomeSnapshot.Action.wifi.identifier, "desktop-availability-wifi")
        XCTAssertEqual(PhoneHomeSnapshot.Action.remoteAccess.desktopRoute, .awayFromHome)
        XCTAssertEqual(PhoneHomeSnapshot.Action.wiredUSB.desktopRoute, .usb)
        XCTAssertNil(PhoneHomeSnapshot.Action.secondDisplay.desktopRoute)
    }

    func testSecondDisplayUsesNearbyWhenAvailableAndRelayOnlyAsFallback() {
        XCTAssertEqual(SecondDisplayRoute.preferred(nearby: true, hasRelay: true), .nearby)
        XCTAssertEqual(SecondDisplayRoute.preferred(nearby: true, hasRelay: false), .nearby)
        XCTAssertEqual(SecondDisplayRoute.preferred(nearby: false, hasRelay: true), .awayFromHome)
        XCTAssertEqual(SecondDisplayRoute.preferred(nearby: false, hasRelay: false), .nearby)
    }

    func testHomeBestRouteUsesOnlyReadyDesktopActionsInPriorityOrder() {
        var snapshot = PhoneHomeSnapshot(ready: [.secondDisplay])
        XCTAssertNil(snapshot.bestAvailableRoute)
        snapshot.ready.insert(.remoteAccess)
        XCTAssertEqual(snapshot.bestAvailableRoute, .awayFromHome)
        snapshot.ready.insert(.wifi)
        XCTAssertEqual(snapshot.bestAvailableRoute, .wifi)
        snapshot.ready.insert(.wiredUSB)
        XCTAssertEqual(snapshot.bestAvailableRoute, .usb)
        snapshot.ready.remove(.wiredUSB)
        XCTAssertEqual(snapshot.bestAvailableRoute, .wifi)
    }

    /// ImageRenderer leaves ScrollView content blank; a hosting view draws the
    /// real scrolling screen at its top offset.
    private func renderHosted<V: View>(_ view: V, size: CGSize, to url: URL) throws {
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                                                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
    }

    private func render<V:View>(_ view:V,to url:URL) throws {
        let renderer = ImageRenderer(content:view);renderer.scale = 2
        let image = try XCTUnwrap(renderer.nsImage)
        let bitmap = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        try XCTUnwrap(bitmap.representation(using:.png,properties:[:])).write(to:url)
    }
}
