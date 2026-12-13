import XCTest
import SwiftUI
import CoreImage.CIFilterBuiltins

/// The SideExtend Mac look. Checks what a user sees (cards stay dark in a light
/// window; the menu bar mark is a tintable template with a badge only while
/// streaming) and renders the restyled pieces to build/previews for review
/// beside the phone renders. Views that need live services (SenderController,
/// RemoteAccessHost) are rebuilt here from the same styles with fixture data.
@MainActor final class MacThemePreviewTests: XCTestCase {
    private let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    private var previews: URL { repo.appendingPathComponent("build/previews") }
    private let menuBarCanvas = CGSize(width: 22, height: 18)

    // MARK: Behavior

    func testMacAppVersionFormatsMarketingVersionAndBuildNumber() {
        XCTAssertEqual(
            MacAppVersion.label(info: ["CFBundleShortVersionString": "1.0.50", "CFBundleVersion": "64"]),
            "1.0.50 (64)")
        XCTAssertEqual(
            MacAppVersion.label(info: ["CFBundleShortVersionString": "1.0.50"]),
            "1.0.50")
        XCTAssertEqual(
            MacAppVersion.label(info: ["CFBundleVersion": "64"]),
            "Build 64")
        XCTAssertEqual(MacAppVersion.label(info: nil), "Unknown")
    }

    func testCardsStayDarkInALightWindow() throws {
        let width: CGFloat = 420
        let view = DuoMacCard("Allow the connection", symbol: "lock.shield") {
            Text("Screen Recording")
            DuoMacStatusPill(title: "Connected", color: MacTheme.green)
        }
        .padding(20)
        .background(Color(white: 0.96))
        let (bitmap, size) = try renderHosted(view, width: width, name: "card-in-light-window")

        let inside = pixel(bitmap, x: width - 20 - 8, y: size.height / 2)
        let card = (14, 16, 24) // StudioPalette.tile
        XCTAssertEqual(Double(inside.0), Double(card.0), accuracy: 8)
        XCTAssertEqual(Double(inside.1), Double(card.1), accuracy: 8)
        XCTAssertEqual(Double(inside.2), Double(card.2), accuracy: 8)
        // Its text is light, not the light window's black.
        var brightest = 0
        for y in stride(from: 24, to: size.height - 24, by: 1) {
            for x in stride(from: 24, to: width - 24, by: 1) {
                let p = pixel(bitmap, x: x, y: y)
                brightest = max(brightest, (p.0 + p.1 + p.2) / 3)
            }
        }
        XCTAssertGreaterThan(brightest, 200)
    }

