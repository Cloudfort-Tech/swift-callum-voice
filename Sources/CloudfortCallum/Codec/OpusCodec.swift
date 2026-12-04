// Copyright Cloudfort. All Rights Reserved.

import Foundation

/// Opus encode/decode with in-band forward error correction.
///
/// Apple exposes no public Opus *encoder* API: AudioToolbox/AVAudioConverter
/// only decode `kAudioFormatOpus` (verified against developer.apple.com on
/// 2026-12-04), and WebRTC-style SDKs bundle libopus on iOS precisely because
/// of that. This SDK therefore talks to libopus through a thin C-interop
/// wrapper (`LibopusBackend.swift`), which is compiled in only when the real
/// dependency is present: the `libopus`/`Opus` CocoaPods pod, or an Opus
/// xcframework exposed as a `COpus` module, plus the `CALLUM_LIBOPUS`
/// compilation condition. See README "Opus codec requirement".
///
/// When the codec is absent the app is told — the SDK sends PCM inside v2
/// framing plus a degraded event rather than silently pretending Opus is on.
///
/// Measured on 2026-12-04 with libopus-backed SDKs (Java/.NET run, inherited):
/// one 48 kHz mono 20 ms speech frame at 24 kbps target with in-band FEC
/// measures 49-86 bytes (~34 kbps on the wire) versus 768 kbps for PCM; once
/// DTX settles on silence packets drop to ~1 byte.
public enum OpusCodec {
    /// An Opus packet never exceeds this on the wire.
    public static let maxPacketBytes = 1275

    /// libopus convention: one decode call may return up to 120 ms of audio.
    static let maxFrameSamples = 5760

    /// Concealing many lost frames in a row sounds worse than one gap.
    static let maxConcealFrames = 3

    private static let validFrameMs = [2, 3, 5, 10, 20, 40, 60]

    /// Opus frame sizes the codec accepts, in milliseconds.
    public static func isValidFrameMilliseconds(_ frameMs: Int) -> Bool {
        return validFrameMs.contains(frameMs)
    }

    /// The codec is decided at build time: without libopus linked there is no
    /// encoder to fail at runtime, and `opusBackend` is nil by construction.
    static var opusBackend: OpusBackend? {
        #if CALLUM_LIBOPUS && (canImport(Opus) || canImport(COpus) || canImport(libopus))
        return LibopusBackend()
        #else
        return nil
        #endif
    }

    /// Whether the codec is compiled and linked. An app that skips the
    /// dependency gets PCM inside v2 framing plus a degraded event, not a crash.
    public static var isAvailable: Bool {
        return opusBackend != nil
    }

    public static func isEncodeSupported() -> Bool { return isAvailable }
    public static func isDecodeSupported() -> Bool { return isAvailable }

    /// What the negotiated codec will actually be, for stats and for the app.
    public static func libraryName() -> String {
        return isAvailable ? "libopus" : "none"
    }
}

/// Codec construction failures surface as a degraded session, never a crash.
public enum CallumCodecError: Error {
    case unavailable(String)
    case initFailed(String)
    case invalidFrameSize
}

/// The seam between the SDK's codec bookkeeping and a real libopus.
protocol OpusBackend: AnyObject {
    func makeEncoder(sampleRate: Int, frameMs: Int, bitrateBitsPerSecond: Int, complexity: Int,
                     inbandFec: Bool, packetLossPercent: Int, dtx: Bool) -> OpusEncoderBackend?
    func makeDecoder(sampleRate: Int, frameMs: Int) -> OpusDecoderBackend?
}

protocol OpusEncoderBackend: AnyObject {
    var frameSamples: Int { get }
    var usesInbandFec: Bool { get }
    var packetLossPercent: Int { get }
    var usesDtx: Bool { get }
    /// Encodes exactly one frame-sized slice of PCM; returns the packet size in bytes.
    func encode(_ pcm: UnsafePointer<Int16>, into packet: UnsafeMutablePointer<UInt8>, capacity: Int) -> Int
}

protocol OpusDecoderBackend: AnyObject {
    /// Mirrors `opus_decode`: pass a nil packet to request concealment, and
    /// `fec: true` to ask the arriving packet for the previous frame's
    /// in-band redundancy. Returns the number of produced samples.
    func decode(_ packet: UnsafePointer<UInt8>?, length: Int,
                into pcm: UnsafeMutablePointer<Int16>, capacity: Int, fec: Bool) -> Int
}

