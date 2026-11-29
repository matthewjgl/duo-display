import AVFoundation
import CoreMedia

/// Owned by the sender's sample queue. A capture restart gets a new encoder.
final class PhoneAudioEncoder {
    private var generation: UInt64?
    private var converter: AVAudioConverter?
    private var inSilence = false

    func encode(_ sample: CMSampleBuffer, options: PhoneStreamingOptions, generation: UInt64) -> [PhoneAudioPacket] {
        guard let description = CMSampleBufferGetFormatDescription(sample),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              let format = AVAudioFormat(streamDescription: asbd),
              (1...4096).contains(CMSampleBufferGetNumSamples(sample)),
              Int(format.sampleRate) == options.safeAudioSampleRate,
              Int(format.channelCount) == options.safeChannels,
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(CMSampleBufferGetNumSamples(sample))) else { return [] }
        pcm.frameLength = pcm.frameCapacity
        do {
            try sample.copyPCMData(fromRange: 0..<Int(pcm.frameLength), into: pcm.mutableAudioBufferList)
        } catch { return [] }
        return encode(pcm, options: options, generation: generation)
    }

    func encode(_ pcm: AVAudioPCMBuffer, options: PhoneStreamingOptions, generation: UInt64) -> [PhoneAudioPacket] {
        let rate = Int(pcm.format.sampleRate), channels = Int(pcm.format.channelCount)
        if self.generation != generation {
            converter = nil
            inSilence = false
            self.generation = generation
            if let output = PhoneAudioPacket.format(sampleRate: rate, channels: channels) {
                converter = AVAudioConverter(from: pcm.format, to: output)
                if let converter {
                    let supported = converter.applicableEncodeBitRates?.map(\.intValue).sorted() ?? []
                    if let bitrate = supported.last(where: { $0 <= options.safeAudioBitrate }) ?? supported.first {
                        converter.bitRate = bitrate
                    }
                    converter.primeMethod = .none
                }
            }
        }
        guard let converter, converter.inputFormat == pcm.format, converter.maximumOutputPacketSize > 0 else { return [] }
        if options.suppressSilence, let planes = pcm.floatChannelData, !pcm.format.isInterleaved {
            let count = Int(pcm.frameLength)
            let silent = (0..<channels).allSatisfy { plane in
                (0..<count).allSatisfy { abs(planes[plane][$0]) < 0.0001 }
            }
            if silent {
                if !inSilence { converter.reset() }
                inSilence = true
                return []
            }
            inSilence = false
        }
        let output = AVAudioCompressedBuffer(format: converter.outputFormat, packetCapacity: 4,
                                             maximumPacketSize: converter.maximumOutputPacketSize)
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            guard !supplied else { inputStatus.pointee = .noDataNow; return nil }
            supplied = true
            inputStatus.pointee = .haveData
            return pcm
        }
        guard status != .error, output.packetCount > 0, let descriptions = output.packetDescriptions else { return [] }
        let cookie = converter.magicCookie ?? Data()
        return (0..<Int(output.packetCount)).compactMap { index in
            let description = descriptions[index]
            let size = Int(description.mDataByteSize)
            let start = Int(description.mStartOffset)
            guard start >= 0, size <= PhoneAudioPacket.maxBytes, start + size <= Int(output.byteLength) else { return nil }
            return PhoneAudioPacket(sampleRate: rate, channels: channels,
                                    bytes: Data(bytes: output.data.advanced(by: start), count: size), cookie: cookie)
        }
    }
}
