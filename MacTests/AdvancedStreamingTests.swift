import AVFoundation
import XCTest

final class AdvancedStreamingTests: XCTestCase {
    func testVideoPresetsAndCustomBounds() {
        var options = PhoneStreamingOptions()
        XCTAssertNil(options.bitrateCap)
        XCTAssertNil(options.frameRateCap)
        let presets: [(PhoneStreamingOptions.Quality, Int, Int)] = [
            (.low, 5, 30), (.balanced, 15, 60), (.high, 30, 60), (.ultra, 50, 120)
        ]
        for (preset, megabits, fps) in presets {
            options.quality = preset
            XCTAssertEqual(options.bitrateCap, megabits * 1_000_000)
            XCTAssertEqual(options.frameRateCap, fps)
        }
        options.quality = .custom
        options.customMegabits = Int.max
        options.customFPS = Int.min
        XCTAssertEqual(options.bitrateCap, 50_000_000)
        XCTAssertEqual(options.frameRateCap, 15)
        options.customMegabits = 0
        XCTAssertNil(options.bitrateCap)
    }

    func testOptionsPersistAndDefaultToPrivate() throws {
        let suite = "advanced-test-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var options = PhoneStreamingOptions.load(from: defaults)
        XCTAssertFalse(options.autoClipboard)
        XCTAssertFalse(options.captureAudio)
        XCTAssertFalse(options.capturePointer)
        options.directPort = 65000
        options.captureAudio = true
        options.preferTailscale = true
        defaults.set(options.encoded, forKey: PhoneStreamingOptions.key)
        XCTAssertEqual(PhoneStreamingOptions.load(from: defaults), options)
        XCTAssertEqual(options.preferredPort, 65000)
        options.directPort = Int.max
        XCTAssertNil(options.preferredPort)
        XCTAssertNil(PhoneStreamingOptions.decode(Data(repeating: 0, count: 2049)))
    }

    func testAutomaticKeyboardCanBeDisabledWithoutLosingManualAccess() {
        var state = KeyboardPresentationState()
        let report = KeyboardFocusReport(token: "one", kind: .editable, interaction: 1, phoneIntent: true)
        state.receive(report, automaticallyPresent: false)
        XCTAssertFalse(state.visible)
        state.openManually()
        XCTAssertTrue(state.visible)
        state.dismiss()
        state.receive(report)
        XCTAssertFalse(state.visible)
        state.receive(.init(token: "two", kind: .editable, interaction: 2, phoneIntent: true))
        XCTAssertTrue(state.visible)
    }

    func testClipboardBoundsAndTypes() throws {
        let item = try XCTUnwrap(PhoneClipboardItem(kind: .text, data: Data("Test 🧪".utf8)))
        XCTAssertEqual(PhoneClipboardItem(item.object)?.data, item.data)
        XCTAssertNil(PhoneClipboardItem(kind: .png, data: item.data))
        XCTAssertNil(PhoneClipboardItem(kind: .text, data: Data([255])))
        XCTAssertNil(PhoneClipboardItem(kind: .text, data: Data(repeating: 0, count: 128 * 1024 + 1)))
        XCTAssertNotNil(PhoneClipboardItem(kind: .jpeg, data: Data([255,216,255,0])))
    }

    func testTailscaleAddressFilter() {
        XCTAssertTrue(RemoteAccessClient.isTailscaleAddress("100.64.0.1"))
        XCTAssertTrue(RemoteAccessClient.isTailscaleAddress("100.127.255.254"))
        XCTAssertTrue(RemoteAccessClient.isTailscaleAddress("fd7a:115c:a1e0::1"))
        XCTAssertFalse(RemoteAccessClient.isTailscaleAddress("100.128.0.1"))
        XCTAssertFalse(RemoteAccessClient.isTailscaleAddress("fd03::1"))
        XCTAssertFalse(RemoteAccessClient.isTailscaleAddress("192.168.1.10"))
    }

    func testDirectCandidatesKeepGlobalIPv6AndAvoidCellularPrivateRoutes() {
        func rank(_ address: String, _ interface: String, tailscaleOnly: Bool = false) -> Int? {
            RemoteAccessClient.directCandidateRank(address: address, interface: interface, tailscaleOnly: tailscaleOnly)
        }
        XCTAssertEqual(rank("2001:db8::10", "pdp_ip0"), 0)
        XCTAssertEqual(rank("192.168.1.10", "en0"), 1)
        XCTAssertEqual(rank("100.77.1.1", "utun3", tailscaleOnly: true), 0)
        XCTAssertNil(rank("100.77.1.1", "pdp_ip0"))
        XCTAssertNil(rank("169.254.1.1", "en0"))
        XCTAssertNil(rank("192.0.0.4", "en0"))
        XCTAssertNil(rank("10.0.0.4", "pdp_ip0"))
        XCTAssertNil(rank("fe80::10%en0", "en0"))
        XCTAssertNil(rank("192.168.1.10", "en0", tailscaleOnly: true))
    }

    func testAACEncodeTransportAndDecode() throws {
        for (rate, channels) in [(48000, 2), (24000, 1)] {
            var settings = PhoneStreamingOptions()
            settings.channels = channels
            settings.audioSampleRate = rate
            let pcmFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: AVAudioChannelCount(channels)))
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: 1024))
            pcm.frameLength = 1024
            let planes = try XCTUnwrap(pcm.floatChannelData)
            for channel in 0..<channels {
                for frame in 0..<1024 { planes[channel][frame] = sin(Float(frame) * 0.12) * 0.2 }
            }
            let encoder = PhoneAudioEncoder()
            let encoded = (0..<8).flatMap { _ in encoder.encode(pcm, options: settings, generation: 1) }
            let first = try XCTUnwrap(encoded.first)
            let format = try XCTUnwrap(PhoneAudioPacket.format(sampleRate: rate, channels: channels))
            let decoder = try XCTUnwrap(AVAudioConverter(from: format, to: pcmFormat))
            if !first.cookie.isEmpty { decoder.magicCookie = first.cookie }
            decoder.primeMethod = .none
            var heardTone = false
            for packet in encoded {
                let wirePacket = try XCTUnwrap(PhoneAudioPacket(packet.object))
                XCTAssertEqual(wirePacket.sampleRate, rate)
                XCTAssertEqual(wirePacket.channels, channels)
                if let decoded = decodePhoneAudio(wirePacket, with: decoder), let samples = decoded.floatChannelData {
                    heardTone = heardTone || (0..<Int(decoded.frameLength)).contains { abs(samples[0][$0]) > 0.01 }
                }
            }
            XCTAssertTrue(heardTone)
            for channel in 0..<channels {
                for frame in 0..<1024 { planes[channel][frame] = 0 }
            }
            XCTAssertTrue(encoder.encode(pcm, options: settings, generation: 1).isEmpty)
        }
    }
}