    func testMenuBarMarksAreTemplatesWithABadgeOnlyWhileStreaming() throws {
        var masks: [String: NSBitmapImageRep] = [:]
        for (set, stem) in [("MenuBarIcon", "menubar-icon"), ("MenuBarIconStreaming", "menubar-icon-streaming")] {
            let folder = repo.appendingPathComponent("Mac/Assets.xcassets/\(set).imageset")
            let contents = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("Contents.json"))) as? [String: Any])
            XCTAssertEqual((contents["properties"] as? [String: String])?["template-rendering-intent"], "template", set)
            for scale in 1...3 {
                let file = folder.appendingPathComponent(stem + (scale == 1 ? "" : "@\(scale)x") + ".png")
                let rep = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: file)), file.lastPathComponent)
                XCTAssertEqual(rep.pixelsWide, Int(menuBarCanvas.width) * scale, file.lastPathComponent)
                XCTAssertEqual(rep.pixelsHigh, Int(menuBarCanvas.height) * scale, file.lastPathComponent)
                var opaque = 0
                for y in 0..<rep.pixelsHigh {
                    for x in 0..<rep.pixelsWide {
                        let c = try XCTUnwrap(rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
                        if c.alphaComponent > 0 {
                            opaque += 1
                            // An alpha mask: macOS supplies the colour.
                            XCTAssertLessThan(c.redComponent + c.greenComponent + c.blueComponent, 0.01, file.lastPathComponent)
                        }
                    }
                }
                XCTAssertGreaterThan(opaque, rep.pixelsWide * rep.pixelsHigh / 4, file.lastPathComponent)
                if scale == 2 { masks[set] = rep }
            }
        }
        // The top-right corner holds the badge while streaming and is empty otherwise.
        func corner(_ rep: NSBitmapImageRep) -> Int {
            var count = 0
            for y in 0..<6 { for x in (rep.pixelsWide - 6)..<rep.pixelsWide where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 { count += 1 } }
            return count
        }
        XCTAssertEqual(corner(try XCTUnwrap(masks["MenuBarIcon"])), 0)
        XCTAssertGreaterThan(corner(try XCTUnwrap(masks["MenuBarIconStreaming"])), 12)

        try FileManager.default.createDirectory(at: previews, withIntermediateDirectories: true)
        for scale in [1, 2] {
            try renderImage(VStack(spacing: 0) {
                menuBarStrip(background: Color(white: 0.93), tint: .black)
                menuBarStrip(background: Color(white: 0.16), tint: .white)
            }, scale: CGFloat(scale), name: "menubar-\(scale)x")
        }
    }

    // MARK: Previews

    func testRestyledPiecesRender() throws {
        let column: CGFloat = 569 // ContentView's page column: 820 - 194 sidebar - 1 - 2 × 28

        try renderHosted(VStack(alignment: .leading, spacing: 16) {
            DuoMacCard("Picture & performance", symbol: "display") {
                Text("Display mode").font(.headline)
                Picker("Mode", selection: .constant(0)) { Text("Extend").tag(0); Text("Mirror").tag(1) }
                    .pickerStyle(.segmented)
                Text("Add an independent desktop beside your Mac.").font(.subheadline).foregroundStyle(.secondary)
                Toggle("Show latency next to the menu bar icon", isOn: .constant(true))
            }
            HStack(spacing: 10) {
                DuoMacStatusPill(title: "Connected", color: MacTheme.green)
                DuoMacStatusPill(title: "Ready to connect", color: MacTheme.idleIcon)
                Label("Ready to pair", systemImage: "checkmark.shield").macChip()
                Label("USB & Wi-Fi", systemImage: "antenna.radiowaves.left.and.right").macChip()
            }
        }
        .padding(28).toggleStyle(.switch).macSurface(), width: column + 56, name: "card-pill")

        try renderHosted(VStack(alignment: .leading, spacing: 16) {
            sessionCard(expanded: true)
            nearbyCard(name: "Studio iPad", symbol: "ipad", transport: "USB · WiFi", remembered: false)
            nearbyCard(name: "Kitchen iPhone", symbol: "iphone", transport: "Not connected · last seen yesterday", remembered: true)
        }
        .padding(28).macSurface(), width: column + 56, name: "session-row")

        try renderHosted(header.padding(28).macSurface(), width: 820, name: "header")

        try renderHosted(remotePage.padding(28).toggleStyle(.switch).macSurface(), width: column + 56, name: "remote-control")

        try renderHosted(VStack(alignment: .leading, spacing: 16) {
            DuoMacCard("Allow the connection", symbol: "lock.shield") {
                permissionRow("Screen Recording", granted: true, help: "Required to capture the display.")
                permissionRow("Accessibility", granted: false,
                              help: "Allows taps, drags and scrolling from your device. Enable SideExtend in Privacy & Security → Accessibility.")
                LocalNetworkPermissionRow(status: .denied, openSettings: {})
                Button("Recheck permissions") {}.controlSize(.small)
            }
            buttonSheet
        }
        .padding(28).macSurface(), width: column + 56, name: "permissions")

        try renderHosted(window, width: 820, height: 640, name: "window-displays")
    }

    // MARK: Fixtures (same styles as ContentView, fixture values)

    private var logo: Image {
        Image(nsImage: NSImage(contentsOf: repo.appendingPathComponent("Mac/Assets.xcassets/AppLogo.imageset/applogo@2x.png")) ?? NSImage())
    }

    private var window: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            VStack(spacing: 0) {
                pageHeader.padding(.horizontal, 28).padding(.top, 26).padding(.bottom, 20)
                VStack(alignment: .leading, spacing: 20) {
                    DuoWorkspaceOverview(connected: true, extended: true)
                    HStack {
                        Text("Your displays").font(.headline)
                        Text("2").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Spacer()
                        Label("USB & Wi-Fi", systemImage: "antenna.radiowaves.left.and.right").macChip()
                    }
                    sessionCard(expanded: false)
                    nearbyCard(name: "Studio iPad", symbol: "ipad", transport: "WiFi", remembered: false)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 28).padding(.bottom, 24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .clipped()
                Divider()
                HStack(spacing: 12) {
                    DuoMacStatusPill(title: "Connected", color: MacTheme.green)
                    Spacer()
                    Button("Check for Updates…") {}
                    Button("Quit") {}
                }
                .controlSize(.small)
                .padding(.horizontal, 24).padding(.vertical, 12)
            }
            .frame(maxWidth: .infinity)
        }
        .frame(width: 820, height: 640)
        .toggleStyle(.switch)
        .macSurface()
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 28) {
            sidebar.frame(height: 420)
            pageHeader
        }
    }

    private var sidebar: some View {
        let pages = [("Displays", "rectangle.on.rectangle"), ("Streaming", "display"), ("Remote Control", "globe"),
                     ("Preferences", "slider.horizontal.3"), ("Permissions", "lock.shield")]
        return VStack(alignment: .leading, spacing: 28) {
            MacWordmark(logo: logo).padding(.horizontal, 8).padding(.top, 10)
            VStack(alignment: .leading, spacing: 8) {
                Text("Workspace").macSectionTitle().padding(.horizontal, 10)
                ForEach(pages, id: \.0) { title, symbol in
                    Button {} label: {
                        HStack(spacing: 10) {
                            Image(systemName: symbol).frame(width: 18)
                                .foregroundColor(title == "Displays" ? MacTheme.accent : nil)
                            Text(title)
                            Spacer(minLength: 0)
                            if title == "Permissions" {
                                Text("1").font(.caption2.weight(.bold))
                                    .padding(.horizontal, 5).padding(.vertical, 2)
                                    .background(Capsule().fill(Color.orange.opacity(0.16)))
                            }
                        }
                    }
                    .buttonStyle(MacSidebarItemStyle(selected: title == "Displays"))
                }
            }
            Spacer()
            Button {} label: {
                MacRow(chevron: true) {
                    MacIconWell(symbol: "lock.shield", tint: .orange)
                } content: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Finish setup").font(.caption.weight(.semibold))
                        Text("1 permission needed").font(.caption2).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(10).macCard()
            }
            .buttonStyle(.plain)
        }
        .padding(14).frame(width: 194).frame(maxHeight: .infinity)
    }

    private var pageHeader: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Displays").font(.system(size: 25, weight: .bold))
                Text("Connect a device. Make room for what’s next.").font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            Label("Ready to pair", systemImage: "checkmark.shield").macChip()
            Button {} label: { Label("Arrange Displays…", systemImage: "rectangle.3.group") }
        }
    }

    private func sessionCard(expanded: Bool) -> some View {
        MacRow(alignment: .top) {
            MacIconWell(symbol: "iphone", tint: MacTheme.green)
        } content: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Circle().fill(MacTheme.green).frame(width: 9, height: 9)
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("JGL’s iPhone")
                        Text("17 Pro").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                Text("USB").font(.caption).foregroundStyle(.secondary)
                DisclosureGroup("Connection details", isExpanded: .constant(expanded)) {
                    Text("Extending · 2556×1179").font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        Text("12 ms").foregroundStyle(MacTheme.green)
                        Text("·").foregroundStyle(.secondary)
                        Text("60 fps").foregroundStyle(MacTheme.green)
                    }
                    .font(.system(.callout, design: .monospaced).weight(.semibold))
                    Text("Measured on the phone").font(.caption2).foregroundStyle(.secondary)
                }
            }
        } trailing: {
            Button {} label: { Image(systemName: "pencil") }.controlSize(.small)
            Button {} label: { Image(systemName: "power") }.controlSize(.small)
            Button {} label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }.controlSize(.small)
            Button("Disconnect") {}.controlSize(.small)
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .leading)
        .macCard()
    }

    private func nearbyCard(name: String, symbol: String, transport: String, remembered: Bool) -> some View {
        MacRow {
            MacIconWell(symbol: symbol, tint: remembered ? MacTheme.idleIcon : MacTheme.accent)
        } content: {
            VStack(alignment: .leading, spacing: 5) {
                Text(name).font(.headline)
                if remembered {
                    Text(transport).font(.caption).foregroundStyle(.secondary)
                } else {
                    Label(transport, systemImage: transport.hasPrefix("USB") ? "cable.connector" : "wifi")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        } trailing: {
            Button {} label: { Image(systemName: "pencil") }.controlSize(.small)
            if remembered {
                Menu { Button("Remove from List") {} } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            } else {
                Button("Connect") {}.buttonStyle(.macPrimary).controlSize(.large)
            }
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .leading)
        .macCard()
    }

    private func permissionRow(_ title: String, granted: Bool, help: String) -> some View {
        MacRow {
            MacIconWell(symbol: granted ? "checkmark.circle.fill" : "xmark.circle.fill", tint: granted ? MacTheme.green : .red)
        } content: {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if !granted { Text(help).font(.caption).foregroundStyle(.secondary) }
            }
        } trailing: {
            if !granted {
                Button("Grant…") {}.controlSize(.small)
                Button("Open Settings") {}.controlSize(.small)
            }
        }
    }

    private var remotePage: some View {
        VStack(alignment: .leading, spacing: 20) {
            DuoMacCard("Remote Control", symbol: "globe") {
                Toggle(isOn: .constant(true)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Allow Remote Control").font(.headline)
                        Text("Allow paired phones to control your desktop or connect as a second display from other networks.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Label("Connected to the relay. Waiting for a phone.", systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary)
                Toggle("Open SideExtend at login", isOn: .constant(true))
                DisclosureGroup("Relay settings", isExpanded: .constant(true)) {
                    HStack {
                        TextField("wss://relay.example.com/v1/relay", text: .constant(""))
                            .textFieldStyle(.roundedBorder).frame(maxWidth: 320)
                        Button("Save") {}.disabled(true)
                    }
                    Text("Leave the field empty to use the SideExtend relay.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            DuoMacCard("Pair a phone with a QR code", symbol: "qrcode") {
                Text("Scan the code in SideExtend on your phone. For a new pairing, check the matching six-digit code and approve on both devices.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(alignment: .top, spacing: 20) {
                    Image(nsImage: qrCode).interpolation(.none).resizable()
                        .frame(width: 200, height: 200)
                        .padding(8).background(Color.white, in: RoundedRectangle(cornerRadius: 10))
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Expires in 4:59").font(.headline.monospacedDigit())
                        Text("Anyone who can see this code can ask to pair, so you still approve the phone by name and code.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Button("Cancel", role: .cancel) {}
                    }
                }
                Button {} label: { Label("Show pairing QR code", systemImage: "qrcode") }.buttonStyle(.macPrimary)
            }
            DuoMacCard("Devices", symbol: "iphone") {
                ForEach(["JGL’s iPhone", "Studio iPad"], id: \.self) { name in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(name).lineLimit(1)
                            Text(name == "Studio iPad" ? "Remote Control off" : "Connected to the relay")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle("Remote Control", isOn: .constant(name != "Studio iPad")).labelsHidden()
                    }
                    .padding(.vertical, 2)
                }
            }
            DuoMacCard("Active session", symbol: "dot.radiowaves.left.and.right") {
                Text("JGL’s iPhone · via relay (end-to-end encrypted)")
                HStack {
                    Button("Turn On Privacy Screen") {}
                    Button("End Session", role: .destructive) {}
                }
            }
        }
    }

    private var buttonSheet: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Buttons").macSectionTitle()
            HStack {
                Button("Connect") {}.buttonStyle(.macPrimary).controlSize(.large)
                Button("Pair device") {}.buttonStyle(.macPrimary)
                Button("Save") {}.buttonStyle(.macPrimary).controlSize(.small)
                Button("Save") {}.buttonStyle(.macPrimary).controlSize(.small).disabled(true)
            }
            HStack {
                Button("Arrange Displays…") {}
                Button("Disconnect") {}.controlSize(.small)
                Button("Revoke access", role: .destructive) {}
                Button("Retry discovery") {}.disabled(true)
            }
        }
    }

    private var qrCode: NSImage {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data("SIDEEXTEND-PREVIEW-FIXTURE".utf8)
        guard let image = filter.outputImage,
              let cgImage = CIContext().createCGImage(image, from: image.extent) else { return NSImage() }
        return NSImage(cgImage: cgImage, size: image.extent.size)
    }

    private func menuBarStrip(background: Color, tint: Color) -> some View {
        HStack(spacing: 14) {
            Image(systemName: "rectangle.on.rectangle") // the old icon, for size
            menuBarImage("MenuBarIcon", "menubar-icon")
            HStack(spacing: 4) {
                menuBarImage("MenuBarIconStreaming", "menubar-icon-streaming")
                Text("18 ms").monospacedDigit()
            }
            Image(systemName: "wifi")
            Image(systemName: "battery.75")
            Image(systemName: "magnifyingglass")
            Image(systemName: "switch.2")
        }
        .font(.system(size: 14))
        .foregroundColor(tint)
        .padding(.horizontal, 12)
        .frame(height: 24)
        .background(background)
    }

    private func menuBarImage(_ set: String, _ stem: String) -> Image {
        let folder = repo.appendingPathComponent("Mac/Assets.xcassets/\(set).imageset")
        let image = NSImage(size: menuBarCanvas)
        for suffix in ["", "@2x", "@3x"] {
            if let rep = NSImageRep(contentsOf: folder.appendingPathComponent(stem + suffix + ".png")) {
                rep.size = menuBarCanvas
                image.addRepresentation(rep)
            }
        }
        image.isTemplate = true
        return Image(nsImage: image).renderingMode(.template)
    }

    // MARK: Rendering

    /// Draws through a hosting view in a light window: native controls render
    /// (ImageRenderer leaves them as placeholders), and the theme must stay
    /// dark even when the system appearance is light.
    @discardableResult
    private func renderHosted<V: View>(_ view: V, width: CGFloat, height: CGFloat? = nil,
                                       name: String) throws -> (NSBitmapImageRep, CGSize) {
        try FileManager.default.createDirectory(at: previews, withIntermediateDirectories: true)
        let host = NSHostingView(rootView: view.frame(width: width, height: height, alignment: .topLeading))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: height ?? 100),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        let size = CGSize(width: width, height: height ?? host.fittingSize.height)
        window.setContentSize(size)
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                                                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: previews.appendingPathComponent(name + ".png"))
        return (bitmap, size)
    }

    private func renderImage<V: View>(_ view: V, scale: CGFloat, name: String) throws {
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        let image = try XCTUnwrap(renderer.nsImage)
        let bitmap = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: previews.appendingPathComponent(name + ".png"))
    }

    /// The pixel at a point, in 0–255 device RGB.
    private func pixel(_ bitmap: NSBitmapImageRep, x: CGFloat, y: CGFloat) -> (Int, Int, Int) {
        let scale = CGFloat(bitmap.pixelsWide) / bitmap.size.width
        guard let c = bitmap.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.deviceRGB) else { return (0, 0, 0) }
        return (Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
    }
}
