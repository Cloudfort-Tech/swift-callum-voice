// Copyright Cloudfort. All Rights Reserved.

// Thin C-interop wrapper around libopus. This file compiles ONLY when the real
// dependency is present:
//
//   1. the `CALLUM_LIBOPUS` compilation condition is defined (the CocoaPods
//      `CloudfortCallum/Opus` subspec sets it), and
//   2. a C module named `Opus`, `COpus` or `libopus` exposing opus.h is
//      importable (CocoaPods `libopus`/`Opus` pod, or an Opus xcframework
//      exposed as `COpus`).
//
// Otherwise the SDK stays pure-Swift and sends PCM inside v2 framing plus a
// degraded event — the `useOpus` config flag never silently lies.
// See README "Opus codec requirement".

#if CALLUM_LIBOPUS && (canImport(Opus) || canImport(COpus) || canImport(libopus))

import Foundation
#if canImport(Opus)
import Opus
#elseif canImport(COpus)
import COpus
#else
import libopus
#endif

/// Numeric request codes and constants from libopus `opus_defines.h`, restated
/// so this wrapper compiles even if the C module does not surface the request
/// macros to Swift.
private let opusApplicationVoip: Int32 = 2048       // OPUS_APPLICATION_VOIP
private let opusSignalVoice: Int32 = 3001           // OPUS_SIGNAL_VOICE
private let opusSetBitrateRequest: Int32 = 4002     // OPUS_SET_BITRATE_REQUEST
private let opusSetComplexityRequest: Int32 = 4010  // OPUS_SET_COMPLEXITY_REQUEST
private let opusGetComplexityRequest: Int32 = 4011
private let opusSetInbandFecRequest: Int32 = 4012   // OPUS_SET_INBAND_FEC_REQUEST
private let opusGetInbandFecRequest: Int32 = 4013   // OPUS_GET_INBAND_FEC_REQUEST
private let opusSetPacketLossPercRequest: Int32 = 4014
private let opusGetPacketLossPercRequest: Int32 = 4015
private let opusSetDtxRequest: Int32 = 4016         // OPUS_SET_DTX_REQUEST
private let opusGetDtxRequest: Int32 = 4017         // OPUS_GET_DTX_REQUEST
private let opusSetVbrRequest: Int32 = 4006
private let opusSetSignalRequest: Int32 = 4024      // OPUS_SET_SIGNAL_REQUEST
private let opusGetSignalRequest: Int32 = 4025
private let opusResetStateRequest: Int32 = 4028     // OPUS_RESET_STATE

final class LibopusBackend: OpusBackend {
    func makeEncoder(sampleRate: Int, frameMs: Int, bitrateBitsPerSecond: Int, complexity: Int,
                     inbandFec: Bool, packetLossPercent: Int, dtx: Bool) -> OpusEncoderBackend? {
        return LibopusEncoder(sampleRate: sampleRate, frameMs: frameMs,
                              bitrate: bitrateBitsPerSecond, complexity: complexity,
                              inbandFec: inbandFec, lossPercent: packetLossPercent, dtx: dtx)
    }

    func makeDecoder(sampleRate: Int, frameMs: Int) -> OpusDecoderBackend? {
        return LibopusDecoder(sampleRate: sampleRate, frameMs: frameMs)
    }
}

private final class LibopusEncoder: OpusEncoderBackend {
    let frameSamples: Int
    private let handle: OpaquePointer
    private var packetLossPerc: Int32 = 0
    private var fecFlag: Int32 = 0
    private var dtxFlag: Int32 = 0

