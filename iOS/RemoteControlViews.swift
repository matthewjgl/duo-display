import SwiftUI
import UIKit
import AVFoundation
import Network

/// Loading surface for the selected Mac. The real stream takes its place only
/// after the receiver confirms the first frame for this connection attempt.
struct RemoteConnectionStage: View {
    enum Progress {
        case connecting(RemoteAccessClient.Stage)
        case reconnecting
    }

    let name: String
    let mode: RemoteAccess.Mode
    let route: DesktopConnectionRoute?
    let progress: Progress
    let compact: Bool
    let cancel: () -> Void

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: compact ? 14 : 22) {
                    VStack(spacing: 8) {
                        Image(systemName: "desktopcomputer")
                            .font(.system(size: 24, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 46, height: 46)
                            .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
                            .accessibilityHidden(true)
                        Text(name)
                            .font(.title2.bold())
                            .multilineTextAlignment(.center)
                            .accessibilityAddTraits(.isHeader)
                        Label(mode == .trackpad ? "Trackpad · Wi-Fi" : route?.title ?? (mode == .secondDisplay ? "Second Display" : "Control Desktop"),
                              systemImage: mode == .trackpad ? "rectangle" : route?.symbol ?? "display")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 0) {
                        switch progress {
                        case .connecting(let stage):
                            let current = step(for: stage)
                            progressRow("Prepare connection", position: 0, current: current,
                                        detail: stage == .local || stage == .relay ? stage.rawValue : nil)
                            Divider().padding(.leading, 42)
                            progressRow("Contact the Mac", position: 1, current: current,
                                        detail: stage == .request && route == .usb ? "Waiting for a response over USB." : nil)
                            Divider().padding(.leading, 42)
                            progressRow(mode == .trackpad ? "Start Trackpad" : "Start secure video", position: 2, current: current)
                        case .reconnecting:
                            HStack(spacing: 10) {
                                ProgressView().tint(Color.accentColor).accessibilityHidden(true)
                                Text("Reconnecting…").font(.subheadline)
                            }
                            .padding(14)
                        }
                    }
                    .frame(maxWidth: 360, alignment: .leading)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))

                    Button("Cancel", action: cancel)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .frame(maxWidth: 360, minHeight: 44)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
                        .buttonStyle(.plain)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, compact ? 12 : 24)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
        }
        .accessibilityIdentifier("remote-connection-stage")
    }

    private func step(for stage: RemoteAccessClient.Stage) -> Int {
        switch stage {
        case .local, .relay: return 0
        case .request: return 1
        case .stream: return 2
        }
    }

    private func progressRow(_ title: String, position: Int, current: Int, detail: String? = nil) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Group {
                if position == current {
                    ProgressView().tint(Color.accentColor).controlSize(.small)
                } else {
                    Image(systemName: position < current ? "checkmark.circle.fill" : "circle.dotted")
                }
            }
            .frame(width: 20)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline.weight(position == current ? .semibold : .regular))
                if let detail {
                    Text(detail).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if position < current {
                Text("Complete").font(.footnote).foregroundStyle(.secondary).accessibilityHidden(true)
            }
        }
        .foregroundStyle(position == current ? Color.accentColor : position > current ? Color.secondary : Color.primary)
        .frame(minHeight: 44)
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
        .accessibilityValue(position < current ? "Complete" : position == current ? "In progress" : "Waiting")
    }
}

struct RemoteConnectionBackground: View {
    var body: some View {
        RadialGradient(colors: [Color.accentColor.opacity(0.12), .clear],
                       center: .top, startRadius: 12, endRadius: 450)
            .background(Color(.systemGroupedBackground))
            .ignoresSafeArea().allowsHitTesting(false).accessibilityHidden(true)
    }
}

// MARK: - Home (idle screen)

/// The home screen's live side: builds the snapshot from the connection
/// clients and owns the availability checks and sheets behind its controls.
struct PhoneDevicesSection<Footer: View>: View {
    @ObservedObject var receiver: StreamReceiver
    let localBusy: Bool
    let previewScene: String?
    let localAlerts: [String]
    let acceptsQuickConnect: Bool
    @Binding var showScanner: Bool
    let openSettings: () -> Void
    let openSupport: () -> Void
    let startSecondDisplay: (TrustedPeerRegistry.Record) -> Void
    @ViewBuilder var footer: Footer

    @ObservedObject private var client = RemoteAccessClient.shared
    @ObservedObject private var trusted = TrustedConnections.shared
    @ObservedObject private var coordinator = PairingApprovalCoordinator.shared
    @ObservedObject private var quickConnectRequests = QuickConnectRequests.shared
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("deviceName") private var deviceName = ""
    @AppStorage("duo.selectedPairedMac") private var selectedMacID = ""
    @AppStorage(PhoneHomeSnapshot.throughputKey) private var lastThroughputMbps = 0.0
    @State private var pendingScan: String?
    @State private var routeMac: TrustedPeerRegistry.Record?
    @State private var choosingMac = false
    @State private var showAlerts = false
    @State private var phoneLink: NetworkLink?
    @State private var quickConnect: (name: String, task: Task<Void, Never>)?
    @State private var shortcutNeedsPairing = false
    #if DEBUG
    @State private var previewRoute: DesktopConnectionRoute?
    @State private var pendingPreviewRoute: DesktopConnectionRoute?
    @State private var previewTrackpad = false
    #endif