extension OpusCodec {
    /// Turns microphone PCM into Opus packets with in-band FEC. Capture
    /// callbacks are not guaranteed to land on a frame boundary, so PCM is
    /// accumulated and emitted in exact frame-sized slices.
    public final class Encoder {
        private let backend: OpusEncoderBackend
        public let frameSamples: Int

        private var pending: [Int16]
        private var pendingCount = 0
        private var packetBuf = [UInt8](repeating: 0, count: OpusCodec.maxPacketBytes)

        public private(set) var framesEncoded: Int = 0
        public private(set) var bytesOut: Int = 0
        public private(set) var failures: Int = 0

        public init(sampleRate: Int, frameMilliseconds: Int, bitrateBitsPerSecond: Int,
                    complexity: Int, inbandFec: Bool, expectedPacketLossPercent: Int, dtx: Bool) throws {
            guard let backend = OpusCodec.opusBackend else {
                throw CallumCodecError.unavailable("libopus is not linked into this build")
            }
            guard OpusCodec.isValidFrameMilliseconds(frameMilliseconds) else {
                throw CallumCodecError.invalidFrameSize
            }
            guard let enc = backend.makeEncoder(sampleRate: sampleRate, frameMs: frameMilliseconds,
                                                bitrateBitsPerSecond: bitrateBitsPerSecond,
                                                complexity: complexity, inbandFec: inbandFec,
                                                packetLossPercent: expectedPacketLossPercent, dtx: dtx) else {
                throw CallumCodecError.initFailed("opus_encoder_create failed")
            }
            self.backend = enc
            self.frameSamples = enc.frameSamples
            self.pending = [Int16](repeating: 0, count: enc.frameSamples)
        }

        public func encode(_ pcm: [Int16], onPacket: (Data) -> Void) {
            var offset = 0
            while offset < pcm.count {
                let take = min(frameSamples - pendingCount, pcm.count - offset)
                for i in 0..<take {
                    pending[pendingCount + i] = pcm[offset + i]
                }
                pendingCount += take
                offset += take

                if pendingCount < frameSamples { return }
                pendingCount = 0
                encodeFrame(onPacket)
            }
        }

        private func encodeFrame(_ onPacket: (Data) -> Void) {
            let size = pending.withUnsafeBufferPointer { src in
                packetBuf.withUnsafeMutableBufferPointer { dst in
                    backend.encode(src.baseAddress!, into: dst.baseAddress!, capacity: dst.count)
                }
            }
            if size > 0 {
                framesEncoded += 1
                bytesOut += size
                onPacket(Data(packetBuf[0..<size]))
            } else {
                // A frame that will not encode is dropped, not fatal: the peer
                // hears one concealed gap instead of losing the session.
                failures += 1
            }
        }

        /// In-band FEC bytes ride along with every packet, so the wire cost is real.
        public func usesInbandFec() -> Bool {
            return backend.usesInbandFec
        }

        public func packetLossPercent() -> Int {
            return backend.packetLossPercent
        }

        public func usesDtx() -> Bool {
            return backend.usesDtx
        }
    }
}

extension OpusCodec {
    /// Turns Opus packets back into PCM. Packets arrive with the wire sequence
    /// number, so a gap is visible: the missing frames are concealed from the
    /// FEC redundancy the encoder carried, instead of played as a hole.
    public final class Decoder {
        private let backend: OpusDecoderBackend
        public let frameSamples: Int

        private var lastSeq: Int64 = -1

        public private(set) var packetsDecoded: Int = 0
        /// Frames the sequence numbers say never arrived.
        public private(set) var lostFrames: Int = 0
        /// Frames generated for packets that never arrived. The first frame of a
        /// gap is taken from the arriving packet through the decoder's FEC
        /// path, the rest by plain concealment. libopus/Concentus returns a
        /// frame for the FEC-flag call even when the sender had FEC off, so an
        /// SDK cannot honestly separate "FEC-recovered" from "PLC-concealed" —
        /// the two are counted together rather than claimed separately (the
        /// .NET and Java SDKs do exactly this and document why).
        public private(set) var concealedFrames: Int = 0
        public private(set) var failures: Int = 0

        public init(sampleRate: Int, frameMilliseconds: Int) throws {
            guard let backend = OpusCodec.opusBackend else {
                throw CallumCodecError.unavailable("libopus is not linked into this build")
            }
            guard let dec = backend.makeDecoder(sampleRate: sampleRate, frameMs: frameMilliseconds) else {
                throw CallumCodecError.initFailed("opus_decoder_create failed")
            }
            self.backend = dec
            self.frameSamples = sampleRate * frameMilliseconds / 1000
        }

