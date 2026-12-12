import AVFAudio
import Foundation

/// Converts one source's PCM (any rate, any channel count) to interleaved Float at the recording's rate and channels,
/// with AVAudioConverter (good sample-rate conversion, keeps its filter state between calls). Not thread-safe: use it
/// from one queue. A change of input format starts a new converter.
public final class AudioResampler {
    public let outputFormat: AVAudioFormat
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?

    public init(sampleRate: Double = 48_000, channels: AVAudioChannelCount = 2) {
        outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: channels, interleaved: true)!
    }

    /// Interleaved s16le samples (an `AudioFrame`).
    public func convert(s16le data: Data, sampleRate: Int, channels: Int) -> [Float] {
        guard channels > 0, let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(sampleRate),
                                                       channels: AVAudioChannelCount(channels), interleaved: true) else { return [] }
        let frames = data.count / (2 * channels)
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return [] }
        buffer.frameLength = AVAudioFrameCount(frames)
        data.withUnsafeBytes { src in
            guard let dst = buffer.int16ChannelData?[0], let base = src.baseAddress else { return }
            memcpy(dst, base, frames * channels * 2)
        }
        return convert(buffer)
    }

    /// Any PCM buffer (the microphone's, for example).
    public func convert(_ buffer: AVAudioPCMBuffer) -> [Float] {
        guard buffer.frameLength > 0 else { return [] }
        if inputFormat != buffer.format {
            inputFormat = buffer.format
            converter = AVAudioConverter(from: buffer.format, to: outputFormat)
        }
        guard let converter else { return [] }
        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return [] }
        nonisolated(unsafe) var given = false
        nonisolated(unsafe) let input = buffer
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, outStatus in
            if given { outStatus.pointee = .noDataNow; return nil }
            given = true
            outStatus.pointee = .haveData
            return input
        }
        guard status != .error, let data = out.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: data, count: Int(out.frameLength) * Int(outputFormat.channelCount)))
    }
}
