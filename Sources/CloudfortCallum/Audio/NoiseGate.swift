// Copyright Cloudfort. All Rights Reserved.

import Foundation

/// Microphone-side noise gate with an adaptive noise-floor estimate.
/// Silence is dropped before it reaches the network, which is also what makes
/// Opus DTX cheap: the peer's decoder conceals the gap instead of receiving it.
/// Mirrors `NoiseGate` (Java), `Callum.Voice.Audio.NoiseGate` (.NET) and
/// `web/callum-v2.js`.
public final class NoiseGate {
    /// RMS (0..1) a frame must exceed to be transmitted.
    public var threshold: Double = 0.012

    /// Keep transmitting this long after the last loud frame so word ends are not clipped.
    public var hangoverMs: Int64 = 220 {
        didSet { if hangoverMs < 0 { hangoverMs = 0 } }
    }

    /// Frames below the floor are scaled down instead of hard-muted. Values
    /// outside (0, 1) make the pass a no-op, matching the Java/.NET gates.
    public var attenuation: Double = 0.0

    public var isEnabled: Bool = true

    /// Measured level of the last frame, useful for a transmit indicator.
    public private(set) var lastLevel: Double = 0.0

    private var noiseFloor: Double = 0

    private let clockLock = NSLock()
    private var openUntilMs: Int64 = 0

    public init() {}

    /// The learned floor of the room, in RMS (0..1).
    public func getNoiseFloor() -> Double {
        return noiseFloor
    }

    /// Reset the adaptive floor (e.g. after a device route change).
    public func reset() {
        noiseFloor = 0
        clockLock.lock()
        openUntilMs = 0
        clockLock.unlock()
    }

    /// Decide whether a capture buffer should be sent. The noise floor tracks
    /// quiet frames quickly and loud frames slowly, so a room that becomes
    /// noisy does not open the gate by itself.
    public func shouldTransmit(samples: [Int16]) -> Bool {
        let rms = NoiseGate.rms(samples)
        lastLevel = rms
        guard isEnabled else { return true }

        let gate = max(threshold, noiseFloor * 2.0)
        let now = NoiseGate.nowMs()

        if rms >= gate {
            clockLock.lock()
            openUntilMs = now + hangoverMs
            clockLock.unlock()
            return true
        }

        clockLock.lock()
        let stillOpen = now < openUntilMs
        clockLock.unlock()
        if stillOpen { return true }

        // Learn the room's floor only while closed, otherwise speech would
        // raise the threshold and cut off the speaker.
        noiseFloor = noiseFloor == 0 ? rms * 0.5 : noiseFloor * 0.98 + rms * 0.02
        return false
    }

    /// Soft-attenuate a frame that passes the gate (used when a mute would be audible).
    public func applyAttenuation(_ samples: inout [Int16]) {
        guard attenuation > 0, attenuation < 1 else { return }
        let gain = Float(attenuation)
        for i in 0..<samples.count {
            samples[i] = Int16(Float(samples[i]) * gain)
        }
    }

    public static func rms(_ samples: [Int16]) -> Double {
        guard !samples.isEmpty else { return 0 }
        var sum = 0.0
        for sample in samples {
            let v = Double(sample) / 32768.0
            sum += v * v
        }
        return sqrt(sum / Double(samples.count))
    }

    static func nowMs() -> Int64 {
        return Int64(NSDate().timeIntervalSince1970 * 1000.0)
    }
}
