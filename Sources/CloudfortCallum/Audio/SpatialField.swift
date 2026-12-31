// Copyright Cloudfort. All Rights Reserved.

import Foundation

/// Turns a 3D position into per-peer playback gains, which is how spatial audio
/// is rendered without forcing every platform engine to own a 3D mixer: the SDK
/// computes distance attenuation and azimuth panning, the app applies them.
/// On Apple platforms `AudioEngine` maps positions onto an
/// `AVAudioEnvironmentNode` per peer; these gains are the transport-independent
/// answer so the same math works for manual mixers.
///
/// Mirrors `SpatialField` (Java), `Callum.Voice.Audio.SpatialField` (.NET) and
/// `web/callum-v2.js`.
public final class SpatialField {
    public var minDistance: Float = 1
    public var maxDistance: Float = 60

    public private(set) var x: Float = 0
    public private(set) var y: Float = 0
    public private(set) var z: Float = 0

    /// Listener heading in radians; 0 looks down +Z.
    public var yawRadians: Float = 0

    public init() {}

    public func setPosition(_ x: Float, _ y: Float, _ z: Float) {
        self.x = x
        self.y = y
        self.z = z
    }

    public func gainsFor(_ px: Float, _ py: Float, _ pz: Float) -> SpatialGains {
        return gainsFor(px, py, pz, 1)
    }

    public func gainsFor(_ px: Float, _ py: Float, _ pz: Float, _ sourceGain: Float) -> SpatialGains {
        let dx = px - x
        let dy = py - y
        let dz = pz - z
        let dist = max(minDistance, Float(sqrt(Double(dx * dx) + Double(dy * dy) + Double(dz * dz))))

        let span = max(0.001, maxDistance - minDistance)
        let falloff = Self.clamp(1 - (dist - minDistance) / span, 0, 1)

        // Equal-power pan from the azimuth relative to where the listener looks.
        let forward = dx * Float(sin(Double(yawRadians))) + dz * Float(cos(Double(yawRadians)))
        let right = dx * Float(cos(Double(yawRadians))) - dz * Float(sin(Double(yawRadians)))
        let azimuth = Float(atan2(Double(right), Double(abs(forward) < 1e-4 ? 1e-4 : forward)))
        let t = Self.clamp(0.5 + azimuth / Float.pi * 0.5, 0, 1)

        let master = falloff * Self.clamp(sourceGain, 0, 2)
        return SpatialGains(
            left: master * Float(cos(Double(t) * Double.pi * 0.5)),
            right: master * Float(sin(Double(t) * Double.pi * 0.5)),
            distance: dist)
    }

    static func clamp(_ value: Float, _ lo: Float, _ hi: Float) -> Float {
        return value < lo ? lo : (value > hi ? hi : value)
    }
}

/// Stereo gains plus the distance they were computed from.
public struct SpatialGains {
    public let left: Float
    public let right: Float
    public let distance: Float

    public init(left: Float, right: Float, distance: Float) {
        self.left = left
        self.right = right
        self.distance = distance
    }
}
