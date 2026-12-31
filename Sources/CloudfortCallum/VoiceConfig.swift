// Copyright Cloudfort. All Rights Reserved.

import Foundation

/// Which data-plane transport the SDK is allowed (or required) to use for
/// audio. The control connection is always WebSocket; this decides whether
/// the authenticated UDP plane carries the v2 audio frames.
///
/// - `auto`: bind UDP when the relay issues a `udp_token`, otherwise silently
///   keep the WebSocket data plane — today's default behaviour, byte-identical
///   v2 framing on either carrier.
/// - `webSocket`: never open a UDP socket even when a token is issued; audio
///   rides the WebSocket with the exact same v2 framing.
/// - `udp`: the UDP plane is **required**: audio frames are not carried over
///   the WebSocket, and failing to establish UDP is reported loudly
///   (`onTransportDegraded`) instead of silently degrading.
///
/// Canonical name shared with the .NET/Unity, Java/Unreal, React-Native/web
/// and Flutter SDKs (`CallumTransportMode`).
public enum CallumTransportMode: String {
    case auto
    case webSocket
    case udp
}

/// Configuration for connecting to the voice chat service
public struct VoiceConfig {
    /// Server address (e.g. "callem.cloudfort.ir"). Do NOT include scheme or port.
    public var server: String

    /// API key obtained from account registration (vc_live_...)
    public var apiKey: String

    /// Unique identifier for this peer / user
    public var peerId: String

    /// Use WSS (TLS) instead of WS. nil means WSS, except for localhost, *.local and
    /// bare IP addresses.
    public var useTls: Bool?

    /// TLS unless the relay is local or a bare IP address, which cannot have a public
    /// certificate. The API key travels in the URL, so a named host must not default
    /// to plain text.
    static func defaultsToTls(_ server: String) -> Bool {
        let trimmed = server.trimmingCharacters(in: .whitespaces).lowercased()
        guard let authority = trimmed.split(separator: "/", omittingEmptySubsequences: false).first,
              !authority.hasPrefix("["), // IPv6 literal
              let first = authority.split(separator: ":", omittingEmptySubsequences: false).first else { return false }
        let host = String(first)
        if host.isEmpty || host == "localhost" || host.hasSuffix(".local") { return false }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return !(parts.count == 4 && parts.allSatisfy { UInt8($0) != nil })
    }

    /// Audio sample rate in Hz (default 48000)
    public var sampleRate: Int

    /// Automatically reconnect on unexpected disconnect
    public var autoReconnect: Bool

    /// Maximum reconnection attempts before giving up
    public var maxReconnectAttempts: Int

    /// Delay between reconnection attempts in seconds
    public var reconnectDelaySeconds: Double

    /// Enable platform echo cancellation
    public var echoCancellation: Bool

    /// Enable platform noise suppression
    public var noiseSuppression: Bool

    /// Enable platform automatic gain control
    public var autoGainControl: Bool

    /// Speak protocol v2 (Opus, spatial, UDP data plane). Default true.
    public var useProtocolV2: Bool

    /// Prefer the authenticated UDP data plane over the control socket (default true).
    /// Coarse legacy switch: false disables UDP in every `transportMode`; when true,
    /// `transportMode` is the authority on whether the plane is optional, forbidden
    /// or required.
    public var enableUdp: Bool

    /// The first-class TCP-vs-UDP switch (default `.auto`, which is the historic
    /// behaviour). Applies on the next join; flipping it mid-session never
    /// tears down a live session by itself.
    public var transportMode: CallumTransportMode

    /// Pin the UDP endpoint host ("" = use the host the relay advertises).
    /// Needed because the hosted control plane sits behind a domain/reverse
    /// proxy (`callem.cloudfort.ir`) while UDP only answers on the raw public
    /// IP (`194.62.43.188:1111`) — an HTTP reverse proxy cannot carry UDP.
    public var udpHostOverride: String

    /// Pin the UDP endpoint port (0 = use the port the relay advertises).
    public var udpPortOverride: Int

    /// Transmit Opus when the room pins it; false keeps PCM inside v2 framing.
    /// When libopus is not linked into the build the SDK sends PCM inside v2
    /// framing and emits a degraded event — this flag never silently lies.
    public var useOpus: Bool

    /// Opus encoder frame size in ms — one of 2/3/5/10/20/40/60 (default 20).
    public var opusFrameMilliseconds: Int