    private var macs: [TrustedPeerRegistry.Record] {
        #if DEBUG
        if let previewScene {
            if previewScene == "empty" { return [] }
            let name = previewScene == "long-name" ? "Matthew’s studio MacBook Pro with a very long device name" : "Matthew’s MacBook Pro"
            return [.init(id: "fixture-mac", name: name)]
        }
        #endif
        return trusted.rememberedPeers
    }

    private var selectedMac: TrustedPeerRegistry.Record? {
        macs.first { $0.id == selectedMacID } ?? macs.first
    }

    private var readyShortcutRequest: QuickConnectRequests.Request? {
        guard acceptsQuickConnect, scenePhase == .active else { return nil }
        return quickConnectRequests.pending
    }

    var body: some View {
        PhoneHomeDashboard(snapshot: snapshot, logo: Image("AppLogo"), canConnect: canConnect, actions: actions) {
            statusCard
            if let status = client.pairingStatus {
                PhoneHomeCard {
                    Label(status, systemImage: "qrcode.viewfinder").font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            footer
        }
        .task(id: scenePhase) {
            guard previewScene == nil else { return }
            guard scenePhase == .active else {
                client.stopAvailabilityChecks(invalidate: true)
                return
            }
            var refreshDelay: UInt64 = 5_000_000_000
            while !Task.isCancelled {
                client.refreshAvailability()
                do { try await Task.sleep(nanoseconds: refreshDelay) } catch { return }
                refreshDelay = 30_000_000_000
                if canConnect, !macs.isEmpty, trusted.macs.isEmpty, trusted.discoveryFailure == nil {
                    trusted.retryBrowse(receiver: receiver)
                }
            }
        }
        .task(id: scenePhase) {
            guard previewScene == nil, scenePhase == .active else { return }
            let monitor = NWPathMonitor()
            let filter = PathChangeFilter()
            let paths = AsyncStream<NWPath>(bufferingPolicy: .bufferingNewest(1)) { continuation in
                monitor.pathUpdateHandler = { continuation.yield($0) }
                continuation.onTermination = { _ in monitor.cancel() }
                monitor.start(queue: DispatchQueue(label: "SideExtend.remote-availability"))
            }
            for await path in paths {
                phoneLink = NetworkLink(path: path)
                guard filter.changed(path) else { continue }
                client.stopAvailabilityChecks(invalidate: true)
                client.refreshAvailability()
            }
        }
        .onChange(of: client.servers) { _ in
            if previewScene == nil && scenePhase == .active { client.refreshAvailability() }
        }
        .onChange(of: trusted.macs) { _ in
            if previewScene == nil && scenePhase == .active { client.refreshAvailability() }
        }
        .onAppear(perform: updateWidget)
        .onChange(of: selectedMac) { _ in updateWidget() }
        .onChange(of: client.widgetChecks) { _ in updateWidget() }
        .onChange(of: client.remoteMacIDs) { _ in updateWidget() }
        .onOpenURL(perform: connectFromWidget)
        .task(id: readyShortcutRequest) {
            guard let request = readyShortcutRequest, quickConnectRequests.take(request), canConnect else { return }
            guard let mac = selectedMac else {
                shortcutNeedsPairing = true
                return
            }
            connectBest(to: mac, wifi: .notChecked)
        }
        .alert("Pair a Mac to use Quick Connect", isPresented: $shortcutNeedsPairing) {
            Button("Add Mac") { showScanner = true }
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background { cancelQuickConnect() }
        }
        .onDisappear {
            cancelQuickConnect()
            guard previewScene == nil else { return }
            client.stopAvailabilityChecks()
        }
        .sheet(item: $routeMac, onDismiss: {
            #if DEBUG
            previewRoute = pendingPreviewRoute
            pendingPreviewRoute = nil
            #endif
        }) { mac in
            PhoneDesktopRoutePicker(name: mac.name, options: routes(for: mac), canConnect: canConnect) { route in
                connectDesktop(route, to: mac)
            }
            .modifier(DesktopRouteSheetSizing())
            .task {
                guard previewScene == nil else { return }
                while !Task.isCancelled {
                    if scenePhase == .active { client.refreshAvailability() }
                    do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
                }
            }
        }
        .sheet(isPresented: $showScanner, onDismiss: {
            guard let text = pendingScan else { return }
            pendingScan = nil
            let name = deviceName.isEmpty ? UIDevice.current.name : deviceName
            guard previewScene == nil else { return }
            // A nearby pairing code from Devices on the Mac dials the Mac directly over Wi-Fi.
            if let invite = LocalPairingInvite(text) {
                let local = LocalPairingInvite.hosts(fromCandidates: RemoteAccessClient.localCandidates(port: 0))
                _ = PairingDiscovery.shared.pair(invite: invite, name: PhoneName.current().name, localAddresses: local) { [receiver] peer in
                    TrustedConnections.shared.rememberDirectHosts(invite.hosts, for: peer)
                    _ = TrustedConnections.shared.connectAfterPairing(peer, receiver: receiver)
                }
                return
            }
            client.pair(scanned: text, deviceName: name)
        }) {
            PairingScannerSheet { text in pendingScan = text; showScanner = false }
        }
        .sheet(isPresented: $choosingMac) {
            PhoneMacPicker(macs: macs, selectedID: selectedMac?.id, enabled: canConnect) { id in
                selectedMacID = id
                client.clearFailure()
                choosingMac = false
            }
            .modifier(DesktopRouteSheetSizing())
        }
        .sheet(isPresented: $showAlerts) {
            PhoneAlertsSheet(alerts: snapshot.alerts).modifier(DesktopRouteSheetSizing())
        }
        #if DEBUG
        .fullScreenCover(isPresented: $previewTrackpad) {
            if let mac = selectedMac {
                TrackpadWorkspace(name: mac.name, receiver: receiver, inputEnabled: false, previewOnly: true) {
                    previewTrackpad = false
                }
            }
        }
        .fullScreenCover(item: $previewRoute) { route in
            GeometryReader { geometry in
                ZStack {
                    RemoteConnectionBackground()
                    RemoteConnectionStage(name: selectedMac?.name ?? "Mac", mode: .desktop, route: route,
                                          progress: .connecting(.request), compact: geometry.size.height < 360) {
                        previewRoute = nil
                    }
                }
            }
        }
        #endif
    }

    private var actions: PhoneHomeActions {
        PhoneHomeActions(openAlerts: { showAlerts = true },
                         addMac: { showScanner = true },
                         openSettings: openSettings,
                         selectMac: { choosingMac = true },
                         quickConnect: connectFromDashboard,
                         openTrackpad: openTrackpad,
                         perform: perform,
                         openRoutes: { routeMac = selectedMac },
                         openSupport: openSupport)
    }

    /// Each desktop tile tries exactly its own route, ready or not, as the
    /// chooser rows do. Second Display keeps its automatic routing.
    private func perform(_ action: PhoneHomeSnapshot.Action) {
        guard let mac = selectedMac else { return }
        if let route = action.desktopRoute {
            connectDesktop(route, to: mac)
            return
        }
        guard canConnect, previewScene == nil else { return }
        client.clearFailure()
        startSecondDisplay(mac)
    }

    private var snapshot: PhoneHomeSnapshot {
        var home = PhoneHomeSnapshot(alerts: alerts)
        guard let mac = selectedMac else { return home }
        let routes = routes(for: mac)
        for status in routes where status.available {
            if let action = PhoneHomeSnapshot.Action.allCases.first(where: { $0.desktopRoute == status.route }) {
                home.ready.insert(action)
            }
        }
        // Second Display uses the verified nearby Mac or its relay, never USB.
        if routes.contains(where: { $0.available && $0.route != .usb }) { home.ready.insert(.secondDisplay) }
        let presence: PhoneHomeSnapshot.Presence = routes.contains(where: \.available) ? .online
            : routes.contains(where: \.checking) ? .checking : .offline
        let reported = client.macStatus[mac.id]
        home.mac = .init(name: mac.name, presence: presence,
                         latencyMs: client.localLatencyMs[mac.id] ?? client.relayLatencyMs[mac.id],
                         battery: reported?.battery, link: reported?.link ?? phoneLink)
        home.throughputMbps = lastThroughputMbps > 0 ? lastThroughputMbps : nil
        home.usbVerified = home.ready.contains(.wiredUSB)
        #if DEBUG
        if previewScene != nil {
            let sample = PhoneHomeSnapshot.mockup
            let remotePreview = previewScene == "remote"
            home.mac?.latencyMs = remotePreview ? 167 : sample.mac?.latencyMs
            home.mac?.battery = remotePreview ? nil : sample.mac?.battery
            home.mac?.link = remotePreview ? .cellular : sample.mac?.link
            home.throughputMbps = remotePreview ? 5.6 : sample.throughputMbps
        }
        #endif
        return home
    }

    private var alerts: [String] {
        var items = localAlerts
        if case .failed(let message) = client.phase { items.append(message) }
        if let failure = trusted.discoveryFailure { items.append(failure) }
        if let status = client.pairingStatus { items.append(status) }
        var seen = Set<String>()
        return items.filter { seen.insert($0).inserted }
    }

    @ViewBuilder private var statusCard: some View {
        if let waiting = quickConnect {
            progress("\(waiting.name): \(RemoteAccessClient.Stage.local.rawValue)") {
                cancelQuickConnect()
            }
        } else {
            sessionStatusCard
        }
    }

    @ViewBuilder private var sessionStatusCard: some View {
        switch client.phase {
        case .connecting(let name, let stage):
            progress("\(name): \(stage.rawValue)") { client.cancel() }
        case .reconnecting(let name):
            progress("Reconnecting to \(name)…") { client.cancel() }
        case .connected(let name):
            PhoneHomeCard {
                if let route = client.activeRoute {
                    Label("Connected to \(name) · \(route.title)", systemImage: route.symbol).font(.subheadline)
                } else {
                    Label("Connected to \(name)", systemImage: "display").font(.subheadline)
                }
            }
        case .failed(let message):
            PhoneHomeCard {
                Label(message, systemImage: "exclamationmark.triangle.fill").font(.subheadline)
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        default: EmptyView()
        }
    }
    private func progress(_ text: String, cancel: @escaping () -> Void) -> some View {
        PhoneHomeCard {
            HStack(spacing: 10) {
                ProgressView()
                Text(text).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Cancel", action: cancel).frame(minHeight: 44)
            }.accessibilityElement(children: .contain)
        }
    }
    private var canConnect: Bool {
        !localBusy && !client.isConnecting && !client.isPairing && !receiver.connected && coordinator.prompt == nil
            && quickConnect == nil
    }

    private func connectDesktop(_ route: DesktopConnectionRoute, to mac: TrustedPeerRegistry.Record) {
        guard canConnect else { return }
        #if DEBUG
        if previewScene != nil {
            if routeMac != nil {
                pendingPreviewRoute = route
                routeMac = nil
            } else {
                previewRoute = route
            }
            return
        }
        #endif
        routeMac = nil
        client.connect(macID: mac.id, name: mac.name, receiver: receiver, route: route)
    }

    private func openTrackpad() {
        guard canConnect, let mac = selectedMac else { return }
        #if DEBUG
        if previewScene != nil { previewTrackpad = true; return }
        #endif
        client.connect(macID: mac.id, name: mac.name, receiver: receiver, mode: .trackpad, route: .wifi)
    }

    private func updateWidget() {
        #if DEBUG
        if previewScene != nil {
            MacWidgetStore.shared.writeFixture(macID: selectedMac?.id, name: selectedMac?.name ?? "")
            return
        }
        #endif
        guard previewScene == nil else { return }
        let mac = selectedMac
        MacWidgetStore.shared.write(MacHomeWidgetState.next(
            after: MacWidgetStore.shared.stored, macID: mac?.id, name: mac?.name ?? "",
            checks: mac.flatMap { client.widgetChecks[$0.id] } ?? [:],
            relaySetUp: mac.map { client.remoteMacIDs.contains($0.id) } ?? false,
            screenPreviews: MacWidgetStore.shared.screenPreviewsOn))
    }

    /// Acts on a widget link only when it carries the token of the stored
    /// state and that Mac is still selected. Each action keeps its own rules.
    private func connectFromWidget(_ url: URL) {
        guard let mac = selectedMac, canConnect, let state = MacWidgetStore.shared.stored,
              let action = state.action(for: url, selectedPeer: mac.id) else { return }
        switch action {
        case .open, .refreshSnapshot: return
        case .connect(let route): connectDesktop(route, to: mac)
        case .secondDisplay: perform(.secondDisplay)
        case .trackpad: openTrackpad()
        case .connectBest: connectBest(to: mac, wifi: state.reading(.wifi, at: .now))
        }
    }

    private func cancelQuickConnect() {
        quickConnect?.task.cancel()
        quickConnect = nil
    }

    private func connectFromDashboard() {
        guard canConnect, let mac = selectedMac else { return }
        connectBest(to: mac, wifi: .notChecked)
    }

    /// One route for Quick Connect, decided by `MacHomeWidgetState.connectBest`.
    /// Cable proof arrives only with the app in front and a cold launch has no
    /// LAN answer yet, so the decision may wait briefly, with the Wi-Fi check
    /// on screen. The chosen route is the only one tried.
    private func connectBest(to mac: TrustedPeerRegistry.Record, wifi: MacHomeWidgetState.Reading) {
        #if DEBUG
        if previewScene != nil {
            let decision = MacHomeWidgetState.connectBest(
                elapsed: 0, cableVerified: choice(.usb, mac: mac).available, mayHaveCable: false,
                lanProof: choice(.wifi, mac: mac).available ? .positive : .negative,
                wifi: wifi, relayConfigured: choice(.awayFromHome, mac: mac).available, phone: .unknown)
            if case .route(let route) = decision {
                connectDesktop(route, to: mac)
            }
            return
        }
        #endif
        let start = ProcessInfo.processInfo.systemUptime
        UIDevice.current.isBatteryMonitoringEnabled = true
        let mayHaveCable = UIDevice.current.batteryState != .unplugged
        if mayHaveCable { client.startCableAvailability() }
        func decide() -> MacHomeWidgetState.ConnectDecision {
            let lan: MacHomeWidgetState.LANProof
            switch client.localAvailability[mac.id] {
            case .local: lan = .positive
            case .unavailable: lan = .negative
            default: lan = .unknown
            }
            return MacHomeWidgetState.connectBest(
                elapsed: ProcessInfo.processInfo.systemUptime - start, cableVerified: client.cableAvailability(for: mac.id) == .local,
                mayHaveCable: mayHaveCable, lanProof: lan, wifi: wifi, relayConfigured: client.server(for: mac.id) != nil,
                phone: phoneLink == nil ? .unknown : phoneLink == .cellular ? .cellularOnly : .local)
        }
        if case .route(let route) = decide() { return connectDesktop(route, to: mac) }
        let task = Task { @MainActor in
            while true {
                do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
                guard case .route(let route) = decide() else { continue }
                quickConnect = nil
                if selectedMac?.id == mac.id { connectDesktop(route, to: mac) }
                return
            }
        }
        quickConnect = (mac.name, task)
    }

    private func routes(for mac: TrustedPeerRegistry.Record) -> [DesktopRouteStatus] {
        DesktopConnectionRoute.allCases.map { choice($0, mac: mac) }
    }

    private func choice(_ route: DesktopConnectionRoute, mac: TrustedPeerRegistry.Record) -> DesktopRouteStatus {
        let state: RemoteAccessClient.Availability?
        let missing: DesktopRouteStatus.Readiness
        switch route {
        case .usb:
            state = previewScene == "wired" ? .local : client.cableAvailability(for: mac.id)
            missing = .unavailable(summary: "Unverified", detail: "Connect this device to the Mac with a USB data cable and unlock it.")
        case .wifi:
            if let previewScene, !["long-name", "remote", "offline"].contains(previewScene) {
                state = .local
            } else {
                state = trusted.result(for: mac.id) == nil ? nil : (client.localAvailability[mac.id] ?? .checking)
            }
            if let failure = trusted.discoveryFailure {
                missing = .unavailable(summary: "Discovery unavailable", detail: failure)
            } else {
                missing = .unavailable(summary: "Mac not found", detail: "Tap to search again. Keep SideExtend open on the Mac and allow Local Network access on both devices.")
            }
        case .awayFromHome:
            state = if let previewScene { previewScene == "offline" ? nil : .online } else { client.availability[mac.id] }
            missing = client.remoteMacIDs.contains(mac.id) ? .checking :
                .unavailable(summary: "Not set up", detail: "Set up Away from Home in SideExtend on your Mac.")
        }
        let readiness: DesktopRouteStatus.Readiness
        switch state {
        case .online, .local: readiness = .available
        case .checking: readiness = .checking
        case .unavailable(let detail): readiness = .unavailable(summary: "Unavailable", detail: detail)
        case nil: readiness = missing
        }
        return .init(route: route, readiness: readiness)
    }
}

private struct PhoneDesktopRoutePicker: View {
    let name: String
    let options: [DesktopRouteStatus]
    let canConnect: Bool
    let connect: (DesktopConnectionRoute) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        AdaptiveNavigation {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(name)
                        .font(.title3.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                        .padding(.bottom, 4)
                    VStack(spacing: 0) {
                        ForEach(options) { option in
                            if option.id != options.first?.id { Divider().padding(.leading, 46) }
                            DesktopRouteRow(status: option, showsDetails: true, enabled: canConnect) {
                                connect(option.route)
                            }
                            .accessibilityIdentifier("desktop-route-\(option.route.rawValue)")
                        }
                    }
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Connect using")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }
}

/// Selects which paired Mac the home screen shows and connects to.
private struct PhoneMacPicker: View {
    let macs: [TrustedPeerRegistry.Record]
    let selectedID: String?
    let enabled: Bool
    let select: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        AdaptiveNavigation {
            List(macs) { mac in
                Button { select(mac.id) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "laptopcomputer").foregroundStyle(.secondary).accessibilityHidden(true)
                        Text(mac.name).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        if mac.id == selectedID {
                            Image(systemName: "checkmark").foregroundStyle(Color.accentColor).accessibilityHidden(true)
                        }
                    }
                    .frame(minHeight: 44)
                }
                .disabled(!enabled)
                .accessibilityAddTraits(mac.id == selectedID ? .isSelected : [])
            }
            .navigationTitle("Paired Macs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

private struct PhoneAlertsSheet: View {
    let alerts: [String]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        AdaptiveNavigation {
            List {
                if alerts.isEmpty {
                    Text("No alerts").foregroundStyle(.secondary)
                } else {
                    ForEach(alerts, id: \.self) { alert in
                        Label(alert, systemImage: "exclamationmark.circle")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .navigationTitle("Alerts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

private struct DesktopRouteSheetSizing: ViewModifier {
    @Environment(\.dynamicTypeSize) private var textSize

    func body(content: Content) -> some View {
        if #available(iOS 16, *) {
            content.presentationDetents(textSize.isAccessibilitySize ? [.large] : [.medium, .large])
                .presentationDragIndicator(.visible)
        } else {
            content
        }
    }
}

// MARK: - QR scanner

/// Camera QR scanner with a paste fallback (no camera, simulator, or denied access).
struct PairingScannerSheet: View {
    let onCode: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var pasted = ""
    @State private var cameraState: String?
    @State private var cameraAuthorization = AVCaptureDevice.authorizationStatus(for: .video)

    private var cameraMessage: String? {
        switch cameraAuthorization {
        case .denied: return "Camera access is off. Paste the pairing link or go to Settings → Apps → SideExtend to allow the camera."
        case .restricted: return "The camera is unavailable. Paste the pairing link to continue."
        default: return cameraState
        }
    }

    var body: some View {
        AdaptiveNavigation {
            ScrollView {
                VStack(spacing: 18) {
                    ZStack {
                        Color.black.accessibilityHidden(true)
                        if cameraAuthorization == .authorized || cameraAuthorization == .notDetermined {
                            QRCameraView(onCode: onCode, onState: {
                                cameraState = $0
                                cameraAuthorization = AVCaptureDevice.authorizationStatus(for: .video)
                            })
                            .accessibilityHidden(true)
                        }
                        RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.7), lineWidth: 2)
                            .padding(36).allowsHitTesting(false).accessibilityHidden(true)
                        if let cameraMessage {
                            Text(cameraMessage).font(.subheadline).multilineTextAlignment(.center).padding()
                                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                        }
                    }
                    .aspectRatio(1, contentMode: .fit)
                    .frame(maxWidth: 350)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    Text("Point the camera at the pairing QR code in SideExtend on your Mac: Devices → Pairing QR code for this Wi-Fi, or Remote Control for Away from Home. You’ll compare a 6-digit code before anything is trusted.")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    if cameraAuthorization == .denied {
                        Button("Open Settings") {
                            if let settings = URL(string: UIApplication.openSettingsURLString) { openURL(settings) }
                        }
                    }
                    HStack {
                        TextField("Or paste the pairing link", text: $pasted)
                            .textFieldStyle(.roundedBorder).textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button("Pair") { onCode(pasted) }.disabled(pasted.isEmpty)
                    }
                }
                .padding(20)
                .frame(maxWidth: 500)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: scenePhase) { phase in
                guard phase == .active, cameraAuthorization != .notDetermined else { return }
                let status = AVCaptureDevice.authorizationStatus(for: .video)
                if status != cameraAuthorization { cameraState = nil; cameraAuthorization = status }
            }
            .navigationTitle("Pair a Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }
}

struct QRCameraView: UIViewRepresentable {
    let onCode: (String) -> Void
    let onState: (String?) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }
    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.backgroundColor = .black
        let coordinator = context.coordinator
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            DispatchQueue.main.async { [weak coordinator, weak view] in
                guard let coordinator, let view else { return }
                coordinator.start(in: view, onState: onState)
            }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak coordinator, weak view] granted in
                DispatchQueue.main.async {
                    guard let coordinator, let view, !coordinator.dismantled else { return }
                    if granted { coordinator.start(in: view, onState: onState) }
                    else { onState(nil) }
                }
            }
        default: DispatchQueue.main.async { onState(nil) }
        }
        return view
    }
    func updateUIView(_ view: PreviewView, context: Context) {}
    static func dismantleUIView(_ view: PreviewView, coordinator: Coordinator) { coordinator.dismantle() }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }
    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        private static let captureQueue = DispatchQueue(label: "SideExtend.qr-camera")
        private let session = AVCaptureSession()
        private let onCode: (String) -> Void
        private var delivered = false
        /// Set when the sheet is dismissed: a late permission grant must not start capture.
        private(set) var dismantled = false
        init(onCode: @escaping (String) -> Void) { self.onCode = onCode }
        func start(in view: PreviewView, onState: @escaping (String?) -> Void) {
            guard !dismantled else { return }
            guard let device = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input) else { onState("No camera available. Paste the pairing link instead."); return }
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { onState("The camera can’t scan codes right now."); return }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            view.preview.session = session
            view.preview.videoGravity = .resizeAspectFill
            onState(nil)
            Self.captureQueue.async { self.session.startRunning() }
        }
        func stop() { Self.captureQueue.async { self.session.stopRunning() } }
        func dismantle() { dismantled = true; stop() }
        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard !delivered, let code = objects.compactMap({ ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue })
                    .first(where: { $0.hasPrefix(RemoteInvitation.scheme + "://") }) else { return }
            delivered = true
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            stop(); onCode(code)
        }
    }
}

// MARK: - Standalone Trackpad

struct TrackpadWorkspace: View {
    let name: String
    let receiver: StreamReceiver
    let inputEnabled: Bool
    var previewOnly = false
    let disconnect: () -> Void

    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sideextend.trackpad.hasUsedGestures") private var hasUsedGestures = false
    @State private var rim = Rim.idle

    private enum Rim: Equatable {
        case idle, click(UUID), dragging
    }

    var body: some View {
        GeometryReader { geometry in
            let landscape = geometry.size.width > geometry.size.height
            let rail = landscape && !textSize.isAccessibilitySize
            DeskTrackpadSurface(receiver: receiver, inputEnabled: inputEnabled,
                                previewOnly: previewOnly, feedback: respond)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background {
                    padFinish.allowsHitTesting(false).accessibilityHidden(true)
                }
                .accessibilityElement()
                .accessibilityLabel("Trackpad surface")
                .accessibilityHint("Move the Mac pointer. Tap to click, hold and move to drag, or use two fingers to scroll or secondary click.")
                .accessibilityIdentifier("standalone-trackpad")
                .overlay(alignment: .bottom) {
                    if !hasUsedGestures {
                        gestureTips
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, landscape ? 8 : 12)
                .safeAreaInset(edge: .leading, spacing: 0) {
                    if rail {
                        sideRail.padding(.leading, 14).padding(.vertical, 8)
                    }
                }
                .safeAreaInset(edge: .top, spacing: 0) {
                    if !rail {
                        header.padding(.horizontal, 14).padding(.top, landscape ? 8 : 12)
                    }
                }
        }
        .background {
            LinearGradient(colors: [Color(white: 0.12), Color(white: 0.075)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .environment(\.colorScheme, .dark)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: hasUsedGestures)
        .task(id: rim) {
            guard case .click(let token) = rim else { return }
            try? await Task.sleep(nanoseconds: 130_000_000)
            guard !Task.isCancelled, rim == .click(token) else { return }
            settleRim()
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            trackpadTitle(compact: false).layoutPriority(1)
            Spacer(minLength: 0)
            disconnectButton
        }
    }

    private var sideRail: some View {
        VStack(alignment: .leading, spacing: 10) {
            trackpadTitle(compact: true)
            Spacer(minLength: 0)
            disconnectButton
        }
        .padding(10)
        .frame(width: 116, alignment: .leading)
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(.white.opacity(0.10))
                .frame(width: 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func trackpadTitle(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Trackpad")
                .font((compact ? Font.headline : .title2).weight(.bold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.70)
                .accessibilityAddTraits(.isHeader)
            HStack(alignment: .top, spacing: 6) {
                Circle().fill(PhoneHomeStyle.green).frame(width: 7, height: 7).padding(.top, 4)
                Text(name)
                    .font(compact ? .footnote : .subheadline)
                    .foregroundStyle(Color.white.opacity(0.76))
                    .lineLimit(compact || textSize.isAccessibilitySize ? 2 : 1)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(name))
            .accessibilityValue("Connected")
        }
    }

    private var disconnectButton: some View {
        Button(role: .destructive, action: disconnect) {
            Label("Disconnect", systemImage: "xmark")
                .labelStyle(.iconOnly)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.88))
                .frame(width: 32, height: 32)
                .background(Color.white.opacity(0.09), in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("trackpad-disconnect")
    }

    private var gestureTips: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Tap to click", systemImage: "hand.tap")
            Label("Two fingers to scroll", systemImage: "arrow.up.and.down")
            Label("Hold, then move to drag", systemImage: "hand.draw")
        }
        .font(.footnote.weight(.medium))
        .foregroundStyle(Color.white.opacity(0.80))
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 12))
        .padding(16)
        .transition(.opacity)
    }

    private func respond(to feedback: TrackpadPadFeedback) {
        if !hasUsedGestures { hasUsedGestures = true }
        switch feedback {
        case .interaction: break
        case .click: rim = .click(UUID())
        case .dragBegan: rim = .dragging
        case .dragEnded: settleRim()
        }
    }

    private func settleRim() {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.20)) {
            rim = .idle
        }
    }

    private var padFinish: some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        let feedbackColor = PhoneDashboardColor.cyan.opacity(rim == .dragging ? 0.86 : 0.62)
        return shape
            .fill(LinearGradient(colors: [Color(red: 0.235, green: 0.248, blue: 0.271),
                                         Color(red: 0.151, green: 0.164, blue: 0.188),
                                         Color(red: 0.103, green: 0.113, blue: 0.137)],
                                 startPoint: .top, endPoint: .bottom))
            .shadow(color: .black.opacity(0.72), radius: 13, x: 0, y: 7)
            .overlay {
                shape.strokeBorder(LinearGradient(colors: [Color.white.opacity(0.30),
                                                          Color.white.opacity(0.065),
                                                          Color.black.opacity(0.55)],
                                                   startPoint: .top, endPoint: .bottom), lineWidth: 1)
            }
            .overlay {
                shape.inset(by: 1).strokeBorder(Color.black.opacity(0.34), lineWidth: 1)
            }
            .overlay {
                shape.strokeBorder(feedbackColor, lineWidth: 1.5)
                    .shadow(color: feedbackColor.opacity(0.72), radius: 5)
                    .opacity(rim == .idle ? 0 : 1)
            }
    }
}

// MARK: - Desk Mode

/// Desk Mode: the Mac desktop above a keyboard and trackpad on a foldable
/// with an active sideways fold. Layout, keys and chrome are shared.
struct DeskWorkspace<Video: View>: View {
    @ObservedObject var receiver: StreamReceiver
    @Binding var deskMode: Bool
    let inputEnabled: Bool
    let video: Video
    @StateObject private var keyboard = DeskKeyboardController()
    @Environment(\.scenePhase) private var scenePhase

