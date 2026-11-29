import AVFoundation
import Foundation

/// One AAC-LC access unit carried by the existing authenticated stream.
struct PhoneAudioPacket {
    static let maxBytes = 8192
    let sampleRate: Int
    let channels: Int
    let bytes: Data
    let cookie: Data

    init?(sampleRate: Int, channels: Int, bytes: Data, cookie: Data) {
        guard [24000, 48000].contains(sampleRate), [1, 2].contains(channels),
              !bytes.isEmpty, bytes.count <= Self.maxBytes, cookie.count <= 256 else { return nil }
        self.sampleRate = sampleRate
        self.channels = channels
        self.bytes = bytes
        self.cookie = cookie
    }

    init?(_ object: [String: Any]) {
        guard let rate = object["rate"] as? Int, let channels = object["channels"] as? Int,
              let contents = object["aac"] as? String, contents.utf8.count <= 11000,
              let metadata = object["cookie"] as? String, metadata.utf8.count <= 344,
              let bytes = Data(base64Encoded: contents), let cookie = Data(base64Encoded: metadata) else { return nil }
        self.init(sampleRate: rate, channels: channels, bytes: bytes, cookie: cookie)
    }

    var object: [String: Any] {
        ["type": "phoneAudio", "rate": sampleRate, "channels": channels,
         "aac": bytes.base64EncodedString(), "cookie": cookie.base64EncodedString()]
    }

    static func format(sampleRate: Int, channels: Int) -> AVAudioFormat? {
        AVAudioFormat(settings: [AVFormatIDKey: kAudioFormatMPEG4AAC,
                                 AVSampleRateKey: Double(sampleRate),
                                 AVNumberOfChannelsKey: channels])
    }
}

func decodePhoneAudio(_ packet: PhoneAudioPacket, with converter: AVAudioConverter) -> AVAudioPCMBuffer? {
    let input = AVAudioCompressedBuffer(format: converter.inputFormat, packetCapacity: 1,
                                        maximumPacketSize: packet.bytes.count)
    guard let description = input.packetDescriptions else { return nil }
    packet.bytes.copyBytes(to: input.data.assumingMemoryBound(to: UInt8.self), count: packet.bytes.count)
    input.byteLength = UInt32(packet.bytes.count)
    input.packetCount = 1
    description.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0,
                                                       mDataByteSize: input.byteLength)
    guard let pcm = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: 1024) else { return nil }
    var supplied = false
    var error: NSError?
    let result = converter.convert(to: pcm, error: &error) { _, status in
        guard !supplied else { status.pointee = .noDataNow; return nil }
        supplied = true
        status.pointee = .haveData
        return input
    }
    return result == .error || pcm.frameLength == 0 ? nil : pcm
}
