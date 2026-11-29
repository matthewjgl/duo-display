import XCTest
import SwiftUI
import ImageIO

/// Renders every widget, size and state from the views the extension ships,
/// at the standard (393 pt) and smallest (375 pt) iPhone widget sizes.
@MainActor
final class SideExtendWidgetPreviewTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("build/widgets-family-20261128/previews")

    private struct Phone {
        let name: String
        let small, medium, large, circular, rectangular, inline: CGSize
    }

    private static let phones = [
        Phone(name: "standard", small: .init(width: 158, height: 158), medium: .init(width: 338, height: 158),
              large: .init(width: 338, height: 354), circular: .init(width: 72, height: 72),
              rectangular: .init(width: 160, height: 72), inline: .init(width: 234, height: 26)),
        Phone(name: "smallest", small: .init(width: 148, height: 148), medium: .init(width: 321, height: 148),
              large: .init(width: 321, height: 324), circular: .init(width: 68, height: 68),
              rectangular: .init(width: 153, height: 68), inline: .init(width: 225, height: 26)),
    ]

    private struct Scenario {
        let name: String
        let state: MacHomeWidgetState?
        let now: Date
        let picture: MacScreenPicture?
    }

    private struct Cell {
        let label: String
        let size: CGSize
        let view: AnyView
    }

    private lazy var now: Date = {
        Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 28, hour: 0, minute: 38))!
    }()

    private func paired(wifi: Bool?, relay: Bool?, relaySetUp: Bool = true, screen: Bool) -> MacHomeWidgetState {
        let checked = now.addingTimeInterval(-90)
        return MacHomeWidgetState(peerID: "preview", name: "Matthew’s MacBook Pro", token: UUID(), lastSeen: nil, route: nil,
                                  wifi: wifi.map { .init(ready: $0, at: checked) },
                                  relay: relay.map { .init(ready: $0, at: checked) },
                                  relaySetUp: relaySetUp, screenPreviews: screen,
                                  preview: screen ? .init(capturedAt: now.addingTimeInterval(-25 * 60)) : nil)
    }

    private func scenarios(withPictures: Bool, extra: Bool = false) throws -> [Scenario] {
        let image = try XCTUnwrap(MacScreenPreview.fixtureImage())
        let ready = paired(wifi: true, relay: true, screen: withPictures)
        let picture = withPictures ? ready.preview.map { MacScreenPicture(image: image, capturedAt: $0.capturedAt) } : nil
        var list = [
            Scenario(name: "no-mac", state: nil, now: now, picture: nil),
            Scenario(name: "not-checked", state: paired(wifi: nil, relay: nil, screen: false), now: now, picture: nil),
            Scenario(name: "ready", state: ready, now: now, picture: picture),
            Scenario(name: "stale", state: ready, now: now.addingTimeInterval(6 * 60), picture: picture),
            Scenario(name: "offline", state: paired(wifi: false, relay: false, screen: withPictures), now: now, picture: picture),
        ]
        var remoteOnly = paired(wifi: nil, relay: true, screen: false)
        remoteOnly.wifi = .init(ready: true, at: now.addingTimeInterval(-MacHomeWidgetState.freshness))
        list.append(Scenario(name: "remote-only", state: remoteOnly, now: now, picture: nil))
        if withPictures {
            var waiting = paired(wifi: true, relay: true, screen: false)
            waiting.screenPreviews = true
            list.append(Scenario(name: "ready-no-picture-yet", state: waiting, now: now, picture: nil))
            list.append(Scenario(name: "ready-screen-off", state: paired(wifi: true, relay: true, screen: false), now: now, picture: nil))
        }
        if extra {
            list.append(Scenario(name: "no-relay", state: paired(wifi: false, relay: nil, relaySetUp: false, screen: false),
                                 now: now, picture: nil))
        }
        return list
    }

    private func home<V: View>(_ view: V, _ size: CGSize) -> AnyView {
        AnyView(view.padding(16).frame(width: size.width, height: size.height)
            .background(MacWidgetPalette.background)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .environment(\.colorScheme, .dark))
    }

    private func lock<V: View>(_ view: V, _ size: CGSize, circular: Bool) -> AnyView {
        AnyView(ZStack {
            if circular { Circle().fill(Color.white.opacity(0.16)) }
            view
        }
        .foregroundColor(.white)
        .frame(width: size.width, height: size.height)
        .environment(\.colorScheme, .dark))
    }

    func testRenderEveryWidgetFamilyAndState() throws {
        let previews = try scenarios(withPictures: true)
        let plain = try scenarios(withPictures: false)
        let routes = try scenarios(withPictures: false, extra: true)
        let actions = try scenarios(withPictures: true, extra: true)
        for phone in Self.phones {
            var sheets: [String: [Cell]] = [:]
            for s in plain {
                sheets["quick-connect", default: []] += [
                    Cell(label: "small · \(s.name)", size: phone.small,
                         view: home(QuickConnectWidgetView(state: s.state, now: s.now, layout: .small), phone.small)),
                    Cell(label: "medium · \(s.name)", size: phone.medium,
                         view: home(QuickConnectWidgetView(state: s.state, now: s.now, layout: .medium), phone.medium)),
                ]
                let summary = MacLockScreenSummary(state: s.state, now: s.now)
                sheets["lock-screen", default: []] += [
                    Cell(label: "circular · \(s.name)", size: phone.circular,
                         view: lock(LockScreenWidgetView(summary: summary, layout: .circular), phone.circular, circular: true)),
                    Cell(label: "rectangular · \(s.name)", size: phone.rectangular,
                         view: lock(LockScreenWidgetView(summary: summary, layout: .rectangular), phone.rectangular, circular: false)),
                    Cell(label: "inline · \(s.name)", size: phone.inline,
                         view: lock(LockScreenWidgetView(summary: summary, layout: .inline).font(.system(size: 15, weight: .medium)),
                                    phone.inline, circular: false)),
                ]
            }
            for s in routes {
                sheets["connection-routes", default: []] += [
                    Cell(label: "medium · \(s.name)", size: phone.medium,
                         view: home(RoutesWidgetView(state: s.state, now: s.now, layout: .medium), phone.medium)),
                    Cell(label: "large · \(s.name)", size: phone.large,
                         view: home(RoutesWidgetView(state: s.state, now: s.now, layout: .large), phone.large)),
                ]
            }
            for s in previews {
                for (layout, name, size) in [(MacWidgetLayout.small, "small", phone.small), (.medium, "medium", phone.medium),
                                             (.large, "large", phone.large)] {
                    sheets["mac-preview", default: []].append(
                        Cell(label: "\(name) · \(s.name)", size: size,
                             view: home(MacPreviewWidgetView(state: s.state, now: s.now, picture: s.picture, layout: layout), size)))
                }
            }
            if let ready = previews.first(where: { $0.name == "ready" }) {
                sheets["mac-preview", default: []].append(
                    Cell(label: "medium · ready · privacy redacted", size: phone.medium,
                         view: home(MacPreviewWidgetView(state: ready.state, now: ready.now, picture: ready.picture, layout: .medium)
                            .redacted(reason: .privacy), phone.medium)))
            }
            for s in actions {
                sheets["actions", default: []].append(
                    Cell(label: "large · \(s.name)", size: phone.large,
                         view: home(ActionsWidgetView(state: s.state, now: s.now, picture: s.picture), phone.large)))
            }
            for s in routes where s.name != "not-checked" {
                for quick in MacQuickAction.allCases {
                    sheets["quick-action", default: []].append(
                        Cell(label: "\(quick.rawValue) · \(s.name)", size: phone.small,
                             view: home(QuickActionWidgetView(quick: quick, state: s.state, now: s.now), phone.small)))
                }
            }
            for (widget, cells) in sheets {
                let folder = Self.root.appendingPathComponent(widget).appendingPathComponent(phone.name)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                for cell in cells {
                    let file = cell.label.replacingOccurrences(of: " · ", with: "-").replacingOccurrences(of: " ", with: "-")
                    try write(cell.view, to: folder.appendingPathComponent("\(file).png"))
                }
                try write(sheet(widget, phone: phone.name, cells: cells),
                          to: Self.root.appendingPathComponent("sheet-\(widget)-\(phone.name).png"))
            }
        }
    }

    private func sheet(_ title: String, phone: String, cells: [Cell]) -> some View {
        let columns = cells.first.map { $0.size.width > 250 ? 3 : ($0.size.width > 100 ? 5 : 5) } ?? 4
        let rows = stride(from: 0, to: cells.count, by: columns).map { Array(cells[$0..<min($0 + columns, cells.count)]) }
        return VStack(alignment: .leading, spacing: 18) {
            Text("\(title) · \(phone)").font(.system(size: 20, weight: .bold)).foregroundColor(.white)
            ForEach(rows.indices, id: \.self) { row in
                HStack(alignment: .top, spacing: 18) {
                    ForEach(rows[row].indices, id: \.self) { index in
                        let cell = rows[row][index]
                        VStack(alignment: .leading, spacing: 6) {
                            cell.view
                            Text(cell.label).font(.system(size: 11)).foregroundColor(.gray)
                        }
                    }
                }
            }
        }
        .padding(24)
        .background(LinearGradient(colors: [Color(red: 0.20, green: 0.16, blue: 0.12), Color(red: 0.06, green: 0.05, blue: 0.05)],
                                   startPoint: .top, endPoint: .bottom))
    }

    private func write<V: View>(_ view: V, to url: URL) throws {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.cgImage)
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }
}