    init(receiver: StreamReceiver, deskMode: Binding<Bool>, inputEnabled: Bool, @ViewBuilder video: () -> Video) {
        self.receiver = receiver; self._deskMode = deskMode; self.inputEnabled = inputEnabled; self.video = video()
    }

    var body: some View {
        GeometryReader { geometry in
            let insets = geometry.safeAreaInsets
            let plan = DeskLayoutPlan.make(size: geometry.size,
                                           insets: (insets.top, insets.leading, insets.bottom, insets.trailing),
                                           video: receiver.videoSize)
            ZStack(alignment: .topLeading) {
                Color(.systemBackground)
                video.frame(width: plan.video.width, height: plan.video.height)
                    .offset(x: plan.video.minX, y: plan.video.minY)
                DeskToolbar(status: status, nativeKeyboardEnabled: receiver.macSupportsKeyboard && receiver.keyboardPresentation.focus?.allowsTyping == true,
                            privacyAvailable: receiver.macSupportsPrivacyScreen, privacyOn: receiver.privacyScreenOn,
                            openNativeKeyboard: { keyboard.reset(); receiver.showPhoneKeyboard() },
                            togglePrivacy: { receiver.setPrivacyScreen(!receiver.privacyScreenOn) },
                            exit: { deskMode = false })
                    .frame(width: plan.toolbar.width, height: plan.toolbar.height)
                    .offset(x: plan.toolbar.minX, y: plan.toolbar.minY)
                DeskKeyboardView(controller: keyboard, functionRow: plan.functionRow, keyHeight: plan.keyHeight)
                    .frame(width: plan.keyboard.width, height: plan.keyboard.height)
                    .offset(x: plan.keyboard.minX, y: plan.keyboard.minY)
                    .allowsHitTesting(inputEnabled)
                DeskTrackpadSurface(receiver: receiver, inputEnabled: inputEnabled)
                    .background(DeskTrackpadChrome())
                    .frame(width: plan.trackpad.width, height: plan.trackpad.height)
                    .offset(x: plan.trackpad.minX, y: plan.trackpad.minY)
                    .accessibilityElement().accessibilityLabel("Trackpad")
                    .accessibilityHint("Move the Mac pointer. Tap to click, hold then move to drag, two fingers to scroll.")
            }
            .onChange(of: geometry.size) { _ in keyboard.reset() }
        }
        // The system keyboard (globe) overlays the desk controls; it must not
        // resize the desktop a second time.
        .ignoresSafeArea(.keyboard)
        .onAppear { configure() }
        .onDisappear { keyboard.reset() }
        .onChange(of: scenePhase) { phase in if phase != .active { keyboard.reset() } }
        .onChange(of: inputEnabled) { enabled in if !enabled { keyboard.reset() } }
        .onChange(of: receiver.connected) { _ in keyboard.reset(); sync() }
        .onChange(of: receiver.macSupportsKeyboardKeys) { _ in sync() }
        .onChange(of: receiver.keyboardPresentation) { _ in sync() }
        .onChange(of: receiver.keyboardPresentation.focus?.token) { token in keyboard.focusChanged(to: token) }
    }

