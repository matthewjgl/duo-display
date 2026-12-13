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
        case waitingForMacWake
    }

    let name: String
    let mode: RemoteAccess.Mode
    let route: DesktopConnectionRoute?
    let progress: Progress
    let compact: Bool
    let cancel: () -> Void

    private var connectionTitle: String {
        if mode == .trackpad { return route.map { "Trackpad · \($0.title)" } ?? "Trackpad" }
        return route?.title ?? (mode == .secondDisplay ? "Second Display" : "Control Desktop")
    }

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
                        Label(connectionTitle, systemImage: route?.symbol ?? (mode == .trackpad ? "rectangle" : "display"))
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
                        case .reconnecting, .waitingForMacWake:
                            HStack(spacing: 10) {
                                ProgressView().tint(Color.accentColor).accessibilityHidden(true)
                                if case .waitingForMacWake = progress {
                                    Text("Waiting for your Mac to wake…").font(.subheadline)
                                } else {
                                    Text("Reconnecting…").font(.subheadline)
                                }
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
    let refreshScreenPreview: (String) async -> MacPreviewRefreshResult
    let localBusy: Bool
    let previewScene: String?
    let localAlerts: [String]
    let acceptsQuickConnect: Bool
    @Binding var pairingEntryMode: PairingEntryMode?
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
    @AppStorage(PhoneHomeLayout.defaultsKey) private var storedHomeLayout = ""
    @AppStorage(MacHomeWidgetState.showScreenKey) private var screenPreviewsOn = false
    @State private var screenPicture: (peer: String, picture: MacScreenPicture)?
    /// The one running refresh. A Mac or setting change drops it, so its
    /// result can no longer show.
    @State private var previewRequest: (peer: String, id: UUID)?
    @State private var previewFailure: (peer: String, failure: MacWidgetSnapshot.Failure)?
    /// The Mac whose previews the person just turned on from Home; the
    /// setting change refreshes it once.
    @State private var turnedOnPreviewsFor: String?
    @State private var showConnectionDetails = false
    @State private var pendingPairing: PairingEntry?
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
            if previewScene == "two-macs" { return [.init(id: "fixture-mac", name: name), .init(id: "fixture-mac-2", name: "Studio Mac mini")] }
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

    /// Each layout draws the same snapshot and calls the same actions, so
    /// switching changes only the presentation.
    @ViewBuilder private var home: some View {
        switch PhoneHomeLayout(stored: storedHomeLayout) {
        case .studio:
            PhoneHomeStudio(snapshot: snapshot, preview: screenPreview, logo: Image("AppLogo"), canConnect: canConnect,
                            actions: actions) { homeFooter }
        case .classic:
            PhoneHomeDashboard(snapshot: snapshot, logo: Image("AppLogo"), canConnect: canConnect, actions: actions) { homeFooter }
        }
    }

    @ViewBuilder private var homeFooter: some View {
        statusCard
        if let status = client.pairingStatus {
            PhoneHomeCard {
                Label(status, systemImage: "qrcode.viewfinder").font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        footer
    }

    var body: some View {
        home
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
        .onAppear {
            updateWidget()
            loadScreenPicture()
        }
        .onChange(of: selectedMac) { _ in
            dropPreviewRequest()
            turnedOnPreviewsFor = nil
            updateWidget()
            loadScreenPicture()
        }
        .onChange(of: screenPreviewsOn, perform: screenPreviewsChanged)
        .onReceive(NotificationCenter.default.publisher(for: .macScreenPreviewChanged)) { _ in loadScreenPicture() }
        .onChange(of: client.widgetChecks) { _ in updateWidget() }
        .onChange(of: client.remoteMacIDs) { _ in updateWidget() }
        .onOpenURL(perform: connectFromWidget)
        .task(id: readyShortcutRequest) {
            guard let request = readyShortcutRequest, quickConnectRequests.take(request), canConnect else { return }
            guard let mac = selectedMac else {
                shortcutNeedsPairing = true
                return
            }
            connectBest(to: mac)
        }
        .alert("Pair a Mac to use Quick Connect", isPresented: $shortcutNeedsPairing) {
            Button("Add Mac") { pairingEntryMode = .scan }
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: scenePhase) { phase in
            if phase != .active { phoneLink = nil }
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
        .sheet(item: $pairingEntryMode, onDismiss: startPendingPairing) { mode in
            PairingEntrySheet(mode: mode) { entry in
                pendingPairing = entry
                pairingEntryMode = nil
            }
        }
        .sheet(isPresented: $choosingMac) {
            PhoneMacPicker(macs: macs, selectedID: selectedMac?.id, enabled: canConnect) { id in
                selectedMacID = id
                client.clearFailure()
                choosingMac = false
            }
            .modifier(DesktopRouteSheetSizing())
        }
        .sheet(isPresented: $showConnectionDetails) {
            if let mac = selectedMac {
                PhoneConnectionDetailsSheet(snapshot: snapshot, routes: routes(for: mac),
                                            macs: macs, selectedID: mac.id, canConnect: canConnect,
                                            connect: { route in
                                                showConnectionDetails = false
                                                connectDesktop(route, to: mac)
                                            },
                                            select: { id in
                                                selectedMacID = id
                                                client.clearFailure()
                                            })
                .task {
                    guard previewScene == nil else { return }
                    while !Task.isCancelled {
                        if scenePhase == .active { client.refreshAvailability() }
                        do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
                    }
                }
            }
        }
        .sheet(isPresented: $showAlerts) {
            PhoneAlertsSheet(alerts: snapshot.alerts).modifier(DesktopRouteSheetSizing())
        }
        #if DEBUG
        .fullScreenCover(isPresented: $previewTrackpad) {
            if let mac = selectedMac {
                TrackpadWorkspace(name: mac.name, receiver: receiver, inputEnabled: false, previewOnly: true,
                                  route: previewScene == "remote" ? .awayFromHome : .wifi) {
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
                         addMac: { pairingEntryMode = .scan },
                         enterPairingCode: { pairingEntryMode = .code },
                         openSettings: openSettings,
                         selectMac: { choosingMac = true },
                         quickConnect: connectFromDashboard,
                         openTrackpad: openTrackpad,
                         perform: perform,
                         openRoutes: { routeMac = selectedMac },
                         openSupport: openSupport,
                         refreshPreview: refreshPreview,
                         turnOnPreviews: turnOnPreviews,
                         openDetails: { if selectedMac != nil { showConnectionDetails = true } })
    }

    // MARK: Screen preview

    /// Off shows no picture, refresh or failure, whatever is still loaded.
    private var screenPreview: PhoneHomeScreenPreview {
        guard screenPreviewsOn, let peer = selectedMac?.id else { return PhoneHomeScreenPreview(previewsOn: screenPreviewsOn) }
        return PhoneHomeScreenPreview(picture: screenPicture.flatMap { $0.peer == peer ? $0.picture : nil },
                                      refreshing: previewRequest?.peer == peer,
                                      failure: previewFailure.flatMap { $0.peer == peer ? $0.failure : nil },
                                      previewsOn: true)
    }

    private func dropPreviewRequest() {
        previewRequest = nil
        previewFailure = nil
    }

    /// The person confirmed in Studio. Saving the setting starts the refresh
    /// in `screenPreviewsChanged`, after older results are dropped.
    private func turnOnPreviews() {
        guard !screenPreviewsOn, let peer = selectedMac?.id else { return }
        turnedOnPreviewsFor = peer
        screenPreviewsOn = true
    }

    /// Home or Settings changed the setting. Nothing from before the change
    /// may show, and the widgets follow it at once.
    private func screenPreviewsChanged(_ on: Bool) {
        dropPreviewRequest()
        MacWidgetStore.shared.setScreenPreviews(on)
        loadScreenPicture()
        let requested = turnedOnPreviewsFor
        turnedOnPreviewsFor = nil
        if on, let requested, requested == selectedMac?.id { refreshPreview() }
    }

    /// Reads the stored picture, and only the selected Mac's.
    private func loadScreenPicture() {
        guard let peer = selectedMac?.id, let picture = MacWidgetStore.shared.picture(for: peer) else {
            screenPicture = nil
            return
        }
        screenPicture = (peer, picture)
    }

    /// One request at a time. The picture and its time change only when the
    /// request succeeds for the Mac that is still selected.
    private func refreshPreview() {
        guard screenPreviewsOn, let peer = selectedMac?.id, previewRequest == nil else { return }
        let id = UUID()
        previewRequest = (peer, id)
        Task { @MainActor in
            let result = await requestScreenPreview(for: peer)
            guard previewRequest?.id == id else { return }
            previewRequest = nil
            switch result {
            case .updated, .current: previewFailure = nil
            case .busy, .cancelled: break
            case .failed(let failure): previewFailure = (peer, failure)
            }
            loadScreenPicture()
        }
    }

    private func requestScreenPreview(for peer: String) async -> MacPreviewRefreshResult {
        #if DEBUG
        if let previewScene {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard MacWidgetStore.shared.screenPreviewsOn else {
                return .failed(.init("Turn on Show Mac screen previews in SideExtend Settings.", kind: .previewsOff))
            }
            if previewScene == "preview-fail" {
                return .failed(.init("Keep SideExtend open on your Mac and connect both devices to the same local network.",
                                     kind: .unreachable))
            }
            if previewScene == "preview-mac-off" {
                return .failed(.init("On your Mac, turn on Remote Control and Allow widget snapshots in SideExtend."))
            }
            MacWidgetStore.shared.writeFixture(macID: peer, name: selectedMac?.name ?? "", picture: true)
            return .updated
        }
        #endif
        return await refreshScreenPreview(peer)
    }

    private func startPendingPairing() {
        guard let entry = pendingPairing else { return }
        pendingPairing = nil
        guard previewScene == nil else { return }
        switch entry {
        case .local(let invite):
            let local = LocalPairingInvite.hosts(fromCandidates: RemoteAccessClient.localCandidates(port: 0, scope: .nearbyPairing))
            PairingDiscovery.shared.pair(invite: invite, name: PhoneName.current().name, localAddresses: local) { [receiver] peer, contactedHost in
                var hosts = invite.hosts
                if let contactedHost {
                    hosts.removeAll { $0 == contactedHost }
                    hosts.insert(contactedHost, at: 0)
                }
                TrustedConnections.shared.rememberDirectHosts(hosts, for: peer)
                _ = TrustedConnections.shared.connectAfterPairing(peer, receiver: receiver)
            }
        case .remote(let text):
            client.pair(scanned: text, deviceName: deviceName.isEmpty ? UIDevice.current.name : deviceName)
        }
    }

    /// Each desktop tile tries exactly its own route, ready or not, as the
    /// chooser rows do. Second Display keeps its automatic routing.
    private func perform(_ action: PhoneHomeSnapshot.Action) {
        guard let mac = selectedMac else { return }
        if let route = action.desktopRoute {
            connectDesktop(route, to: mac)
            return
        }
        guard canConnect, receiver.requestSessionAccess(), previewScene == nil else { return }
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
        for status in routes where !status.available {
            if let action = PhoneHomeSnapshot.Action.allCases.first(where: { $0.desktopRoute == status.route }) {
                home.unavailable[action] = status.summary
            }
        }
        // Second Display and Trackpad use the verified nearby Mac or its relay, never USB.
        let wireless = routes.filter { $0.route != .usb }
        if wireless.contains(where: \.available) {
            home.ready.insert(.secondDisplay)
        } else {
            let reason = wireless.contains(where: \.checking) ? "Checking…" : "Mac not reachable"
            home.unavailable[.secondDisplay] = reason
            home.trackpadUnavailable = reason
        }
        if let session = activeSession {
            home.session = session
        } else if quickConnect != nil {
            home.session = .connecting(nil)
        }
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

    /// The selected Mac's session, if it has one.
    private var activeSession: PhoneHomeSnapshot.Session? {
        #if DEBUG
        if previewScene == "connected" { return .connected(.wifi) }
        if previewScene == "connecting" { return .connecting(.wifi) }
        #endif
        guard let mac = selectedMac, client.activeMacID == mac.id else { return nil }
        switch displayedPhase {
        case .connecting, .reconnecting: return .connecting(client.activeRoute)
        case .connected: return .connected(client.activeRoute)
        case .idle, .macLocked, .failed: return nil
        }
    }

    private var alerts: [String] {
        var items = localAlerts
        if case .failed(let message, _) = displayedPhase { items.append(message) }
        if let failure = trusted.discoveryFailure { items.append(failure) }
        if let status = client.pairingStatus { items.append(status) }
        var seen = Set<String>()
        return items.filter { seen.insert($0).inserted }
    }

    private var displayedPhase: RemoteAccessClient.Phase {
        #if DEBUG
        if previewScene == "wifi-no-video" {
            return .failed("The Mac accepted the connection, but the desktop stream didn’t start. Try again.",
                           wifiCode: .streamDidNotStart)
        }
        #endif
        return client.phase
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
        switch displayedPhase {
        case .connecting(let name, let stage):
            if client.waitingForMacWake {
                progress("Waiting for \(name) to wake…") { client.cancel() }
            } else if client.isRecoveringConnection {
                progress("Reconnecting to \(name)…") { client.cancel() }
            } else {
                progress("\(name): \(stage.rawValue)") { client.cancel() }
            }
        case .reconnecting(let name):
            progress(client.waitingForMacWake ? "Waiting for \(name) to wake…" : "Reconnecting to \(name)…") { client.cancel() }
        case .macLocked(let state):
            progress("Unlock on \(state.name) to resume…") { client.cancel() }
        case .connected(let name):
            PhoneHomeCard {
                if let route = client.activeRoute {
                    Label("Connected to \(name) · \(route.title)", systemImage: route.symbol).font(.subheadline)
                } else {
                    Label("Connected to \(name)", systemImage: "display").font(.subheadline)
                }
            }
        case .failed(let message, let wifiCode):
            PhoneHomeCard {
                VStack(alignment: .leading, spacing: 6) {
                    Label(message, systemImage: "exclamationmark.triangle.fill").font(.subheadline)
                        .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    if let wifiCode {
                        Text("Support code: \(wifiCode.rawValue)")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    if let mac = selectedMac, mac.id == client.failedWiFiMacID, client.availability[mac.id] == .online {
                        Button {
                            connectDesktop(.awayFromHome, to: mac)
                        } label: {
                            Label("Connect with Away from Home", systemImage: DesktopConnectionRoute.awayFromHome.symbol)
                                .frame(minHeight: 44)
                        }
                        .disabled(!canConnect)
                    }
                }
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
        guard receiver.requestSessionAccess() else { routeMac = nil; return }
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
        guard canConnect, let mac = selectedMac, receiver.requestSessionAccess() else { return }
        #if DEBUG
        if previewScene != nil { previewTrackpad = true; return }
        #endif
        client.connectTrackpad(macID: mac.id, name: mac.name, receiver: receiver)
    }

    private func updateWidget() {
        #if DEBUG
        if previewScene == "previews-off" {
            MacWidgetStore.shared.writePreviewsOffFixture(macID: selectedMac?.id, name: selectedMac?.name ?? "")
            return
        }
        if let previewScene {
            // Only the first fixture Mac starts with a picture, so switching
            // Macs shows that pictures never follow the selection.
            MacWidgetStore.shared.writeFixture(macID: selectedMac?.id, name: selectedMac?.name ?? "",
                                               picture: selectedMac?.id == "fixture-mac" && previewScene != "preview-missing")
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
        case .connectBest: connectBest(to: mac)
        }
    }

    private func cancelQuickConnect() {
        quickConnect?.task.cancel()
        quickConnect = nil
    }

    private func connectFromDashboard() {
        guard canConnect, let mac = selectedMac else { return }
        connectBest(to: mac)
    }

    /// Cable proof arrives only with the app in front. Allow time for it
    /// before starting the first connection attempt.
    private func connectBest(to mac: TrustedPeerRegistry.Record) {
        guard receiver.requestSessionAccess() else { return }
        #if DEBUG
        if previewScene != nil {
            let decision = MacHomeWidgetState.connectBest(
                elapsed: 0, cableVerified: choice(.usb, mac: mac).available, mayHaveCable: false,
                cellularOnly: !choice(.wifi, mac: mac).available,
                relayConfigured: choice(.awayFromHome, mac: mac).available)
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
        func decide(checkCable: Bool = true) -> MacHomeWidgetState.ConnectDecision {
            MacHomeWidgetState.connectBest(
                elapsed: ProcessInfo.processInfo.systemUptime - start,
                cableVerified: checkCable && client.cableAvailability(for: mac.id) == .local,
                mayHaveCable: checkCable && mayHaveCable,
                cellularOnly: phoneLink == .cellular && client.localAvailability[mac.id] != .local,
                relayConfigured: client.server(for: mac.id) != nil)
        }
        func connect(_ route: DesktopConnectionRoute) {
            guard canConnect, selectedMac?.id == mac.id else { return }
            routeMac = nil
            client.connectQuickly(macID: mac.id, name: mac.name, receiver: receiver, startingWith: route,
                                  tryWiFiAfterUSB: decide(checkCable: false) != .route(.awayFromHome))
        }
        if case .route(let route) = decide() { return connect(route) }
        let task = Task { @MainActor in
            while true {
                do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
                guard case .route(let route) = decide() else { continue }
                quickConnect = nil
                connect(route)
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
                state = client.localAvailability[mac.id] ?? (trusted.hasLocalEndpoint(for: mac.id) ? .checking : nil)
            }
            if let failure = trusted.discoveryFailure {
                missing = .unavailable(summary: "Discovery unavailable", detail: failure)
            } else {
                missing = .unavailable(summary: "Mac not found", detail: "Tap to search again. Keep SideExtend open on the Mac and allow Local Network access on both devices.")
            }
        case .awayFromHome:
            state = if let previewScene { previewScene == "offline" ? nil : .online } else { client.availability[mac.id] }
            missing = client.remoteMacIDs.contains(mac.id) ? .checking :
                .unavailable(summary: "Not set up", detail: "Configure a relay URL in SideExtend → Remote Control on your Mac, then pair with its QR code.")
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

/// Studio's Connection Details: what is known about the selected Mac's
/// connection, each route to connect with, and the other paired Macs.
private struct PhoneConnectionDetailsSheet: View {
    let snapshot: PhoneHomeSnapshot
    let routes: [DesktopRouteStatus]
    let macs: [TrustedPeerRegistry.Record]
    let selectedID: String
    let canConnect: Bool
    let connect: (DesktopConnectionRoute) -> Void
    let select: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    private var transport: String {
        switch snapshot.session {
        case .connected(let route?): return "\(route.studioTitle) (connected)"
        case .connecting(let route?): return "\(route.studioTitle) (connecting)"
        case .connected(nil): return "Connected"
        case .connecting(nil): return "Connecting…"
        case nil: return snapshot.bestAvailableRoute.map { "\($0.studioTitle) available" } ?? "No route available"
        }
    }

    var body: some View {
        AdaptiveNavigation {
            List {
                if let mac = snapshot.mac {
                    Section {
                        LabeledRow("Status", value: PhoneHomeStudioStatus(snapshot).text)
                        LabeledRow("Transport", value: transport)
                        LabeledRow("Latency", value: PhoneHomeStudioStatus.latency(snapshot) ?? "Not measured")
                        LabeledRow("Throughput", value: snapshot.throughputMbps.map(Self.throughput) ?? "Not measured yet")
                        LabeledRow("USB", value: snapshot.usbVerified ? "Verified" : "Not verified")
                        if let battery = mac.battery {
                            LabeledRow("Mac battery", value: "\(battery.percent)%\(battery.charging ? ", charging" : "")")
                        }
                        if let link = mac.link { LabeledRow("Network", value: link.label) }
                    } header: {
                        Text(mac.name).textCase(nil)
                    } footer: {
                        Text("Latency is one authenticated round trip to the Mac. Throughput is from your latest session.")
                    }
                }
                Section("Connect using") {
                    ForEach(routes) { option in
                        DesktopRouteRow(status: option, showsDetails: true, enabled: canConnect) { connect(option.route) }
                            .accessibilityIdentifier("desktop-route-\(option.route.rawValue)")
                    }
                }
                if macs.count > 1 {
                    Section("Paired Macs") {
                        ForEach(macs) { mac in
                            Button { select(mac.id) } label: {
                                HStack(spacing: 12) {
                                    Text(mac.name).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                                    Spacer(minLength: 0)
                                    if mac.id == selectedID {
                                        Image(systemName: "checkmark").foregroundStyle(Color.accentColor).accessibilityHidden(true)
                                    }
                                }
                                .frame(minHeight: 44)
                            }
                            .disabled(!canConnect)
                            .accessibilityAddTraits(mac.id == selectedID ? .isSelected : [])
                            .accessibilityIdentifier("details-mac-\(mac.id)")
                        }
                    }
                }
            }
            .navigationTitle("Connection Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .preferredColorScheme(.dark)
    }

    static func throughput(_ mbps: Double) -> String {
        mbps < 10 ? String(format: "%.1f Mbps", mbps) : "\(Int(mbps.rounded())) Mbps"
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

// MARK: - Pairing entry

enum PairingEntryMode: Hashable, Identifiable {
    case scan, code
    var id: Self { self }
}

private enum PairingEntry {
    case local(LocalPairingInvite)
    case remote(String)

    init(scanned text: String) {
        if let invite = LocalPairingInvite(text) { self = .local(invite) }
        else { self = .remote(text) }
    }
}

private struct PairingEntrySheet: View {
    let onEntry: (PairingEntry) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var mode: PairingEntryMode
    @State private var pasted = ""
    @State private var manualCode = ""
    @State private var invalidCode = false
    @State private var cameraState: String?
    @State private var cameraAuthorization = AVCaptureDevice.authorizationStatus(for: .video)

    init(mode: PairingEntryMode, onEntry: @escaping (PairingEntry) -> Void) {
        _mode = State(initialValue: mode)
        self.onEntry = onEntry
    }

    private var cameraMessage: String? {
        switch cameraAuthorization {
        case .denied: return "Camera access is off. You can paste a pairing link."
        case .restricted: return "The camera is unavailable. Paste the pairing link to continue."
        default: return cameraState
        }
    }

    var body: some View {
        AdaptiveNavigation {
            ScrollView {
                VStack(spacing: 18) {
                    Picker("Pairing method", selection: $mode) {
                        Text("Scan QR").tag(PairingEntryMode.scan)
                        Text("Enter code").tag(PairingEntryMode.code)
                    }.pickerStyle(.segmented)
                    switch mode {
                    case .scan: scanner
                    case .code: codeEntry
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

    private var codeEntry: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("On the same Wi-Fi, open SideExtend → Devices → Pairing code on your Mac.")
                .foregroundStyle(.secondary)
            TextField("Pairing code", text: $manualCode)
                .textFieldStyle(.roundedBorder)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .submitLabel(.go)
                .onSubmit(submitManualCode)
                .onChange(of: manualCode) { _ in invalidCode = false }
                .accessibilityIdentifier("manual-pairing-code-field")
            if invalidCode {
                Label("Check the code on your Mac and enter it again.", systemImage: "exclamationmark.circle")
                    .font(.footnote).foregroundStyle(.orange)
            }
            Button(action: submitManualCode) {
                Text("Pair").frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .disabled(manualCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func submitManualCode() {
        guard let invite = LocalPairingInvite(manualCode: manualCode) else { invalidCode = true; return }
        onEntry(.local(invite))
    }

    private var scanner: some View {
        VStack(spacing: 18) {
            if let cameraMessage {
                Label(cameraMessage, systemImage: "camera")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ZStack {
                    Color.black.accessibilityHidden(true)
                    QRCameraView(onCode: { onEntry(PairingEntry(scanned: $0)) }, onState: {
                        cameraState = $0
                        cameraAuthorization = AVCaptureDevice.authorizationStatus(for: .video)
                    })
                    .accessibilityHidden(true)
                    RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.7), lineWidth: 2)
                        .padding(36).allowsHitTesting(false).accessibilityHidden(true)
                }
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: 350)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            HStack {
                TextField("Paste pairing link", text: $pasted)
                    .textFieldStyle(.roundedBorder).textInputAutocapitalization(.never).autocorrectionDisabled()
                Button { onEntry(PairingEntry(scanned: pasted)) } label: {
                    Text("Pair").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .disabled(pasted.isEmpty)
            }
            if cameraAuthorization == .denied {
                Button {
                    if let settings = URL(string: UIApplication.openSettingsURLString) { openURL(settings) }
                } label: {
                    Text("Open Settings").frame(minHeight: 44).contentShape(Rectangle())
                }
            }
            Text("For Wi-Fi, open Devices → Pairing code on your Mac. For Away from Home, open Remote Control. Approve the matching verification code on both devices.")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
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
    var route: DesktopConnectionRoute? = nil
    let disconnect: () -> Void

    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sideextend.trackpad.hasUsedGestures") private var hasUsedGestures = false

    var body: some View {
        GeometryReader { geometry in
            let landscape = geometry.size.width > geometry.size.height
            let rail = landscape && !textSize.isAccessibilitySize
            TrackpadPad(receiver: receiver, inputEnabled: inputEnabled, previewOnly: previewOnly) {
                if !hasUsedGestures { hasUsedGestures = true }
            }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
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
            if let route {
                Label(route.title, systemImage: route.symbol)
                    .font(.caption)
                    .foregroundStyle(Color.white.opacity(0.72))
            }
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
}

/// The trackpad surface in its satin finish, with the rim's click flash and
/// drag highlight. Shared by the standalone Trackpad and the Control Deck.
struct TrackpadPad: View {
    let receiver: StreamReceiver
    let inputEnabled: Bool
    var previewOnly = false
    var cornerRadius: CGFloat = 24
    var classicFinish: ClassicMacFinish?
    /// The first recognized gesture, and every one after it.
    var onGesture: () -> Void = {}

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var rim = Rim.idle

    private enum Rim: Equatable {
        case idle, click(UUID), dragging
    }

    var body: some View {
        DeskTrackpadSurface(receiver: receiver, inputEnabled: inputEnabled,
                            previewOnly: previewOnly, feedback: respond)
            .background {
                TrackpadFinish(cornerRadius: cornerRadius, classicFinish: classicFinish, feedback: feedbackColor)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .task(id: rim) {
                guard case .click(let token) = rim else { return }
                try? await Task.sleep(nanoseconds: 130_000_000)
                guard !Task.isCancelled, rim == .click(token) else { return }
                settleRim()
            }
    }

    private func respond(to feedback: TrackpadPadFeedback) {
        onGesture()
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

    private var feedbackColor: Color {
        switch rim {
        case .idle: return .clear
        case .click: return PhoneDashboardColor.cyan.opacity(0.62)
        case .dragging: return PhoneDashboardColor.cyan.opacity(0.86)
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
            // A captured mouse already clicks on the Mac (HardwareInputBridge).
            let t = HardwareInputBridge.shared.capturesMouse ? t.filter { $0.type != .indirectPointer } : t
            guard !t.isEmpty else { return }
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
