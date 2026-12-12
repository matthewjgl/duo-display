import XCTest
import SwiftUI
import AppKit
import AVFoundation

/// Control Deck: layout geometry, toolbar registry, the system-key and
/// Dock-app wire, the function row, and macOS-hosted renders of the shared
/// deck views (ImageRenderer; not an iOS simulator capture).
@MainActor final class ControlDeckTests: XCTestCase {
    private let mac = CGSize(width: 1512, height: 982)

    // MARK: Layout

    private struct Window {
        let name: String
        let size: CGSize
        let insets: EdgeInsets
        var safe: CGRect {
            CGRect(x: insets.leading, y: insets.top, width: size.width - insets.leading - insets.trailing,
                   height: size.height - insets.top - insets.bottom)
        }
    }

    private let phone = Window(name: "iphone-portrait", size: CGSize(width: 393, height: 852),
                               insets: EdgeInsets(top: 59, leading: 0, bottom: 34, trailing: 0))
    /// A foldable unfolded and held upright, about 2:2.5.
    private let foldable = Window(name: "foldable-unfolded-portrait", size: CGSize(width: 960, height: 1200),
                                  insets: EdgeInsets(top: 24, leading: 0, bottom: 20, trailing: 0))
    private let landscape = Window(name: "iphone-landscape", size: CGSize(width: 852, height: 393),
                                   insets: EdgeInsets(top: 0, leading: 59, bottom: 21, trailing: 59))
    /// iPhone SE (1st generation) or a Slide Over column: narrow and short.
    private let narrow = Window(name: "narrow-portrait", size: CGSize(width: 320, height: 568),
                                insets: EdgeInsets(top: 20, leading: 0, bottom: 0, trailing: 0))
    private let iPadPortrait = Window(name: "ipad-portrait", size: CGSize(width: 1032, height: 1376),
                                      insets: EdgeInsets(top: 24, leading: 0, bottom: 20, trailing: 0))
    private let iPadLandscape = Window(name: "ipad-landscape", size: CGSize(width: 1376, height: 1032),
                                       insets: EdgeInsets(top: 24, leading: 0, bottom: 20, trailing: 0))
    /// A desk-fold or Stage Manager frame too short for minimum-height keys beside the screen.
    private let shortLandscape = Window(name: "short-landscape", size: CGSize(width: 740, height: 250),
                                        insets: EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
    private var stackedWindows: [Window] { [phone, narrow, foldable, iPadPortrait, iPadLandscape] }

    private func layout(_ w: Window, video: CGSize? = nil, panel: ControlDeckPanel = .keyboard, collapsed: Bool = false) -> ControlDeckLayout {
        ControlDeckLayout.make(size: w.size, insets: w.insets, video: video ?? mac, panel: panel, collapsed: collapsed)
    }

    private func assertSane(_ l: ControlDeckLayout, _ w: Window, video: CGSize, file: StaticString = #filePath, line: UInt = #line) {
        let safe = w.safe.insetBy(dx: -0.5, dy: -0.5)
        for (name, rect) in [("videoArea", l.videoArea), ("video", l.video), ("panel", l.panel), ("toolbar", l.toolbar),
                             ("body", l.body), ("grabber", l.grabber)] where rect != .zero {
            XCTAssertTrue(safe.contains(rect), "\(w.name) \(name) \(rect) outside \(w.safe)", file: file, line: line)
        }
        XCTAssertTrue(l.videoArea.insetBy(dx: -0.5, dy: -0.5).contains(l.video), "\(w.name) video inside its area", file: file, line: line)
        XCTAssertEqual(l.video.width / l.video.height, video.width / video.height, accuracy: 0.01, "\(w.name) aspect kept", file: file, line: line)
        if l.arrangement == .stacked {
            XCTAssertEqual(l.video.minY, l.videoArea.minY, accuracy: 0.01, "\(w.name) top-aligned", file: file, line: line)
        }
        XCTAssertTrue(l.panel.insetBy(dx: -0.5, dy: -0.5).contains(l.toolbar), "\(w.name) toolbar in panel", file: file, line: line)
        XCTAssertEqual(l.toolbar.height, ControlDeckLayout.toolbarHeight, file: file, line: line)
        XCTAssertFalse(l.video.insetBy(dx: 0.5, dy: 0.5).intersects(l.panel), "\(w.name) picture and panel overlap", file: file, line: line)
        if l.body != .zero {
            XCTAssertTrue(l.panel.insetBy(dx: -0.5, dy: -0.5).contains(l.body), "\(w.name) body in panel", file: file, line: line)
            XCTAssertLessThanOrEqual(l.toolbar.maxY, l.body.minY + 0.5, "\(w.name) body below toolbar", file: file, line: line)
        }
        if l.grabber != .zero {
            XCTAssertLessThanOrEqual(l.video.maxY, l.grabber.minY + 0.5, file: file, line: line)
            XCTAssertEqual(l.grabber.maxY, l.panel.minY, accuracy: 0.5, "\(w.name) grabber sits on the panel", file: file, line: line)
        }
        XCTAssertGreaterThanOrEqual(l.keyHeight, ControlDeckLayout.minimumKeyHeight, file: file, line: line)
        XCTAssertLessThan(l.functionKeyHeight, l.keyHeight, "\(w.name) shorter function row", file: file, line: line)
    }

    private func assertKeyboardFits(_ l: ControlDeckLayout, _ w: Window, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(l.body.height, ControlDeckLayout.keyboardBlock(l.keyHeight), accuracy: 0.5, "\(w.name) keyboard block", file: file, line: line)
        let unit = ControlDeckLayout.keyUnit(width: l.body.width - 2 * ControlDeckLayout.trayPadding)
        XCTAssertGreaterThanOrEqual(unit, 20, "\(w.name): letter keys stay tappable", file: file, line: line)
        XCTAssertEqual(unit, (l.body.width - 2 * ControlDeckLayout.trayPadding - 13.5 * DeskKeyboardLayout.keySpacing) / 14.5,
                       accuracy: 0.001, "a key unit is (width - spacing) / 14.5", file: file, line: line)
    }

    func testPortraitPhoneStacksTheMacScreenAboveTheKeyboard() {
        let l = layout(phone)
        XCTAssertEqual(l.arrangement, .stacked)
        assertSane(l, phone, video: mac)
        assertKeyboardFits(l, phone)
        XCTAssertEqual(l.video.width, phone.safe.width, accuracy: 0.01, "full width")
        XCTAssertEqual(l.panel.maxY, phone.safe.maxY - ControlDeckLayout.margin, accuracy: 0.5, "keyboard at thumb reach")
        XCTAssertGreaterThanOrEqual(l.keyHeight, ControlDeckLayout.comfortableKeyHeight)
    }

    func testUnfoldedFoldableMatchesTheReferenceProportions() {
        let l = layout(foldable)
        assertSane(l, foldable, video: mac)
        assertKeyboardFits(l, foldable)
        XCTAssertEqual(l.video.width, foldable.safe.width, accuracy: 0.01)
        // The Mac matched to the deck's area: the picture fills it and the
        // grabber sits right under it, as in the photo.
        let matched = layout(foldable, video: l.videoArea.size)
        for (a, b) in [(matched.video.minX, matched.videoArea.minX), (matched.video.minY, matched.videoArea.minY),
                       (matched.video.width, matched.videoArea.width), (matched.video.height, matched.videoArea.height)] {
            XCTAssertEqual(a, b, accuracy: 0.01, "the picture fills the matched area")
        }
        XCTAssertEqual(matched.grabber.minY, matched.video.maxY, accuracy: 0.5)
        XCTAssertGreaterThan(matched.videoArea.height, foldable.safe.height * 0.55, "the Mac screen gets most of the window")
        let ratio = matched.videoArea.width / matched.videoArea.height
        XCTAssertTrue((1.0...1.4).contains(ratio), "about square on an unfolded foldable, got \(ratio)")
        let trackpad = layout(foldable, video: l.videoArea.size, panel: .trackpad)
        XCTAssertEqual(trackpad.toolbar.minY, matched.toolbar.minY, accuracy: 0.01, "switching panels keeps the toolbar in place")
    }

    func testVideoAreaDoesNotDependOnThePictureOrThePanel() {
        for w in stackedWindows {
            let base = layout(w)
            for video in [mac, CGSize(width: 1024, height: 768), CGSize(width: 900, height: 1440), .zero] {
                for panel in ControlDeckPanel.allCases {
                    XCTAssertEqual(layout(w, video: video, panel: panel).videoArea, base.videoArea,
                                   "\(w.name) \(video) \(panel): the Mac matches a stable area")
                }
            }
        }
    }

    func testDeskFoldKeepsTheStreamAndBothInputModesOnTheirOwnPanels() {
        let window = Window(name: "sideways-fold", size: CGSize(width: 760, height: 660),
                            insets: EdgeInsets(top: 22, leading: 12, bottom: 18, trailing: 12))
        let hinge = CGRect(x: 0, y: 312, width: 760, height: 24)
        let pad = ControlDeckLayout.make(size: window.size, insets: window.insets, video: mac,
                                         panel: .trackpad, collapsed: false, fold: hinge)
        let keys = ControlDeckLayout.make(size: window.size, insets: window.insets, video: mac,
                                          panel: .keyboard, collapsed: false, fold: hinge)
        XCTAssertEqual(pad.videoArea.maxY, hinge.minY)
        XCTAssertEqual(pad.videoArea, keys.videoArea, "Switching inputs preserves the stream viewport")
        XCTAssertEqual(pad.video, keys.video)
        XCTAssertEqual(pad.video.width / pad.video.height, mac.width / mac.height, accuracy: 0.001)
        XCTAssertLessThanOrEqual(pad.video.maxY, hinge.minY)
        XCTAssertGreaterThan(pad.panel.minY, hinge.maxY)
        XCTAssertLessThanOrEqual(pad.body.maxY, window.safe.maxY)
        XCTAssertEqual(pad.panel, keys.panel)
        XCTAssertEqual(pad.toolbar, keys.toolbar)
        XCTAssertGreaterThan(pad.body.height, keys.body.height)
        XCTAssertEqual(keys.body.height, ControlDeckLayout.keyboardBlock(keys.keyHeight), accuracy: 0.01)
    }

    func testTrackpadTakesAllRemainingHeight() {
        for w in [phone, foldable] {
            let keys = layout(w), pad = layout(w, panel: .trackpad)
            assertSane(pad, w, video: mac)
            XCTAssertEqual(pad.body.minY, pad.toolbar.maxY + 4, accuracy: 0.5)
            XCTAssertEqual(pad.body.maxY, pad.panel.maxY - ControlDeckLayout.padding, accuracy: 0.5)
            XCTAssertGreaterThanOrEqual(pad.body.height, keys.body.height, w.name)
            XCTAssertEqual(pad.grabber.minY, pad.video.maxY, accuracy: 0.5, "\(w.name) pad grows up to the picture")
        }
    }

    func testCollapsedLeavesOnlyTheToolbar() {
        for w in [phone, foldable] {
            let open = layout(w), closed = layout(w, collapsed: true)
            assertSane(closed, w, video: mac)
            XCTAssertTrue(closed.collapsed)
            XCTAssertEqual(closed.body, .zero)
            XCTAssertGreaterThan(closed.videoArea.height, open.videoArea.height + 150, "\(w.name) the Mac gets the room")
            XCTAssertEqual(closed.panel.height, ControlDeckLayout.toolbarHeight + ControlDeckLayout.padding, accuracy: 0.5)
            XCTAssertEqual(closed.panel.maxY, w.safe.maxY - ControlDeckLayout.margin, accuracy: 0.5)
            XCTAssertEqual(layout(w, panel: .trackpad, collapsed: true).videoArea, closed.videoArea)
        }
    }

    func testLandscapeCompactPutsThePanelBesideTheScreen() {
        let l = layout(landscape)
        XCTAssertEqual(l.arrangement, .sideBySide)
        assertSane(l, landscape, video: mac)
        assertKeyboardFits(l, landscape)
        XCTAssertLessThanOrEqual(l.videoArea.maxX, l.panel.minX)
        XCTAssertEqual(l.grabber, .zero)
        XCTAssertFalse(layout(landscape, collapsed: true).collapsed, "side by side does not collapse")
        let pad = layout(landscape, panel: .trackpad)
        XCTAssertGreaterThanOrEqual(pad.body.height, l.body.height)
        XCTAssertEqual(pad.videoArea, l.videoArea)
        XCTAssertEqual(l.video.midY, l.videoArea.midY, accuracy: 0.5)
        XCTAssertEqual(l.body.midY, pad.body.midY, accuracy: 0.5)
    }

    func testWideWindowsCentreACappedKeyboard() {
        for w in [foldable, iPadPortrait, iPadLandscape] {
            let l = layout(w)
            XCTAssertEqual(l.arrangement, .stacked, w.name)
            assertSane(l, w, video: mac)
            assertKeyboardFits(l, w)
            XCTAssertEqual(l.panel.width, ControlDeckLayout.maximumPanelWidth, accuracy: 0.5, "\(w.name) panel capped")
            XCTAssertEqual(l.panel.midX, w.safe.midX, accuracy: 0.5, "\(w.name) panel centred")
            let unit = ControlDeckLayout.keyUnit(width: l.body.width - 2 * ControlDeckLayout.trayPadding)
            XCTAssertEqual(unit, ControlDeckLayout.maximumKeyUnit, accuracy: 0.01, "\(w.name) keys stop growing across")
            XCTAssertGreaterThanOrEqual(l.keyHeight / unit, 0.8, "\(w.name) keys are not squat")
            XCTAssertEqual(l.videoArea.width, w.safe.width, accuracy: 0.01, "\(w.name) the Mac screen keeps the full width")
            let pad = layout(w, panel: .trackpad), closed = layout(w, collapsed: true)
            XCTAssertEqual(pad.panel.minX, l.panel.minX, accuracy: 0.01, "\(w.name) both panels share one column")
            XCTAssertEqual(closed.toolbar.minX, l.toolbar.minX, accuracy: 0.01, "\(w.name) the toolbar stays put when collapsed")
        }
    }

    func testNarrowPortraitFitsTheKeyboardAcross() {
        for panel in ControlDeckPanel.allCases {
            let l = layout(narrow, panel: panel)
            XCTAssertEqual(l.arrangement, .stacked)
            assertSane(l, narrow, video: mac)
            XCTAssertEqual(l.panel.width, narrow.safe.width - 2 * ControlDeckLayout.margin, accuracy: 0.5, "full width when narrow")
        }
        let l = layout(narrow)
        XCTAssertEqual(l.body.height, ControlDeckLayout.keyboardBlock(l.keyHeight), accuracy: 0.5)
        XCTAssertEqual(ControlDeckLayout.keyboardWidth(unit: ControlDeckLayout.keyUnit(width: l.body.width - 2 * ControlDeckLayout.trayPadding)),
                       l.body.width, accuracy: 0.01, "the row fills the tray, no clipped keys")
    }

    func testTheMacScreenKeepsAtLeastHalfAStackedWindow() {
        for w in stackedWindows {
            for video in [mac, layout(w).videoArea.size] {
                for panel in ControlDeckPanel.allCases {
                    let l = layout(w, video: video, panel: panel)
                    assertSane(l, w, video: video)
                    XCTAssertEqual(l.videoArea.minX, w.safe.minX, accuracy: 0.01, "\(w.name) inside the safe area")
                    XCTAssertEqual(l.videoArea.minY, w.safe.minY, accuracy: 0.01, "\(w.name) below the status bar")
                    // Only a window too short for minimum keys in half its height gives the deck more.
                    let share = w.name == narrow.name ? 0.45 : ControlDeckLayout.maximumDeckShare
                    XCTAssertGreaterThanOrEqual(l.videoArea.height, w.safe.height * share - 0.5,
                                                "\(w.name) \(panel) the Mac keeps half the window")
                }
            }
        }
        XCTAssertEqual(layout(narrow, video: layout(narrow).videoArea.size).keyHeight, ControlDeckLayout.minimumKeyHeight,
                       "the short window is at minimum keys, not taller ones")
    }

    func testShortLandscapeShrinksKeysInsteadOfRunningUnderTheToolbar() {
        let w = shortLandscape
        for panel in ControlDeckPanel.allCases {
            let l = layout(w, panel: panel)
            XCTAssertEqual(l.arrangement, .sideBySide)
            XCTAssertTrue(w.safe.insetBy(dx: -0.5, dy: -0.5).contains(l.panel), "panel on screen")
            XCTAssertTrue(l.panel.insetBy(dx: -0.5, dy: -0.5).contains(l.body), "\(panel) body in panel")
            XCTAssertLessThanOrEqual(l.toolbar.maxY, l.body.minY + 0.5, "\(panel) body below the toolbar")
            XCTAssertLessThanOrEqual(l.videoArea.maxX, l.panel.minX)
        }
        let l = layout(w)
        XCTAssertLessThan(l.keyHeight, ControlDeckLayout.minimumKeyHeight, "shorter keys than usual here")
        XCTAssertGreaterThanOrEqual(l.keyHeight, 24, "still tappable")
        XCTAssertLessThan(l.functionKeyHeight, l.keyHeight)
        XCTAssertLessThanOrEqual(ControlDeckLayout.keyboardBlock(l.keyHeight), l.body.height + 0.5)
        XCTAssertLessThanOrEqual(l.body.maxY, l.panel.maxY - ControlDeckLayout.padding + 0.5)
        for height in stride(from: CGFloat(60), through: 600, by: 7) {
            XCTAssertLessThanOrEqual(ControlDeckLayout.keyboardBlock(ControlDeckLayout.largestKey(fitting: height)), height,
                                     "keys for \(height) pt fit")
        }
        let wide = Window(name: "wide-desk-fold", size: CGSize(width: 2400, height: 480), insets: EdgeInsets())
        let capped = layout(wide)
        XCTAssertLessThanOrEqual(capped.panel.width, ControlDeckLayout.maximumPanelWidth + 0.5, "side by side caps the panel too")
        XCTAssertGreaterThan(capped.videoArea.width, wide.size.width / 2, "and gives the rest to the Mac")
    }

    func testKeyLabelsFitTheirCaps() {
        for w in stackedWindows + [landscape, shortLandscape] {
            let l = layout(w)
            let unit = ControlDeckLayout.keyUnit(width: l.body.width - 2 * ControlDeckLayout.trayPadding)
            let glyph = DeskKeyCap.glyphSize(width: unit, height: l.keyHeight)
            XCTAssertLessThanOrEqual(glyph, max(10, unit - 4) + 0.01, "\(w.name) letters fit a one-unit cap")
            XCTAssertGreaterThanOrEqual(glyph, 10, "\(w.name) letters not tiny")
            let arrow = DeskKeyCap.arrowSize(width: unit, height: (l.keyHeight - 2) / 2)
            XCTAssertGreaterThanOrEqual(arrow, 8, "\(w.name) arrows not tiny")
            XCTAssertLessThanOrEqual(arrow, (l.keyHeight - 2) / 2, "\(w.name) arrows fit their half-height caps")
        }
        let roomy = layout(foldable)
        XCTAssertGreaterThanOrEqual(DeskKeyCap.arrowSize(width: ControlDeckLayout.maximumKeyUnit, height: (roomy.keyHeight - 2) / 2), 11,
                                    "big keys get readable arrows")
    }

    // MARK: Presence and panel

    func testDeckRequiresTheSettingAndAnExplicitOpenRequest() {
        XCTAssertFalse(ControlDeckPresence.enabledByDefault)
        XCTAssertFalse(ControlDeckPresence.offered(enabled: false, controlDesktop: true, deskFold: true))
        XCTAssertFalse(ControlDeckPresence.shows(enabled: true, requested: false, controlDesktop: true, deskFold: false))
        XCTAssertFalse(ControlDeckPresence.shows(enabled: true, requested: false, controlDesktop: false, deskFold: true))
        XCTAssertFalse(ControlDeckPresence.shows(enabled: false, requested: true, controlDesktop: true, deskFold: true))
        XCTAssertTrue(ControlDeckPresence.shows(enabled: true, requested: true, controlDesktop: true, deskFold: false))
        XCTAssertTrue(ControlDeckPresence.shows(enabled: true, requested: true, controlDesktop: false, deskFold: true))
        XCTAssertFalse(ControlDeckPresence.shows(enabled: true, requested: true, controlDesktop: false, deskFold: false))
    }

    func testPanelFallsBackWhenTheMacCannotTakeThatInput() {
        XCTAssertEqual(ControlDeckPanel.shown(stored: .trackpad, keyboard: true, trackpad: true), .trackpad)
        XCTAssertEqual(ControlDeckPanel.shown(stored: .trackpad, keyboard: true, trackpad: false), .keyboard)
        XCTAssertEqual(ControlDeckPanel.shown(stored: .keyboard, keyboard: false, trackpad: true), .trackpad)
        XCTAssertEqual(ControlDeckPanel.shown(stored: .keyboard, keyboard: false, trackpad: false), .keyboard)
        XCTAssertEqual(ControlDeckPanel.keyboard.other, .trackpad)
    }

    func testClassicMacShowsBothInputsRegardlessOfTheLastControlDeckPanel() {
        for panel in ControlDeckPanel.allCases {
            XCTAssertEqual(ControlDeckContent.shown(appearance: .classicMac, preferred: panel,
                                                    keyboard: true, trackpad: true), .keyboardAndTrackpad)
            XCTAssertEqual(ControlDeckContent.shown(appearance: .controlDeck, preferred: panel,
                                                    keyboard: true, trackpad: true), .single(panel))
        }
        XCTAssertEqual(ControlDeckContent.shown(appearance: .classicMac, preferred: .trackpad,
                                                keyboard: true, trackpad: false), .single(.keyboard))
        XCTAssertEqual(ControlDeckContent.shown(appearance: .classicMac, preferred: .keyboard,
                                                keyboard: false, trackpad: true), .single(.trackpad))
    }

    func testClassicMacFitsTheKeyboardAndTrackpadBelowTheToolbar() {
        let folded = ControlDeckLayout.make(size: CGSize(width: 760, height: 660),
                                           insets: EdgeInsets(top: 22, leading: 12, bottom: 18, trailing: 12),
                                           video: mac, panel: .trackpad, collapsed: false,
                                           fold: CGRect(x: 0, y: 312, width: 760, height: 24))
        let layouts = [phone, narrow, landscape, shortLandscape, iPadPortrait].map { layout($0, panel: .trackpad) }
        for deck in layouts + [folded] {
            let classic = ClassicMacInputLayout(body: deck.body)
            XCTAssertTrue(deck.body.contains(classic.keyboard))
            XCTAssertTrue(deck.body.contains(classic.trackpad))
            XCTAssertGreaterThan(classic.trackpad.minY, classic.keyboard.maxY)
            XCTAssertEqual(classic.trackpad.midX, classic.keyboard.midX, accuracy: 0.5)
            XCTAssertGreaterThanOrEqual(classic.trackpad.height, 44)
            XCTAssertEqual(classic.keyboard.height, ControlDeckLayout.keyboardBlock(classic.keyHeight), accuracy: 0.01)
            let arrowHeight = (classic.keyHeight - 2) / 2
            let keyUnit = ControlDeckLayout.keyUnit(width: classic.keyboard.width - 2 * ControlDeckLayout.trayPadding)
            XCTAssertLessThanOrEqual(DeskKeyCap.arrowSize(width: keyUnit, height: arrowHeight), arrowHeight)
        }
    }

    // MARK: Toolbar registry

    private let apps = ["com.example.one", "com.example.two", "com.example.three", "com.example.four"]
        .map { MacAppShortcut(id: $0, name: String($0.split(separator: ".").last!).capitalized, icon: nil) }

    private var everything: ControlDeckFacts {
        var facts = ControlDeckFacts()
        facts.keyboard = true; facts.physicalKeys = true; facts.trackpad = true; facts.displays = true
        facts.apps = apps; facts.macAudio = true; facts.privacyScreen = false; facts.dictation = false
        return facts
    }

    private func ids(_ panel: ControlDeckPanel, _ facts: ControlDeckFacts,
                     appearance: ControlDeckAppearance = .defaultAppearance) -> [String] {
        ControlDeckToolbar.entries(panel: panel, facts: facts, appearance: appearance).map {
            if case .item(let item) = $0 { return item.id }
            return "|"
        }
    }

    func testToolbarFollowsTheReferenceOrder() {
        XCTAssertEqual(ControlDeckAppearance.defaultAppearance, .controlDeck)
        let appIDs = apps.map { "app:" + $0.id }
        XCTAssertEqual(ids(.keyboard, everything),
                       ["nativeKeyboard", "sessionControls", "displays", "|"] + appIDs
                       + ["|", "macAudio", "privacyScreen", "escape", "dictation", "switchPanel"])
        XCTAssertEqual(ids(.trackpad, everything),
                       ["sessionControls", "displays", "|"] + appIDs
                       + ["|", "macAudio", "privacyScreen", "escape", "tab", "returnKey", "interrupt", "dictation", "switchPanel"])
        let items = ControlDeckToolbar.entries(panel: .keyboard, facts: everything).compactMap { entry -> ControlDeckToolbarItem? in
            if case .item(let item) = entry { return item }; return nil
        }
        XCTAssertEqual(Set(items.map(\.id)).count, items.count, "unique ids")
        XCTAssertTrue(items.allSatisfy { !$0.label.isEmpty }, "every item has an accessibility label")
        XCTAssertEqual(items.first { $0.action == .switchPanel }?.glyph, .symbol("rectangle.and.hand.point.up.left"))
        XCTAssertEqual(ControlDeckToolbar.item(.switchPanel, panel: .trackpad, facts: everything)?.glyph, .symbol("keyboard"))
        XCTAssertEqual(items.first { $0.action == .macAudio }?.glyph, .symbol("speaker.wave.2.fill"))
        XCTAssertEqual(items.first { $0.action == .app("com.example.one") }?.label, "Open One")
    }

    func testClassicToolbarKeepsTheEssentialsWithoutAPanelSwitch() {
        XCTAssertEqual(ids(.trackpad, everything, appearance: .classicMac),
                       ["nativeKeyboard", "sessionControls", "displays"])
        var trackpadOnly = ControlDeckFacts()
        trackpadOnly.trackpad = true
        XCTAssertEqual(ids(.trackpad, trackpadOnly, appearance: .classicMac), ["sessionControls"])
    }

    func testToolbarHidesWhatTheMacDoesNotOffer() {
        // A Mac that predates the deck: keyboard and trackpad only.
        var old = ControlDeckFacts()
        old.keyboard = true; old.trackpad = true
        XCTAssertEqual(ids(.keyboard, old), ["nativeKeyboard", "sessionControls", "switchPanel"], "no apps, no dividers")
        XCTAssertEqual(ids(.trackpad, old), ["sessionControls", "returnKey", "switchPanel"])
        var facts = everything
        facts.physicalKeys = false
        XCTAssertFalse(ids(.trackpad, facts).contains("escape")); XCTAssertFalse(ids(.trackpad, facts).contains("interrupt"))
        XCTAssertFalse(ids(.trackpad, facts).contains("tab"))
        facts = everything; facts.privacyScreen = nil; facts.macAudio = nil; facts.dictation = nil; facts.displays = false
        XCTAssertEqual(ids(.keyboard, facts).filter { ["privacyScreen", "macAudio", "dictation", "displays"].contains($0) }, [])
        facts = everything; facts.trackpad = false
        XCTAssertFalse(ids(.keyboard, facts).contains("switchPanel"), "no trackpad to switch to")
    }

    func testOnlyInputItemsWaitWhileInputIsOff() {
        XCTAssertEqual(Set(ControlDeckToolbar.entries(panel: .trackpad, facts: everything).compactMap { entry -> String? in
            if case .item(let item) = entry, !item.action.sendsInput { return item.id }; return nil
        }), ["sessionControls", "displays", "macAudio", "privacyScreen", "switchPanel"], "reachable in View Only")
    }

    func testToolbarActiveStates() {
        var facts = everything
        facts.macAudio = true; facts.privacyScreen = true; facts.dictation = true
        let items = ControlDeckToolbar.entries(panel: .keyboard, facts: facts).compactMap { entry -> ControlDeckToolbarItem? in
            if case .item(let item) = entry { return item }; return nil
        }
        XCTAssertEqual(Set(items.filter(\.active).map(\.id)), ["macAudio", "privacyScreen", "dictation"])
        XCTAssertEqual(items.first { $0.action == .dictation }?.label, "Stop dictation")
        facts.macAudio = false; facts.privacyScreen = false; facts.dictation = false
        XCTAssertTrue(ControlDeckToolbar.entries(panel: .keyboard, facts: facts).allSatisfy {
            if case .item(let item) = $0 { return !item.active }; return true
        })
    }

    func testNarrowToolbarKeepsControlsVisibleAndScrollsOnlyApps() {
        // Unfolded foldable: everything fits, evenly spaced.
        XCTAssertEqual(ControlDeckToolbarFit.make(width: 649, itemWidth: 40, controls: 8, apps: 4, dividers: 2), .even)
        // A 402 pt phone: the controls keep their width, the apps scroll.
        XCTAssertEqual(ControlDeckToolbarFit.make(width: 382, itemWidth: 40, controls: 8, apps: 4, dividers: 2),
                       .scrollingApps(itemWidth: 40, appsWidth: 44))
        guard case .scrollingApps(let width, let apps) = ControlDeckToolbarFit.make(width: 382, itemWidth: 40, controls: 10, apps: 4, dividers: 2) else {
            return XCTFail("trackpad toolbar on a phone keeps its controls")
        }
        XCTAssertGreaterThanOrEqual(width, 32); XCTAssertGreaterThanOrEqual(apps, 40, "at least one app stays reachable")
        XCTAssertEqual(ControlDeckToolbarFit.make(width: 382, itemWidth: 40, controls: 10, apps: 0, dividers: 0), .scrollingApps(itemWidth: 38.2, appsWidth: 0))
        // Largest text sizes: the whole row scrolls.
        XCTAssertEqual(ControlDeckToolbarFit.make(width: 382, itemWidth: 80, controls: 10, apps: 4, dividers: 2), .scrollingAll)
    }

    // MARK: System keys

    func testSystemKeyWireIsAClosedAllowlist() {
        for key in MacSystemKey.allCases { XCTAssertEqual(MacSystemKey(key.message), key) }
        XCTAssertNil(MacSystemKey(["type": "systemKey", "key": "power"]))
        XCTAssertNil(MacSystemKey(["type": "systemKey", "key": 3]))
        XCTAssertNil(MacSystemKey(["type": "systemKey"]))
        XCTAssertNil(MacSystemKey(["type": "macAction", "key": "mute"]))
        XCTAssertTrue(MacSystemKey.offered(by: ["systemKeys": true]))
        XCTAssertFalse(MacSystemKey.offered(by: ["systemKeys": "true"]))
        XCTAssertFalse(MacSystemKey.offered(by: [:]), "older Macs offer nothing")
        XCTAssertEqual(MacSystemKey.welcomeField(authorized: true), ",\"systemKeys\":true")
        let welcome = try! JSONSerialization.jsonObject(with: Data("{\"type\":\"welcome\"\(MacSystemKey.welcomeField(authorized: false))}".utf8)) as! [String: Any]
        XCTAssertFalse(MacSystemKey.offered(by: welcome))
    }

    func testNXSystemDefinedDataEncoding() {
        let types: [MacSystemKey: Int] = [.volumeUp: 0, .volumeDown: 1, .brightnessUp: 2, .brightnessDown: 3,
                                          .mute: 7, .playPause: 16, .next: 17, .previous: 18]
        for (key, type) in types {
            XCTAssertEqual(key.keyType, type)
            XCTAssertEqual(key.data1(down: true), (type << 16) | 0xA00)
            XCTAssertEqual(key.data1(down: false), (type << 16) | 0xB00)
        }
        XCTAssertEqual(MacSystemKey.playPause.data1(down: true), 0x100A00)
        XCTAssertEqual(Set(MacSystemKey.allCases.filter(\.repeats)), [.volumeUp, .volumeDown, .brightnessUp, .brightnessDown])
    }

    func testInjectorPostsAPressAndReleaseOfTheSystemDefinedEvent() throws {
        let injector = InputInjector(displayID: 1, post: { _ in XCTFail("no global posting") }, warp: { _ in XCTFail("no warp"); return false })
        var events: [CGEvent] = []
        XCTAssertTrue(injector.postSystemKey(.volumeUp, post: { events.append($0) }))
        XCTAssertEqual(events.count, 2)
        let ns = try events.map { try XCTUnwrap(NSEvent(cgEvent: $0)) }
        XCTAssertEqual(ns.map(\.type), [.systemDefined, .systemDefined])
        XCTAssertEqual(ns.map { $0.subtype.rawValue }, [8, 8])
        XCTAssertEqual(ns.map(\.data1), [MacSystemKey.volumeUp.data1(down: true), MacSystemKey.volumeUp.data1(down: false)])
    }

    func testSystemKeyAdmissionNeedsAuthorizationAndIsRateLimited() {
        var gate = MacSystemKeyAdmission()
        let mute = MacSystemKey.mute.message
        XCTAssertNil(gate.admit(mute, authorized: false, now: 1))
        XCTAssertEqual(gate.admit(mute, authorized: true, now: 1), .mute)
        XCTAssertNil(gate.admit(mute, authorized: true, now: 1.01), "inside the window: dropped")
        XCTAssertEqual(gate.admit(mute, authorized: true, now: 1.05), .mute)
        XCTAssertNil(gate.admit(["type": "systemKey", "key": "eject"], authorized: true, now: 9))
        XCTAssertEqual(gate.admit(MacSystemKey.next.message, authorized: true, now: 9.1), .next, "a malformed request does not count")
    }

    func testReceiverSendsSystemKeysAndLaunchesOnlyWhenOffered() {
        let receiver = StreamReceiver(displayLayer: AVSampleBufferDisplayLayer(), deviceKind: "iPhone", fallbackServiceName: "Deck QA")
        XCTAssertFalse(receiver.macSupportsSystemKeys)
        XCTAssertFalse(receiver.sendSystemKey(.volumeUp), "no Mac capability: nothing sent")
        XCTAssertTrue(receiver.macApps.isEmpty)
    }

    // MARK: Function row

    private func key(_ id: String) -> DeskKey {
        (DeskKeyboardLayout.functionRow + DeskKeyboardLayout.mainRows.flatMap { $0 } + DeskKeyboardLayout.bottomRow).first { $0.id == id }!
    }

    func testFunctionRowSendsMediaKeysOrFKeys() {
        let expected: [Int: DeskKeyOutput] = [1: .system(.brightnessDown), 2: .system(.brightnessUp), 3: .missionControl,
                                              4: .key("space", ["command"]), 5: .dictation, 6: .key("f6", []),
                                              7: .system(.previous), 8: .system(.playPause), 9: .system(.next),
                                              10: .system(.mute), 11: .system(.volumeDown), 12: .system(.volumeUp)]
        for n in 1...12 {
            var s = DeskKeyboardState()
            XCTAssertEqual(s.output(for: key("fk\(n)"), systemKeys: true), expected[n], "F\(n) media")
            XCTAssertEqual(s.output(for: key("fk\(n)"), systemKeys: false), .key("f\(n)", []), "F\(n) on a Mac without systemKeys")
            s.pressFn()
            XCTAssertEqual(s.output(for: key("fk\(n)"), systemKeys: true), .key("f\(n)", []), "fn + F\(n)")
            s.releaseFn()
            XCTAssertEqual(DeskFunctionKey.label(n, fn: true, systemKeys: true), "F\(n)")
            XCTAssertEqual(DeskFunctionKey.label(n, fn: false, systemKeys: false), "F\(n)")
            XCTAssertNotEqual(DeskFunctionKey.label(n, fn: false, systemKeys: true), "F\(n)")
        }
        var s = DeskKeyboardState()
        s.pressModifier(.shift)
        XCTAssertEqual(s.output(for: key("fk3"), systemKeys: false), .key("f3", ["shift"]), "F-keys keep their modifiers")
        XCTAssertEqual(key("nescape").label, "esc")
        XCTAssertEqual(DeskKeyboardLayout.functionRow.map(\.units).reduce(0, +), DeskKeyboardLayout.rowUnits, accuracy: 1e-9)
    }

    func testMediaKeysNeedNoTextFieldButDictationDoes() {
        final class Sink { var sent: [DeskKeyOutput] = []; var rejected: [DeskKeyOutput] = [] }
        let sink = Sink(), c = DeskKeyboardController()
        c.send = { sink.sent.append($0); return true }
        c.onRejected = { sink.rejected.append($0) }
        c.systemKeysSupported = true
        c.typingAvailable = false
        c.press(key("fk12")); c.release(key("fk12"))
        c.press(key("fk3")); c.release(key("fk3"))
        XCTAssertEqual(sink.sent, [.system(.volumeUp), .missionControl], "volume and Mission Control work with no Mac text field")
        c.press(key("fk5")); c.release(key("fk5"))
        XCTAssertEqual(sink.rejected, [.dictation], "dictation types, so it needs a field")
        c.typingAvailable = true
        c.press(key("fk11")); XCTAssertTrue(c.isRepeating, "volume repeats while held")
        c.typingAvailable = false
        XCTAssertTrue(c.isRepeating, "losing the text field does not stop a held volume key")
        c.release(key("fk11")); XCTAssertFalse(c.isRepeating)
        c.press(key("fk8")); XCTAssertFalse(c.isRepeating, "play/pause does not repeat"); c.release(key("fk8"))
        c.systemKeysSupported = false
        XCTAssertTrue(c.blocked(.system(.mute)))
        XCTAssertTrue(c.deliver(.missionControl))
    }

    // MARK: Dock apps

    func testDockBundleIDsKeepOrderAndDropMalformedEntries() {
        let pinned: [Any] = [
            ["tile-data": ["bundle-identifier": "com.apple.Safari", "file-label": "Safari"]],
            ["tile-data": ["file-label": "No ID"]],
            ["tile-type": "spacer-tile"],
            "garbage",
            ["tile-data": ["bundle-identifier": "../../etc/passwd"]],
            ["tile-data": ["bundle-identifier": "com.apple.Safari"]],
            ["tile-data": ["bundle-identifier": "com.apple.MobileSMS"]],
            ["tile-data": ["bundle-identifier": "has space.app"]],
        ]
        XCTAssertEqual(MacAppWire.dockBundleIDs(pinned), ["com.apple.Safari", "com.apple.MobileSMS"])
        XCTAssertEqual(MacAppWire.dockBundleIDs(nil), [])
        XCTAssertEqual(MacAppWire.dockBundleIDs(["not": "an array"]), [])
    }

    func testAppListRoundTripsAndIsBounded() throws {
        let many = (1...12).map { MacAppShortcut(id: "com.example.app\($0)", name: "App \($0)", icon: nil) }
        let wire = try JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: MacAppWire.listMessage(many))) as! [String: Any]
        let parsed = try XCTUnwrap(MacAppWire.parseList(wire))
        XCTAssertEqual(parsed.map(\.id), many.prefix(8).map(\.id), "at most eight, in order")
        let messy: [String: Any] = ["type": "macApps", "apps": [
            ["id": "com.example.a", "name": "  A  "], ["id": "com.example.a", "name": "Duplicate"], ["id": "bad id", "name": "X"],
            ["id": "com.example.b", "name": "   "], ["id": "com.example.c"], "junk", ["id": "com.example.d", "name": String(repeating: "n", count: 200)]]]
        let cleaned = try XCTUnwrap(MacAppWire.parseList(messy))
        XCTAssertEqual(cleaned.map(\.id), ["com.example.a", "com.example.d"])
        XCTAssertEqual(cleaned[0].name, "A")
        XCTAssertEqual(cleaned[1].name.count, MacAppWire.maxNameLength)
        XCTAssertNil(MacAppWire.parseList(["type": "macApps"]))
        XCTAssertNil(MacAppWire.parseList(["type": "macAppIcon", "apps": []]))
    }

    func testIconsArePNGsThatFitOneControlFrame() throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data(repeating: 0xAB, count: 100)
        let message = try XCTUnwrap(MacAppWire.iconMessage(id: "com.example.a", png: png))
        XCTAssertEqual(MacAppWire.parseIcon(message)?.png, png)
        XCTAssertEqual(MacAppWire.parseIcon(message)?.id, "com.example.a")
        let big = png + Data(repeating: 0x2F, count: MacAppWire.maxIconBytes)
        XCTAssertNil(MacAppWire.iconMessage(id: "com.example.a", png: big), "over the cap: not sent")
        XCTAssertNil(MacAppWire.parseIcon(["type": "macAppIcon", "id": "com.example.a", "png": big.base64EncodedString()]), "over the cap: dropped")
        XCTAssertNil(MacAppWire.parseIcon(["type": "macAppIcon", "id": "com.example.a", "png": Data("GIF89a".utf8).base64EncodedString()]), "not a PNG")
        XCTAssertNil(MacAppWire.parseIcon(["type": "macAppIcon", "id": "com.example.a", "png": "%%%"]))
        XCTAssertNil(MacAppWire.parseIcon(["type": "macAppIcon", "id": "x", "png": png.base64EncodedString()]), "invalid id")
        // The largest allowed icon still fits under the demux limit (PROTOCOL.md section 4).
        let largest = png + Data(repeating: 0x2F, count: MacAppWire.maxIconBytes - png.count)
        let frame = try JSONSerialization.data(withJSONObject: try XCTUnwrap(MacAppWire.iconMessage(id: String(repeating: "a", count: 250) + ".b", png: largest)),
                                               options: [.withoutEscapingSlashes])
        XCTAssertLessThan(frame.count, 32_768)
    }

    func testMacRendersRealDockIconsSmallEnough() throws {
        let url = URL(fileURLWithPath: "/System/Applications/Calculator.app")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: url.path))
        let png = try XCTUnwrap(MacDockApps.iconPNG(for: url))
        XCTAssertLessThanOrEqual(png.count, MacAppWire.maxIconBytes)
        let image = try XCTUnwrap(NSBitmapImageRep(data: png))
        XCTAssertEqual(image.pixelsWide, MacAppWire.iconPixels); XCTAssertEqual(image.pixelsHigh, MacAppWire.iconPixels)
        XCTAssertNotNil(MacAppWire.iconMessage(id: "com.apple.calculator", png: png))
    }

    func testLaunchIsAllowlistedPerSessionAndRateLimited() {
        let offered: Set<String> = ["com.example.a"]
        XCTAssertEqual(MacAppWire.parseLaunch(MacAppWire.launchMessage(id: "com.example.a"), offered: offered), "com.example.a")
        XCTAssertNil(MacAppWire.parseLaunch(MacAppWire.launchMessage(id: "com.apple.Terminal"), offered: offered), "not offered")
        XCTAssertNil(MacAppWire.parseLaunch(["type": "launchApp"], offered: offered))
        XCTAssertNil(MacAppWire.parseLaunch(["type": "launchApp", "id": 4], offered: offered))
        var gate = MacAppLaunchAdmission()
        let launch = MacAppWire.launchMessage(id: "com.example.a")
        XCTAssertNil(gate.admit(launch, offered: offered, authorized: false, now: 1))
        XCTAssertNil(gate.admit(launch, offered: [], authorized: true, now: 1), "nothing offered on this session")
        XCTAssertEqual(gate.admit(launch, offered: offered, authorized: true, now: 1), "com.example.a")
        XCTAssertNil(gate.admit(launch, offered: offered, authorized: true, now: 1.5))
        XCTAssertEqual(gate.admit(launch, offered: offered, authorized: true, now: 2.1), "com.example.a")
    }

    // MARK: Renders (macOS-hosted, shared deck views)

    func testRenderSharedDeckViews() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/control-deck/renders")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var facts = everything
        facts.privacyScreen = true
        for (w, panel, collapsed) in [(foldable, ControlDeckPanel.keyboard, false), (foldable, .trackpad, false),
                                      (phone, .keyboard, false), (phone, .keyboard, true), (landscape, .keyboard, false),
                                      (narrow, .keyboard, false), (iPadPortrait, .keyboard, false), (iPadLandscape, .keyboard, false),
                                      (shortLandscape, .keyboard, false)] {
            let controller = DeskKeyboardController()
            controller.systemKeysSupported = true
            let base = layout(w, panel: panel, collapsed: collapsed)
            let l = layout(w, video: base.videoArea.size, panel: panel, collapsed: collapsed)
            let view = DeckPreviewComposition(layout: l, content: .single(panel), facts: facts, controller: controller, size: w.size,
                                              appearance: .controlDeck)
            let name = "\(w.name)-\(panel.rawValue)\(collapsed ? "-collapsed" : "").png"
            try render(view, to: root.appendingPathComponent(name))
        }
        let foldedSize = CGSize(width: 760, height: 660)
        let foldedInsets = EdgeInsets(top: 22, leading: 12, bottom: 18, trailing: 12)
        let hinge = CGRect(x: 0, y: 312, width: 760, height: 24)
        let controller = DeskKeyboardController()
        controller.systemKeysSupported = true
        for panel in ControlDeckPanel.allCases {
            let l = ControlDeckLayout.make(size: foldedSize, insets: foldedInsets, video: mac,
                                           panel: panel, collapsed: false, fold: hinge)
            let view = DeckPreviewComposition(layout: l, content: .single(panel), facts: facts, controller: controller,
                                              size: foldedSize, appearance: .controlDeck)
            try render(view, to: root.appendingPathComponent("sideways-fold-controlDeck-\(panel.rawValue).png"))
        }
        let folded = ControlDeckLayout.make(size: foldedSize, insets: foldedInsets, video: mac,
                                           panel: .trackpad, collapsed: false, fold: hinge)
        let classicWindows = [("sideways-fold", foldedSize, folded),
                              (narrow.name, narrow.size, layout(narrow, panel: .trackpad)),
                              (shortLandscape.name, shortLandscape.size, layout(shortLandscape, panel: .trackpad))]
        for (name, size, l) in classicWindows {
            let view = DeckPreviewComposition(layout: l, content: .keyboardAndTrackpad, facts: facts,
                                              controller: controller, size: size, appearance: .classicMac)
            try render(view, to: root.appendingPathComponent("\(name)-classicMac.png"))
        }
        for finish in ClassicMacFinish.allCases where finish != .defaultFinish {
            let view = DeckPreviewComposition(layout: folded, content: .keyboardAndTrackpad, facts: facts,
                                              controller: controller, size: foldedSize, appearance: .classicMac, finish: finish)
            try render(view, to: root.appendingPathComponent("sideways-fold-classicMac-\(finish.rawValue).png"))
        }
        let large = ControlDeckToolbarView(entries: ControlDeckToolbar.entries(panel: .trackpad, facts: facts), perform: { _ in })
            .frame(width: 393, height: 52).background(ControlDeckStyle.panel)
            .environment(\.colorScheme, .dark).environment(\.dynamicTypeSize, .accessibility3)
        try render(large, to: root.appendingPathComponent("toolbar-accessibility3.png"))
    }

    private func render<V: View>(_ view: V, to url: URL) throws {
        let renderer = ImageRenderer(content: view); renderer.scale = 2
        let image = try XCTUnwrap(renderer.nsImage)
        let bitmap = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
    }
}