    init?(sampleRate: Int, frameMs: Int, bitrate: Int, complexity: Int,
          inbandFec: Bool, lossPercent: Int, dtx: Bool) {
        // Opus accepts 8/12/16/24/48 kHz; the SDK runs at the session rate.
        guard [8000, 12000, 16000, 24000, 48000].contains(sampleRate),
              OpusCodec.isValidFrameMilliseconds(frameMs) else { return nil }

        var error: Int32 = 0
        // VOIP application makes SILK the core mode — the one where in-band FEC
        // actually carries speech redundancy.
        guard let created = opus_encoder_create(Int32(sampleRate), 1, opusApplicationVoip, &error) else {
            return nil
        }
        handle = created
        frameSamples = sampleRate * frameMs / 1000

        let bitrateValue = Int32(max(6000, bitrate))
        opus_encoder_ctl(handle, opusSetBitrateRequest, bitrateValue)

        // VOIP + voice signal type is what makes FEC mean anything; without the
        // speech mode the encoder may pick a music coding path with no SILK FEC.
        opus_encoder_ctl(handle, opusSetSignalRequest, opusSignalVoice)

        if complexity >= 0 {
            let value = Int32(min(10, max(0, complexity)))
            opus_encoder_ctl(handle, opusSetComplexityRequest, value)
        }

        fecFlag = inbandFec ? 1 : 0
        opus_encoder_ctl(handle, opusSetInbandFecRequest, fecFlag)

        // The loss figure sizes how much redundancy FEC carries. libopus takes
        // a percentage (0-100) here, not a fraction, so the value is clamped
        // to that range rather than passed through unchecked.
        packetLossPerc = Int32(max(0, min(100, lossPercent)))
        opus_encoder_ctl(handle, opusSetPacketLossPercRequest, packetLossPerc)

        // DTX only takes effect while the bitrate is allowed to vary.
        opus_encoder_ctl(handle, opusSetVbrRequest, 1)
        dtxFlag = dtx ? 1 : 0
        opus_encoder_ctl(handle, opusSetDtxRequest, dtxFlag)

        // Read back what the encoder really accepted, so the getters report the
        // state the codec holds rather than the wish the app expressed. (The
        // out-pointers are passed through withUnsafeMutablePointer because an
        // inout expression is not a valid C vararg argument in Swift.)
        var actualFec: Int32 = 0
        var actualLoss: Int32 = 0
        var actualDtx: Int32 = 0
        withUnsafeMutablePointer(to: &actualFec) { ptr in
            opus_encoder_ctl(handle, opusGetInbandFecRequest, ptr)
        }
        withUnsafeMutablePointer(to: &actualLoss) { ptr in
            opus_encoder_ctl(handle, opusGetPacketLossPercRequest, ptr)
        }
        withUnsafeMutablePointer(to: &actualDtx) { ptr in
            opus_encoder_ctl(handle, opusGetDtxRequest, ptr)
        }
        fecFlag = actualFec
        packetLossPerc = actualLoss
        dtxFlag = actualDtx
    }

    deinit {
        opus_encoder_ctl(handle, opusResetStateRequest)
        opus_encoder_destroy(handle)
    }

    func encode(_ pcm: UnsafePointer<Int16>, into packet: UnsafeMutablePointer<UInt8>, capacity: Int) -> Int {
        let written = opus_encode(handle, pcm, Int32(frameSamples), packet, Int32(capacity))
        return written > 0 ? Int(written) : 0
    }

    var usesInbandFec: Bool { return fecFlag != 0 }
    var packetLossPercent: Int { return Int(packetLossPerc) }
    var usesDtx: Bool { return dtxFlag != 0 }
}

private final class LibopusDecoder: OpusDecoderBackend {
    private let handle: OpaquePointer

    init?(sampleRate: Int, frameMs: Int) {
        guard [8000, 12000, 16000, 24000, 48000].contains(sampleRate),
              OpusCodec.isValidFrameMilliseconds(frameMs) else { return nil }
        var error: Int32 = 0
        guard let created = opus_decoder_create(Int32(sampleRate), 1, &error) else {
            return nil
        }
        handle = created
    }

    deinit {
        opus_decoder_ctl(handle, opusResetStateRequest)
        opus_decoder_destroy(handle)
    }

    func decode(_ packet: UnsafePointer<UInt8>?, length: Int,
                into pcm: UnsafeMutablePointer<Int16>, capacity: Int, fec: Bool) -> Int {
        let produced = opus_decode(handle, packet, Int32(length), pcm, Int32(capacity), fec ? 1 : 0)
        return produced > 0 ? Int(produced) : 0
    }
}

#endif
