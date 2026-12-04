// Copyright Cloudfort. All Rights Reserved.

import Foundation

/// Point-in-time measurements for the running session.
///
/// Every field here is counted by this client: latency is a measured round
/// trip, the frame and byte counters come from the codec and data plane, and
/// the audio-effect flags report what the device actually attached. A zero
/// means nothing has been measured yet, not that the feature is assumed to work.
public struct VoiceStats {
    /// Current connection state.
    public var state: VoiceClientState = .disconnected

    /// Room id, or nil while in the lobby.
    public var room: String?

    /// Peers this client has heard audio from.
    public var peers: Int = 0

    public var micEnabled: Bool = false
    public var speakerEnabled: Bool = false

    /// "udp" or "websocket".
    public var transport: String = "websocket"

    /// "opus" or "pcm16" as negotiated for the room.
    public var codec: String = "pcm16"

    /// Measured round-trip time in microseconds; 0 until the first sample.
    public var latencyMicros: Int64 = 0

    /// Microphone RMS level (0-1) from the noise gate.
    public var microphoneLevel: Double = 0

    /// Why v2 did not come up, or nil.
    public var degradedReason: String?

    /// Whether protocol v2 framing carries this session.
    public var protocolV2: Bool = false

    /// Audio frames received on the v2 plane.
    public var audioFramesReceived: Int = 0

    /// Frames missing from peer sequence numbers.
    public var packetsLost: Int = 0

    /// Frames reconstructed by Opus concealment (FEC-recovered and plain-
    /// concealed share one counter; the codec cannot honestly separate them).
    public var framesConcealed: Int = 0

    /// Opus frames encoded from the microphone.
    public var framesEncoded: Int = 0

    /// Payload bytes written by the encoder.
    public var bytesTransmitted: Int = 0

    /// True only when the encoder read-back confirms in-band FEC is on.
    public var inbandFec: Bool = false

    /// True only when the platform exposed the processor and it attached.
    public var echoCancellationApplied: Bool = false
    public var noiseSuppressionApplied: Bool = false
    public var autoGainControlApplied: Bool = false

    /// Which of the requested platform effects did NOT attach.
    public var missingPlatformEffects: [String] {
        var missing: [String] = []
        if echoCancellationRequested && !echoCancellationApplied { missing.append("echoCancellation") }
        if noiseSuppressionRequested && !noiseSuppressionApplied { missing.append("noiseSuppression") }
        if autoGainControlRequested && !autoGainControlApplied { missing.append("autoGainControl") }
        return missing
    }

    /// Requested-effect flags, reported by the audio engine at snapshot time.
    public var echoCancellationRequested: Bool = false
    public var noiseSuppressionRequested: Bool = false
    public var autoGainControlRequested: Bool = false

    /// Approximate bitrate the encoder is producing, in bits per second.
    public func measuredBitrateBps(elapsedMillis: Int64) -> Int64 {
        guard elapsedMillis > 0, framesEncoded > 0 else { return 0 }
        return Int64(bytesTransmitted) * 8 * 1000 / elapsedMillis
    }

    /// Fraction of peer frames lost, once anything has arrived.
    public func lossRate() -> Double {
        let total = audioFramesReceived + packetsLost
        return total == 0 ? 0 : Double(packetsLost) / Double(total)
    }
}