/// Test-only composition of the real shared deck views at their planned
/// frames. The live video and UIKit gestures exist only on iOS.
private struct DeckPreviewComposition: View {
    let layout: ControlDeckLayout
    let content: ControlDeckContent
    let facts: ControlDeckFacts
    let controller: DeskKeyboardController
    let size: CGSize
    let appearance: ControlDeckAppearance
    var finish: ClassicMacFinish = .defaultFinish

    private var classicFinish: ClassicMacFinish? { appearance == .classicMac ? finish : nil }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ControlDeckStyle.background
            LinearGradient(colors: [Color(red: 0.18, green: 0.25, blue: 0.42), Color(red: 0.05, green: 0.07, blue: 0.14)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .overlay(Text("Mac desktop (live video on iPhone)").font(.caption).foregroundColor(.white.opacity(0.7)))
                .frame(width: layout.video.width, height: layout.video.height).offset(x: layout.video.minX, y: layout.video.minY)
            ControlDeckPanelBackground(classicFinish: classicFinish)
                .frame(width: layout.panel.width, height: layout.panel.height).offset(x: layout.panel.minX, y: layout.panel.minY)
            if layout.grabber != .zero {
                ControlDeckGrabber(collapsed: layout.collapsed, setCollapsed: { _ in })
                    .frame(width: layout.grabber.width, height: layout.grabber.height).offset(x: layout.grabber.minX, y: layout.grabber.minY)
            }
            ControlDeckToolbarView(entries: ControlDeckToolbar.entries(panel: content.layoutPanel, facts: facts,
                                                                       appearance: appearance),
                                   perform: { _ in }, foreground: classicFinish?.toolbarColor ?? .white)
                .frame(width: layout.toolbar.width, height: layout.toolbar.height).offset(x: layout.toolbar.minX, y: layout.toolbar.minY)
            if layout.body != .zero {
                switch content {
                case .single(.keyboard):
                    keyboard(in: layout.body, keyHeight: layout.keyHeight, functionKeyHeight: layout.functionKeyHeight)
                case .single(.trackpad):
                    trackpad(in: layout.body)
                case .keyboardAndTrackpad:
                    let classic = ClassicMacInputLayout(body: layout.body)
                    keyboard(in: classic.keyboard, keyHeight: classic.keyHeight, functionKeyHeight: classic.functionKeyHeight)
                    trackpad(in: classic.trackpad)
                }
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .environment(\.colorScheme, .dark)
    }

    private func keyboard(in frame: CGRect, keyHeight: CGFloat, functionKeyHeight: CGFloat) -> some View {
        ZStack {
            ControlDeckKeyboardTray(appearance: appearance)
            DeskKeyboardView(controller: controller, keyHeight: keyHeight, functionKeyHeight: functionKeyHeight,
                             appearance: appearance)
                .padding(ControlDeckLayout.trayPadding)
        }
        .frame(width: frame.width, height: frame.height)
        .clipped()
        .offset(x: frame.minX, y: frame.minY)
    }

    private func trackpad(in frame: CGRect) -> some View {
        TrackpadFinish(cornerRadius: 18, classicFinish: classicFinish)
            .frame(width: frame.width, height: frame.height)
            .offset(x: frame.minX, y: frame.minY)
    }
}