    /// Opus target bitrate in bits/s (default 24000). One 20 ms speech frame at
    /// this target with in-band FEC measured 49-86 bytes (~34 kbps) in the
    /// 2026-12-04 Java/.NET probe run (inherited measurement, not Swift-measured).
    public var opusBitrate: Int

    /// Encoder complexity 0-10, -1 leaves the codec default (default 10).
    public var opusComplexity: Int

    /// Ask for in-band FEC in every Opus packet (default true).
    public var enableOpusFec: Bool

    /// Expected packet loss percent, 0-100, which is what FEC is sized for (default 10).
    public var expectedPacketLossPercent: Int

    /// Discontinuous transmission: skip silence instead of encoding it (default false).
    public var enableOpusDtx: Bool

    /// How long to wait for the UDP handshake before falling back to the control socket.
    public var udpHandshakeTimeoutSeconds: Int

    /// Gate the microphone before the encoder (default true).
    public var enableNoiseGate: Bool

    /// RMS (0-1) at which the gate opens; 0 keeps the adaptive noise floor (default 0.012).
    public var noiseGateThreshold: Double

    /// How long the gate stays open after speech stops, in ms (default 220).
    public var noiseGateHangoverMs: Int64

    /// Exchange positions and pan remote peers (default true).
    public var enableSpatialAudio: Bool

    /// Full level within this distance (default 1).
    public var spatialMinDistance: Float

    /// Fully attenuated beyond this distance (default 60).
    public var spatialMaxDistance: Float

    /// Interval between v2 ping/pong round-trip probes while in a room (default 5s).
    public var latencyProbeIntervalSeconds: Double

    public init(
        server: String = "",
        apiKey: String = "",
        peerId: String = "",
        useTls: Bool? = nil,
        sampleRate: Int = 48000,
        autoReconnect: Bool = true,
        maxReconnectAttempts: Int = 5,
        reconnectDelaySeconds: Double = 2.0,
        echoCancellation: Bool = true,
        noiseSuppression: Bool = true,
        autoGainControl: Bool = true,
        useProtocolV2: Bool = true,
        enableUdp: Bool = true,
        transportMode: CallumTransportMode = .auto,
        udpHostOverride: String = "",
        udpPortOverride: Int = 0,
        useOpus: Bool = true,
        opusFrameMilliseconds: Int = 20,
        opusBitrate: Int = 24000,
        opusComplexity: Int = 10,
        enableOpusFec: Bool = true,
        expectedPacketLossPercent: Int = 10,
        enableOpusDtx: Bool = false,
        udpHandshakeTimeoutSeconds: Int = 5,
        enableNoiseGate: Bool = true,
        noiseGateThreshold: Double = 0.012,
        noiseGateHangoverMs: Int64 = 220,
        enableSpatialAudio: Bool = true,
        spatialMinDistance: Float = 1,
        spatialMaxDistance: Float = 60,
        latencyProbeIntervalSeconds: Double = 5.0
    ) {
        self.server = server
        self.apiKey = apiKey
        self.peerId = peerId
        self.useTls = useTls
        self.sampleRate = sampleRate
        self.autoReconnect = autoReconnect
        self.maxReconnectAttempts = maxReconnectAttempts
        self.reconnectDelaySeconds = reconnectDelaySeconds
        self.echoCancellation = echoCancellation
        self.noiseSuppression = noiseSuppression
        self.autoGainControl = autoGainControl
        self.useProtocolV2 = useProtocolV2
        self.enableUdp = enableUdp
        self.transportMode = transportMode
        self.udpHostOverride = udpHostOverride
        self.udpPortOverride = udpPortOverride
        self.useOpus = useOpus
        self.opusFrameMilliseconds = opusFrameMilliseconds
        self.opusBitrate = opusBitrate
        self.opusComplexity = opusComplexity
        self.enableOpusFec = enableOpusFec
        self.expectedPacketLossPercent = expectedPacketLossPercent
        self.enableOpusDtx = enableOpusDtx
        self.udpHandshakeTimeoutSeconds = udpHandshakeTimeoutSeconds
        self.enableNoiseGate = enableNoiseGate
        self.noiseGateThreshold = noiseGateThreshold
        self.noiseGateHangoverMs = noiseGateHangoverMs
        self.enableSpatialAudio = enableSpatialAudio
        self.spatialMinDistance = spatialMinDistance
        self.spatialMaxDistance = spatialMaxDistance
        self.latencyProbeIntervalSeconds = latencyProbeIntervalSeconds
    }
}