    private var status: String? {
        DeskKeyboardStatus.text(macSupportsKeyboard: receiver.macSupportsKeyboard,
                                physicalKeys: receiver.macSupportsKeyboardKeys,
                                focus: receiver.keyboardPresentation.focus) ?? receiver.keyboardError
    }

    private func sync() {
        keyboard.physicalKeysSupported = receiver.macSupportsKeyboardKeys
        keyboard.typingAvailable = DeskKeyboardStatus.typingAvailable(macSupportsKeyboard: receiver.macSupportsKeyboard,
                                                                      focus: receiver.keyboardPresentation.focus)
    }

    private func configure() {
        keyboard.focusChanged(to: receiver.keyboardPresentation.focus?.token)
        sync()
        // The user's Input haptics setting (Off/Light/Standard/Strong), read per key.
        keyboard.feedback = { PhoneHaptics.key() }
        keyboard.send = { [weak receiver = self.receiver] output in
            guard let receiver else { return false }
            switch output {
            case .text(let text): return receiver.sendDeskKeyboard(.text, text: text)
            case .backspace: return receiver.sendDeskKeyboard(.backspace)
            case .enter: return receiver.sendDeskKeyboard(.enter)
            case .key(let name, let modifiers): return receiver.sendDeskKeyboard(.key, key: name, modifiers: modifiers)
            }
        }
    }
}

enum TrackpadPadFeedback {
    case interaction, click, dragBegan, dragEnded
}

struct DeskTrackpadSurface: UIViewRepresentable {
    let receiver: StreamReceiver
    let inputEnabled: Bool
    var previewOnly = false
    var feedback: ((TrackpadPadFeedback) -> Void)?

