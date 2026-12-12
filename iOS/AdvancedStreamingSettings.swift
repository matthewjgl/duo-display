import SwiftUI
import UIKit

struct AdvancedStreamingSettings: View {
    @ObservedObject var receiver: StreamReceiver
    @AppStorage(PhoneStreamingOptions.key) private var stored = PhoneStreamingOptions().encoded
    let statsMode: Binding<Int>
    let statsDescription: String

    private var options: PhoneStreamingOptions { PhoneStreamingOptions.decode(stored) ?? .init() }

    var body: some View {
        Form {
            Section {
                Picker("Quality", selection: setting(\.quality)) {
                    ForEach(PhoneStreamingOptions.Quality.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                if options.quality == .custom {
                    slider("Video bitrate", value: setting(\.customMegabits), range: 0...50, unit: "Mbps", zero: "Auto")
                    slider("Max frame rate", value: setting(\.customFPS), range: 15...120, unit: "fps", step: 5)
                }
                Picker("On a busy network", selection: setting(\.congestion)) {
                    ForEach(PhoneStreamingOptions.Congestion.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            } header: { Label("Video", systemImage: "film") } footer: {
                Text("Quality sets upper limits for the next session. Actual quality depends on the Mac, display and codec. The busy-network setting applies to local Wi-Fi.")
            }

            Section {
                TextField("Direct port (Auto)", text: Binding(get: {
                    options.directPort == 0 ? "" : String(options.directPort)
                }, set: { text in
                    let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    setting(\.directPort).wrappedValue = min(65535, max(0, Int(normalized) ?? 0))
                }))
                .keyboardType(.numberPad)
                .accessibilityLabel("Direct connection port")
                Toggle("Prefer Tailscale", isOn: setting(\.preferTailscale))
                if let path = receiver.remoteConnectionPath {
                    HStack {
                        Label(path == .usb ? "USB connection" : path == .direct ? "Direct connection" : "Relayed connection",
                              systemImage: path == .usb ? "cable.connector" : path == .direct ? "link" : "arrow.triangle.branch")
                        if (0..<60_000).contains(receiver.perf.rttMs), receiver.perf.rttMs > 0 {
                            Spacer()
                            Text("\(Int(receiver.perf.rttMs.rounded())) ms round trip").foregroundStyle(.secondary)
                        }
                    }
                }
            } header: { Label("Network", systemImage: "network") } footer: {
                Text("Use Auto for cellular. A fixed port (1024–65535) is for networks that can reach this iPhone directly. Prefer Tailscale favors an existing VPN route when available.")
            }

            Section {
                TailscaleSetupOptions()
            } header: {
                Label("Tailscale for Away from Home", systemImage: "lock.shield")
            }

            Section {
                Toggle("Reconnect remote sessions", isOn: setting(\.autoReconnect))
                Toggle("Show keyboard automatically", isOn: setting(\.autoKeyboard))
                Toggle("Sync clipboard automatically", isOn: setting(\.autoClipboard))
                if options.autoClipboard {
                    Text("Both devices must enable sharing. iOS may ask to allow pasting from other apps.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        Link("Open SideExtend Settings", destination: url)
                    }
                }
            } header: { Label("Session", systemImage: "arrow.clockwise") }

            Section {
                Toggle("Play sound on this device", isOn: setting(\.playAudio))
                    .onChange(of: options.playAudio) { receiver.setPhoneAudioPlayback($0) }
                Picker("Channels", selection: setting(\.channels)) { Text("Mono").tag(1); Text("Stereo").tag(2) }
                slider("Target audio bitrate", value: setting(\.audioKilobits), range: 32...192, unit: "kbps", step: 16)
                Picker("Sample rate", selection: setting(\.audioSampleRate)) { Text("24 kHz").tag(24000); Text("48 kHz").tag(48000) }
                slider("Audio delay", value: setting(\.audioDelayMS), range: 0...150, unit: "ms", step: 10)
                Toggle("Save data during silence", isOn: setting(\.suppressSilence))
            } header: { Label("Audio", systemImage: "speaker.wave.2") } footer: {
                Text("Playback changes immediately. Audio format settings apply when you reconnect. The Mac uses a bitrate supported by the chosen format. Enable Stream Mac audio below to receive sound.")
            }

            Section {
                Toggle("Show Mac pointer in video", isOn: setting(\.capturePointer))
                Toggle("Stream Mac audio", isOn: setting(\.captureAudio))
                if receiver.macAudioUnavailable {
                    Text("The Mac couldn’t start audio capture. Check its Screen & System Audio Recording permissions.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } header: { Label("Screen capture", systemImage: "rectangle.dashed") } footer: {
                Text("These choices apply to the next connection with a compatible Mac. Turn off the Mac pointer in video for SideExtend’s responsive pointer on iPhone.")
            }

            Section("On-screen stats") {
                Picker("Stats", selection: statsMode) {
                    Text("Off").tag(0); Text("Compact").tag(1); Text("Detailed").tag(2)
                }
                Text(statsDescription).font(.footnote).foregroundStyle(.secondary)
                NavigationLink("Video renderer") { DuoRenderingSettings() }
            }
        }
        .navigationTitle("Advanced settings")
    }

    private func setting<Value>(_ key: WritableKeyPath<PhoneStreamingOptions, Value>) -> Binding<Value> {
        Binding(get: { options[keyPath: key] }, set: { value in
            var updated = options
            updated[keyPath: key] = value
            stored = updated.encoded
        })
    }

    private func slider(_ title: String, value: Binding<Int>, range: ClosedRange<Int>, unit: String,
                        step: Int = 1, zero: String? = nil) -> some View {
        let label = value.wrappedValue == 0 ? zero : nil
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                Spacer()
                Text(label ?? "\(value.wrappedValue) \(unit)").monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: { Double(value.wrappedValue) }, set: { value.wrappedValue = Int($0) }),
                   in: Double(range.lowerBound)...Double(range.upperBound), step: Double(step))
                .accessibilityLabel(title)
                .accessibilityValue(label ?? "\(value.wrappedValue) \(unit)")
        }
    }
}

struct TailscaleSetupOptions: View {
    @AppStorage(RemoteAccess.requireTailscaleKey) private var requireTailscale = false

    private static let appStore = URL(string: "https://apps.apple.com/app/tailscale/id1470499037")!

    var body: some View {
        Text("To use Tailscale’s post-quantum protection, install version \(RemoteAccess.tailscalePostQuantumMinimumVersion) or later on both devices. On your Mac, open Remote Control in SideExtend for the installer or update instructions.")
            .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        Link(destination: Self.appStore) {
            Label("Get or Update Tailscale", systemImage: "arrow.up.right.square")
                .frame(minHeight: 44, alignment: .leading)
        }
        Text("Sign in to the same Tailscale network on both devices and approve the VPN prompts. Set up a SideExtend relay on your Mac, then pair for Away from Home.")
            .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        Toggle("Require Tailscale for Away from Home", isOn: $requireTailscale)
        Text("When required, the stream uses Tailscale. The configured relay still handles encrypted pairing and connection setup. SideExtend can’t verify installed versions or the handshake.")
            .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
