import Foundation

// Device sound, played live on the Mac and in recordings (docs/protocol.md, Device sound). Optional on both sides:
// - a device app that can send its sound lists `MirrorProtocol.featureDeviceAudio` in `Hello.features`;
// - the Mac sends `audioCommand` only to such a connection (older apps close the connection on unknown types),
//   while the screen is shared and sound is on for the device (or a recording wants it);
// - the device answers with `audioStatus` and, while on, sends `audioFrame` on the screen channel.
// Older Macs never send `audioCommand`, so a newer device never sends sound to them.

extension MirrorProtocol {
    /// `Hello` feature: this connection can send the device's sound as `audioFrame` when the Mac asks with `audioCommand`.
    public static let featureDeviceAudio = "deviceAudio"
}

/// Mac → device, JSON: start or stop sending the device's sound.
public struct AudioCommand: Codable, Sendable, Equatable {
    public var on: Bool
    public init(on: Bool) { self.on = on }
}

/// Device → Mac, JSON: the answer to `audioCommand`, and any later change (the capture stopped, for example).
public struct AudioStatus: Codable, Sendable, Equatable {
    public var on: Bool
    /// Why sound is off although it was asked for, in plain words for the Mac to show.
    public var error: String?
    /// The reason as a code, for the Mac to act on: `reasonPermission` (Android: the app may not capture sound until
    /// the person allows it on the phone). Nil from older devices and for other problems.
    public var reason: String?
    public init(on: Bool, error: String? = nil, reason: String? = nil) { self.on = on; self.error = error; self.reason = reason }

    public static let reasonPermission = "permission"
}

/// Sample layout of an `AudioFrame`.
public enum AudioSampleFormat: UInt8, Sendable, Equatable {
    /// Signed 16-bit little-endian integers, channels interleaved.
    case s16le = 0
}

/// Device → Mac, binary, on the screen channel: a run of PCM samples of the device's sound.
///
/// Layout: u64 time of the first sample (µs, the device's monotonic clock, the same clock as `VideoFrame`), u32 sample
/// rate, u8 channel count, u8 sample format (`AudioSampleFormat`), then the samples.
public struct AudioFrame: Sendable, Equatable {
    public var ptsMicroseconds: UInt64
    public var sampleRate: Int
    public var channels: Int
    public var format: AudioSampleFormat
    public var samples: Data

    public init(ptsMicroseconds: UInt64, sampleRate: Int, channels: Int, format: AudioSampleFormat = .s16le, samples: Data) {
        self.ptsMicroseconds = ptsMicroseconds
        self.sampleRate = sampleRate
        self.channels = channels
        self.format = format
        self.samples = samples
    }

    /// Number of sample frames (one sample per channel).
    public var frameCount: Int { channels > 0 ? samples.count / (2 * channels) : 0 }

    /// Length in microseconds.
    public var durationMicroseconds: UInt64 { sampleRate > 0 ? UInt64(frameCount) * 1_000_000 / UInt64(sampleRate) : 0 }

    public func encoded() -> Data {
        var out = Data(capacity: samples.count + 14)
        out.appendUInt64(ptsMicroseconds)
        out.appendUInt32(UInt32(sampleRate))
        out.append(UInt8(channels))
        out.append(format.rawValue)
        out.append(samples)
        return out
    }

    public init(decoding payload: Data) throws {
        var r = ByteReader(payload)
        guard let pts = r.uint64(), let rate = r.uint32(), let ch = r.uint8(), let f = r.uint8() else {
            throw ProtocolError.truncatedPayload("audio frame")
        }
        guard let format = AudioSampleFormat(rawValue: f), ch > 0, ch <= 8, rate >= 8000, rate <= 192_000 else {
            throw ProtocolError.truncatedPayload("audio frame")
        }
        self.init(ptsMicroseconds: pts, sampleRate: Int(rate), channels: Int(ch), format: format, samples: r.rest())
    }