    func makeUIView(context: Context) -> PadView {
        let view = PadView()
        view.receiver = receiver
        updateUIView(view, context: context)
        return view
    }
    func updateUIView(_ view: PadView, context: Context) {
        view.feedback = feedback
        view.configure(mode: previewOnly ? .preview : inputEnabled ? .connected : .inactive)
    }

    final class PadView: UIView {
        enum Mode { case inactive, connected, preview }

        weak var receiver: StreamReceiver?
        var feedback: ((TrackpadPadFeedback) -> Void)?
        private var state = TrackpadGestureState()
        private var touches: Set<UITouch> = []
        private var mode = Mode.inactive
        private var hasReportedInteraction = false
        private var contactGate = PointerContactGate()
        private var hold: DispatchWorkItem?
        private var resign: NSObjectProtocol?
        override init(frame: CGRect) {
            super.init(frame: frame); isMultipleTouchEnabled = true; backgroundColor = .clear
            // Same rule as the video surface: leaving the app releases a held drag.
            resign = NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.forgetContacts()
            }
        }
        required init?(coder: NSCoder) { fatalError() }
        deinit { if let resign { NotificationCenter.default.removeObserver(resign) } }
        private func emit(_ commands: [TrackpadCommand]) {
            for command in commands {
                if mode == .connected { receiver?.sendTrackpad(command) }
                guard let feedback else { continue }
                let event: TrackpadPadFeedback
                switch command {
                case .click, .secondaryClick: event = .click
                case .dragBegan: event = .dragBegan
                case .dragEnded: event = .dragEnded
                default:
                    guard !hasReportedInteraction else { continue }
                    event = .interaction
                }
                hasReportedInteraction = true
                // A layout change can release a drag during a SwiftUI update.
                DispatchQueue.main.async { feedback(event) }
            }
        }
        func configure(mode: Mode) {
            guard mode != self.mode else { return }
            releaseAll()
            self.mode = mode
        }
        private func push(_ event: UIEvent?) {
            guard mode != .inactive, !contactGate.waitingForLift else { return }
            emit(state.update(points: touches.map { $0.location(in: self) },
                              time: event?.timestamp ?? ProcessInfo.processInfo.systemUptime))
            guard let deadline = state.holdDeadline else {
                hold?.cancel()
                hold = nil
                return
            }
            guard hold == nil else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.hold = nil
                self.emit(self.state.advance(time: ProcessInfo.processInfo.systemUptime))
            }
            hold = work
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline - ProcessInfo.processInfo.systemUptime), execute: work)
        }
        private func releaseAll() {
            hold?.cancel()
            hold = nil
            contactGate.cancel(contactsAreDown: !touches.isEmpty)
            emit(state.cancel())
        }
        private func forgetContacts() {
            touches.removeAll()
            releaseAll()
            contactGate.observeLift(contactsAreDown: false)
        }
        override func touchesBegan(_ t: Set<UITouch>, with e: UIEvent?) {
            touches.formUnion(t)
            if mode == .inactive { contactGate.cancel(contactsAreDown: true) }
            push(e)
        }
        override func touchesMoved(_ t: Set<UITouch>, with e: UIEvent?) { push(e) }
        override func touchesEnded(_ t: Set<UITouch>, with e: UIEvent?) {
            touches.subtract(t)
            push(e)
            contactGate.observeLift(contactsAreDown: !touches.isEmpty)
        }
        override func touchesCancelled(_ t: Set<UITouch>, with e: UIEvent?) {
            touches.subtract(t)
            releaseAll()
            contactGate.observeLift(contactsAreDown: !touches.isEmpty)
        }
        override func willMove(toWindow newWindow: UIWindow?) { if newWindow == nil { forgetContacts() }; super.willMove(toWindow: newWindow) }
        /// A rotation or layout change mid-gesture must not leave a drag held.
        private var lastSize = CGSize.zero
        override func layoutSubviews() {
            super.layoutSubviews()
            if lastSize != .zero && lastSize != bounds.size && !touches.isEmpty { releaseAll() }
            lastSize = bounds.size
        }
    }
}