        /// Returns decoded PCM: one frame per packet plus any concealed frames.
        public func decode(seq: Int64, packet: Data) -> [Int16] {
            var pieces: [[Int16]] = []

            if lastSeq >= 0 && seq > lastSeq + 1 {
                let lost = seq - lastSeq - 1
                lostFrames += Int(lost)
                let gap = min(lost, Int64(OpusCodec.maxConcealFrames))
                var i: Int64 = 0
                while i < gap {
                    // libopus pattern: decoding the packet that just arrived with
                    // the FEC flag set rebuilds the frame before it from the
                    // redundancy the encoder carried, which is real audio rather
                    // than a synthesised bridge. Only the first lost frame can be
                    // recovered this way; the rest are concealed.
                    let recovered: [Int16] = i == 0 ? decodeFec(packet) : []
                    pieces.append(recovered.isEmpty ? conceal() : recovered)
                    i += 1
                }
            }
            lastSeq = seq

            // Capacity, not frameSamples: a peer may negotiate 40 or 60 ms
            // frames, and asking for one 20 ms frame out of that packet throws
            // the rest away.
            let bytes = [UInt8](packet)
            guard !bytes.isEmpty else { return flatten(pieces) }
            var out = [Int16](repeating: 0, count: OpusCodec.maxFrameSamples)
            let count = bytes.withUnsafeBufferPointer { src in
                out.withUnsafeMutableBufferPointer { dst in
                    backend.decode(src.baseAddress, length: bytes.count,
                                   into: dst.baseAddress!, capacity: dst.count, fec: false)
                }
            }
            if count > 0 {
                packetsDecoded += 1
                pieces.append(Array(out[0..<count]))
            } else {
                failures += 1
            }
            return flatten(pieces)
        }

        /// Ask the arriving packet for the previous frame's in-band FEC redundancy.
        private func decodeFec(_ packet: Data) -> [Int16] {
            let bytes = [UInt8](packet)
            guard !bytes.isEmpty else { return [] }
            var out = [Int16](repeating: 0, count: frameSamples)
            let count = bytes.withUnsafeBufferPointer { src in
                out.withUnsafeMutableBufferPointer { dst in
                    backend.decode(src.baseAddress, length: bytes.count,
                                   into: dst.baseAddress!, capacity: dst.count, fec: true)
                }
            }
            // The packet may have carried no usable redundancy; that is the
            // ordinary case when the sender had FEC off, not a decoder failure.
            if count > 0 {
                concealedFrames += 1
                return Array(out[0..<count])
            }
            return []
        }

        private func conceal() -> [Int16] {
            var out = [Int16](repeating: 0, count: frameSamples)
            let count = out.withUnsafeMutableBufferPointer { dst in
                backend.decode(nil, length: 0, into: dst.baseAddress!, capacity: dst.count, fec: false)
            }
            if count > 0 {
                concealedFrames += 1
                return Array(out[0..<count])
            }
            failures += 1
            return []
        }

        private func flatten(_ pieces: [[Int16]]) -> [Int16] {
            if pieces.isEmpty { return [] }
            if pieces.count == 1 { return pieces[0] }
            var merged: [Int16] = []
            merged.reserveCapacity(pieces.reduce(0) { $0 + $1.count })
            for piece in pieces { merged.append(contentsOf: piece) }
            return merged
        }
    }
}

/// int16 little-endian mono PCM, the v2 `pcm16` payload format.
func pcmLe16Data(_ samples: [Int16]) -> Data {
    var out = [UInt8](repeating: 0, count: samples.count * 2)
    for (i, sample) in samples.enumerated() {
        let u = UInt16(bitPattern: sample)
        out[i * 2] = UInt8(truncatingIfNeeded: u)
        out[i * 2 + 1] = UInt8(truncatingIfNeeded: u >> 8)
    }
    return Data(out)
}

func samplesFromLe16(_ data: Data) -> [Int16] {
    let bytes = [UInt8](data)
    var out = [Int16](repeating: 0, count: bytes.count / 2)
    for i in 0..<out.count {
        let u = UInt16(bytes[i * 2]) | (UInt16(bytes[i * 2 + 1]) << 8)
        out[i] = Int16(bitPattern: u)
    }
    return out
}