    public func frame(channel: Channel = .screen) -> Frame { Frame(type: .audioFrame, channel: channel, payload: encoded()) }
}

/// Turns the PCM buffers a capture API hands over (ReplayKit's app audio, for example) into interleaved signed 16-bit
/// little-endian samples for `AudioFrame`.
public enum PCMConvert {
    /// How the input samples are laid out (the fields of an AudioStreamBasicDescription that matter here).
    public struct Layout: Sendable, Equatable {
        public var channels: Int
        public var bitsPerChannel: Int
        public var isFloat: Bool
        public var isBigEndian: Bool
        /// Each buffer holds one channel (non-interleaved) instead of all of them.
        public var isNonInterleaved: Bool

        public init(channels: Int, bitsPerChannel: Int, isFloat: Bool, isBigEndian: Bool, isNonInterleaved: Bool) {
            self.channels = channels
            self.bitsPerChannel = bitsPerChannel
            self.isFloat = isFloat
            self.isBigEndian = isBigEndian
            self.isNonInterleaved = isNonInterleaved
        }

        /// From AudioStreamBasicDescription's format flags (kAudioFormatFlagIsFloat 1, IsBigEndian 2, IsNonInterleaved 32).
        public init(channels: Int, bitsPerChannel: Int, formatFlags: UInt32) {
            self.init(channels: channels, bitsPerChannel: bitsPerChannel, isFloat: formatFlags & 1 != 0,
                      isBigEndian: formatFlags & 2 != 0, isNonInterleaved: formatFlags & 32 != 0)
        }
    }

    /// Converts `buffers` (one interleaved buffer, or one per channel) to interleaved s16le with at most `maxChannels`
    /// channels (extra channels are dropped). Nil for layouts it does not know (only 16-bit integers, 32-bit integers
    /// and 32-bit floats are read).
    public static func s16le(_ buffers: [Data], layout: Layout, maxChannels: Int = 2) -> Data? {
        let bytes = layout.bitsPerChannel / 8
        guard layout.channels > 0, [2, 4].contains(bytes), !(layout.isFloat && bytes != 4) else { return nil }
        let outChannels = min(layout.channels, maxChannels)
        let frames: Int
        if layout.isNonInterleaved {
            guard buffers.count >= layout.channels else { return nil }
            frames = buffers.prefix(layout.channels).map { $0.count / bytes }.min() ?? 0
        } else {
            guard let first = buffers.first else { return nil }
            frames = first.count / (bytes * layout.channels)
        }
        var out = Data(count: frames * outChannels * 2)
        out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
            for c in 0..<outChannels {
                let buffer = layout.isNonInterleaved ? buffers[c] : buffers[0]
                buffer.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                    for f in 0..<frames {
                        let offset = layout.isNonInterleaved ? f * bytes : (f * layout.channels + c) * bytes
                        let v = sample(src, at: offset, bytes: bytes, layout: layout)
                        let o = (f * outChannels + c) * 2
                        dst[o] = UInt8(truncatingIfNeeded: v)
                        dst[o + 1] = UInt8(truncatingIfNeeded: v >> 8)
                    }
                }
            }
        }
        return out
    }

    private static func sample(_ src: UnsafeRawBufferPointer, at offset: Int, bytes: Int, layout: Layout) -> Int16 {
        var raw: UInt32 = 0
        for i in 0..<bytes { raw |= UInt32(src[offset + i]) << (8 * UInt32(i)) } // little-endian read
        if layout.isBigEndian { raw = bytes == 2 ? UInt32(UInt16(truncatingIfNeeded: raw).byteSwapped) : raw.byteSwapped }
        if layout.isFloat {
            let f = Float(bitPattern: raw)
            guard f.isFinite else { return 0 }
            return Int16(max(-32768, min(32767, (f * 32767).rounded())))
        }
        if bytes == 2 { return Int16(bitPattern: UInt16(truncatingIfNeeded: raw)) }
        return Int16(truncatingIfNeeded: Int32(bitPattern: raw) >> 16)
    }
}
