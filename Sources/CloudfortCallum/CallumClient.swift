// Copyright Cloudfort. All Rights Reserved.

import Foundation
import AVFoundation

/// Errors surfaced by the async `CallumClient` API. The underlying
/// `VoiceClient` reports failures through its delegate; this facade converts
/// the ones that end an async operation into thrown errors.
public enum CallumClientError: Error, LocalizedError {
    /// `joinRoom` was attempted but the control connection never came up.
    case notConnected
    /// Mic/speaker operations require an active room.
    case notInRoom
    /// The relay refused the operation (auth, room, or v2 negotiation).
    case serverRejected(reason: String)
    /// The awaited event never arrived within the operation timeout.
    case operationTimedOut(operation: String)

    public var errorDescription: String? {
        switch self {
        case .notConnected: return "Not connected to the Callum relay."
        case .notInRoom: return "This operation requires being in a room; call joinRoom(_:) first."
        case .serverRejected(let reason): return "Server rejected the operation: \(reason)"
        case .operationTimedOut(let operation): return "Timed out waiting for \(operation) to complete."
        }
    }
}

/// The published entry point of the CloudfortCallum SDK: an async/await facade
/// over the v2 `VoiceClient`, constructible from an API key alone.
///
/// ```swift
/// import CloudfortCallum
///
/// let client = CallumClient(apiKey: "vc_live_YOUR_API_KEY")
/// try await client.joinRoom("game-lobby")
/// ```
///
/// Defaults: server `callem.cloudfort.ir` over wss, protocol v2 on (UDP data
/// plane with WebSocket fallback), Opus requested when the codec dependency is
/// linked (see README; otherwise PCM inside v2 framing — the SDK reports which
/// via `codec`/`getStats()`), and a peer id generated once and persisted in
/// `UserDefaults` so it is stable across launches.
///
/// Async/await is the primary API (docs advertise "Modern Swift concurrency").
/// The callback form remains available: every `VoiceEventListener` method is
/// fanned out to `addEventListener(_:)` observers, so both styles coexist.
/// Latency numbers are measured per session (ping/pong round trips), never a
/// fixed claim.
public final class CallumClient {

    /// Relay host the published docs point at. Scheme-less, as `VoiceConfig.server` expects.
    public static let defaultServer = "callem.cloudfort.ir"

    /// How long an async operation waits for its delegate event before throwing.
    public static let defaultOperationTimeout: TimeInterval = 10.0

    private let audio: AudioEngine
    private let voice: VoiceClient
    private let operationTimeout: TimeInterval

    private let stateLock = NSLock()

    /// One-shot waiters resolving the async operations from delegate events.
    /// `settle` must be called by an owner that does NOT hold `stateLock`
    /// (the owner removes the pending under the lock, then settles outside).
    private final class Pending {
        enum Kind { case connect, join, leave, micOn, micOff }
        let kind: Kind
        let continuation: CheckedContinuation<Void, Error>
        var timeoutWork: DispatchWorkItem?
        private let done = NSLock()
        private var settledFlag = false

        init(kind: Kind, continuation: CheckedContinuation<Void, Error>) {
            self.kind = kind
            self.continuation = continuation
        }

        /// Resumes at most once, ever.
        func settle(_ result: Result<Void, Error>) {
            done.lock()
            if settledFlag { done.unlock(); return }
            settledFlag = true
            done.unlock()
            continuation.resume(with: result)
        }
    }

    private var pendings: [Pending] = []
    private let observers = NSHashTable<AnyObject>.weakObjects()

    /// Create a client from an API key alone — the quickstart in the docs.
    ///
    /// - Parameters:
    ///   - apiKey: the `vc_live_...` key from the Cloudfort dashboard.
    ///   - transportMode: the data-plane switch — `.auto` (default: bind UDP
    ///     when the relay issues a `udp_token`, else keep WebSocket; today's
    ///     behaviour), `.webSocket` (never open UDP), `.udp` (UDP required:
    ///     no audio over WebSocket, loud report if the plane cannot come up).
    ///     This is the "different object construction" form; `setTransportMode`
    ///     flips the same switch without rebuilding the client.
    ///   - server: relay host, defaults to `callem.cloudfort.ir`.
    ///   - peerId: identity on the wire; defaults to a per-install id stored
    ///     in `UserDefaults` (stable across launches, one per device).
    ///   - configure: optional hook to adjust any other `VoiceConfig` field
    ///     (sample rate, spatial distances, gate thresholds, legacy mode...).
    public init(apiKey: String,
                transportMode: CallumTransportMode = .auto,
                server: String = CallumClient.defaultServer,
                peerId: String? = nil,
                operationTimeout: TimeInterval = CallumClient.defaultOperationTimeout,
                configure: ((inout VoiceConfig) -> Void)? = nil) {
        var config = VoiceConfig(server: server,
                                 apiKey: apiKey,
                                 peerId: peerId ?? CallumClient.generatedPeerId())
        // The published endpoint is TLS; apps against a local plain-WS dev
        // relay can still flip this in `configure`.
        config.useTls = true
        config.useProtocolV2 = true
        config.transportMode = transportMode
        configure?(&config)

        // Locals first: `self` is only usable after every stored property
        // has been assigned.
        let engine = AudioEngine(sampleRate: config.sampleRate)
        let client = VoiceClient(config: config, audio: engine)
        self.audio = engine
        self.voice = client
        self.operationTimeout = operationTimeout
        self.voice.setListener(self)
    }

    /// Stable-enough device-local peer identity: generated once, then reused
    /// from `UserDefaults` across launches. Apps with real accounts should
    /// pass their own id (`init(peerId:)` or `VoiceConfig.peerId`).
    public static func generatedPeerId() -> String {
        let key = "ir.cloudfort.callum.peerId"
        if let saved = UserDefaults.standard.string(forKey: key), !saved.isEmpty {
            return saved
        }
        let platform: String
        #if os(visionOS)
        platform = "vision"
        #elseif os(tvOS)
        platform = "tv"
        #elseif os(watchOS)
        platform = "watch"
        #elseif os(macOS)
        platform = "mac"
        #else
        platform = "ios"
        #endif
        let generated = "\(platform)-\(UUID().uuidString)"
        UserDefaults.standard.set(generated, forKey: key)
        return generated
    }

    // MARK: - Async operations (the primary API)

    /// Open the control connection (and, after join, the UDP plane).
    /// Returns once the relay-level WebSocket handshake is up; idempotent.
    public func connect() async throws {
        if voice.isConnected() { return }
        try await run(.connect) { [weak self] in self?.voice.connect() }
    }

    /// Connect if needed, then join `roomId` and wait for the join to take.
    /// The room's codec is pinned by its first joiner; this client follows the
    /// relay's ack (see `codec` and `onCodecChanged`).
    public func joinRoom(_ roomId: String) async throws {
        try await connect()
        if voice.isInRoom(), voice.getCurrentRoom() == roomId { return }
        try await run(.join) { [weak self] in self?.voice.joinRoom(roomId) }
    }

    /// Leave the current room; returns immediately when not in one.
    public func leaveRoom() async throws {
        guard voice.getCurrentRoom() != nil else { return }
        try await run(.leave) { [weak self] in self?.voice.leaveRoom() }
    }

    /// Close everything (bye frames, UDP plane, sockets). Idempotent.
    public func disconnect() async {
        await mainFireAndForget { [weak self] in self?.voice.disconnect() }
    }

    /// Start the microphone uplink (gate + codec + transport live behind it).
    /// Requires an active room.
    public func enableMic() async throws {
        if voice.isMicEnabled() { return }
        guard voice.isInRoom() else { throw CallumClientError.notInRoom }
        try await run(.micOn) { [weak self] in self?.voice.enableMic() }
    }

    /// Stop transmitting; playback of peers is unaffected.
    public func disableMic() async throws {
        if !voice.isMicEnabled() { return }
        try await run(.micOff) { [weak self] in self?.voice.disableMic() }
    }

    /// Toggle the mic; returns the new enabled state.
    public func toggleMic() async throws -> Bool {
        if voice.isMicEnabled() {
            try await disableMic()
        } else {
            try await enableMic()
        }
        return voice.isMicEnabled()
    }

    // MARK: - Speaker

    public func enableSpeaker() async { await mainFireAndForget { [weak self] in self?.voice.enableSpeaker() } }
    public func disableSpeaker() async { await mainFireAndForget { [weak self] in self?.voice.disableSpeaker() } }
    public func toggleSpeaker() async -> Bool {
        await callOnMain { [weak self] () -> Bool in self?.voice.toggleSpeaker() ?? false }
    }
    public var isSpeakerEnabled: Bool { voice.isSpeakerEnabled() }

    // MARK: - State (synchronous reads)

    public var state: VoiceClientState { voice.getState() }
    public var isConnected: Bool { voice.isConnected() }
    public var isInRoom: Bool { voice.isInRoom() }
    public var isMicEnabled: Bool { voice.isMicEnabled() }
    public var currentRoom: String? { voice.getCurrentRoom() }
    public var peers: [String] { voice.getPeers() }
    public func isPeerSpeaking(_ peerId: String) -> Bool { voice.isPeerSpeaking(peerId) }

    /// "udp" or "websocket" — which plane actually carries audio right now.
    public var transport: String { voice.getTransport() }
    /// The room's negotiated codec: "opus" or "pcm16". Reflects reality: a
    /// build without libopus reports "pcm16" even when Opus was requested.
    public var codec: String { voice.getAudioCodec() }

    /// Measured round-trip time in microseconds; 0 until the first pong.
    /// This is a per-session measurement against the relay on this device —
    /// the docs' low-latency figures are what this reports, not a promise.
    public var latencyMicros: Int64 { voice.getLatencyMicros() }
    /// Measured round-trip time in milliseconds.
    public var latencyMs: Int { voice.getLatencyMs() }

    /// Take a fresh round-trip sample now (probes also run on a timer in a room).
    public func measureLatency() { voice.measureLatency() }

    /// Snapshot of everything measured this session.
    public func getStats() -> VoiceStats { voice.getStats() }

    /// Why protocol v2 did not fully come up, or nil (e.g. "opus codec not
    /// linked into this build" — never silent).
    public var degradedReason: String? { voice.getDegradedReason() }

    // MARK: - Spatial field

    /// Publish the local position so remote peers can place this stream.
    public func setPosition(x: Float, y: Float, z: Float, gain: Float = 1.0) {
        voice.setPosition(x: x, y: y, z: z, gain: gain)
    }

    /// Rotate the local listener; changes how incoming peer audio pans.
    public func setListenerYaw(radians: Float) { voice.setListenerYaw(radians: radians) }

    /// Place one peer in the local spatial graph directly.
    public func setPeerPosition(peerId: String, x: Float, y: Float, z: Float, gain: Float = 1.0) {
        voice.setPeerPosition(peerId: peerId, x: x, y: y, z: z, gain: gain)
    }

    /// Left/right gains for a source position — for apps mixing themselves.
    public func gainsFor(x: Float, y: Float, z: Float, gain: Float = 1.0) -> SpatialGains {
        return voice.gainsFor(x: x, y: y, z: z, gain: gain)
    }

    /// Toggle the transmit-side noise gate at runtime.
    public func setNoiseGateEnabled(_ enabled: Bool) { voice.setNoiseGateEnabled(enabled) }

    /// The data-plane switch as a checkbox: flip UDP vs WebSocket without
    /// rebuilding the client. Applies on the next join; a live session is not
    /// torn down.
    public func setTransportMode(_ mode: CallumTransportMode) { voice.setTransportMode(mode) }

    /// The mode the next join will run under.
    public var transportMode: CallumTransportMode { voice.getTransportMode() }

    /// Pin the UDP endpoint (host "" / port 0 = relay-advertised values).
    /// Required whenever the control plane is proxied: `callem.cloudfort.ir`
    /// terminates HTTP(S) only, UDP answers on the raw IP `194.62.43.188:1111`.
    public func setUdpEndpointOverride(host: String, port: Int) {
        voice.setUdpEndpointOverride(host: host, port: port)
    }

    /// Microphone RMS (0-1) as last seen by the noise gate.
    public var microphoneLevel: Double { voice.getMicrophoneLevel() }

    // MARK: - External audio I/O (AudioKit / own AVAudioEngine bridge)

    /// Drive capture and playback from the app's own audio graph.
    ///
    /// This is what "AudioKit Compatible" means here: no AudioKit dependency,
    /// no private APIs — just two honest extension points on top of
    /// `AVAudioEngine`, which AudioKit itself is built on:
    ///
    /// 1. Call `attachAudioIO(to:)` with your app's (or AudioKit's) engine:
    ///    the SDK installs its tap on that engine's input node instead of
    ///    starting its own capture engine, and `enableMic()` sends whatever
    ///    that tap sees.
    /// 2. Set `onPeerAudio`: decoded peer PCM is delivered to the callback
    ///    instead of the SDK's internal mixing graph, so the app can play it
    ///    through its own nodes.
    ///
    /// Alternatively skip the tap entirely and push frames yourself with
    /// `pushMicrophoneSamples(_:)`. The SDK never claims a tested AudioKit
    /// integration; it claims the bridge exists (see README).
    public func attachAudioIO(to engine: AVAudioEngine) {
        audio.attach(to: engine)
    }

    /// Remove the tap installed by `attachAudioIO(to:)` and restore the
    /// SDK-managed capture path.
    public func detachAudioIO() {
        audio.detachHostEngine()
    }

    /// Decoded peer PCM (48 kHz mono Int16) routed to the app's mixer instead
    /// of the SDK's internal playback graph while set.
    public var onPeerAudio: ((String, [Int16]) -> Void)? {
        get { audio.externalPlaybackSink }
        set { audio.externalPlaybackSink = newValue }
    }

    /// Push microphone frames captured by the app (any rate-converted source;
    /// the SDK expects the configured mono Int16 rate). Flows through the
    /// noise gate and the negotiated codec exactly like internal capture.
    public func pushMicrophoneSamples(_ samples: [Int16]) {
        audio.pushExternalCapture(samples)
    }

    // MARK: - Callback surface (kept from VoiceClient; async is primary)

    /// Register a delegate for the callback style. Held weakly; remove it with
    /// `removeEventListener(_:)` or let it deallocate.
    public func addEventListener(_ listener: VoiceEventListener) {
        stateLock.lock()
        observers.add(listener)
        stateLock.unlock()
    }

    public func removeEventListener(_ listener: VoiceEventListener) {
        stateLock.lock()
        observers.remove(listener)
        stateLock.unlock()
    }

    /// Release sockets, UDP, timers and audio graph resources.
    public func dispose() {
        audio.detachHostEngine()
        audio.dispose()
        voice.dispose()
    }

    // MARK: - Internals

    /// Run `action` on the main queue (VoiceClient's timers and delegate
    /// dispatch are main-queue bound) and suspend until the matching event,
    /// an error event, or the timeout settles it.
    private func run(_ kind: Pending.Kind, _ action: @escaping () -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let pending = Pending(kind: kind, continuation: continuation)
            stateLock.lock()
            pendings.append(pending)
            stateLock.unlock()

            let timeout = self.operationTimeout
            let work = DispatchWorkItem { [weak self, weak pending] in
                guard let self = self, let pending = pending else { return }
                self.remove(pending)
                pending.settle(.failure(CallumClientError.operationTimedOut(operation: String(describing: kind))))
            }
            pending.timeoutWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)

            DispatchQueue.main.async(execute: action)
        }
    }

    /// Hop to the main queue for a fire-and-observe VoiceClient call. The
    /// delegate events for these operations fire synchronously inside the
    /// call, so the continuation only carries the queue hop, not an event.
    private func mainFireAndForget(_ body: @escaping () -> Void) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                body()
                continuation.resume()
            }
        }
    }

    /// Hop to the main queue for a VoiceClient call whose result we need
    /// immediately (also event-synchronous, so no waiter is needed).
    private func callOnMain<T>(_ body: @escaping () -> T) async -> T {
        await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            DispatchQueue.main.async {
                continuation.resume(returning: body())
            }
        }
    }

    private func remove(_ pending: Pending) {
        stateLock.lock()
        pendings.removeAll { $0 === pending }
        stateLock.unlock()
    }

    /// Success for every waiter of `kind` (the delegate event arrived).
    private func settle(_ kind: Pending.Kind) {
        stateLock.lock()
        let matching = pendings.filter { $0.kind == kind }
        pendings.removeAll { $0.kind == kind }
        stateLock.unlock()
        for pending in matching {
            pending.timeoutWork?.cancel()
            pending.settle(.success(()))
        }
    }

    private func failAll(_ error: CallumClientError) {
        stateLock.lock()
        let all = pendings
        pendings.removeAll()
        stateLock.unlock()
        for pending in all {
            pending.timeoutWork?.cancel()
            pending.settle(.failure(error))
        }
    }

    private func fanOut(_ forward: (VoiceEventListener) -> Void) {
        stateLock.lock()
        let snapshot = observers.allObjects.compactMap { $0 as? VoiceEventListener }
        stateLock.unlock()
        for observer in snapshot { forward(observer) }
    }
}

// MARK: - VoiceEventListener bridge
//
// VoiceClient keeps a single weak listener; this facade owns it, uses the
// events to resolve async waiters, and re-dispatches every event to the
// user-registered observers so the callback style stays fully available.

extension CallumClient: VoiceEventListener {

    public func onConnected() {
        settle(.connect)
        fanOut { $0.onConnected() }
    }

    public func onDisconnected() {
        // disconnect() is fire-and-observe (its event fires synchronously),
        // but a server-side drop must not leave join/mic waiters hanging.
        failAll(.serverRejected(reason: "disconnected"))
        fanOut { $0.onDisconnected() }
    }

    public func onReconnecting(attempt: Int) {
        fanOut { $0.onReconnecting(attempt: attempt) }
    }

    public func onAuthFailed(reason: String) {
        failAll(.serverRejected(reason: reason))
        fanOut { $0.onAuthFailed(reason: reason) }
    }

    public func onRoomJoined(roomId: String) {
        settle(.join)
        fanOut { $0.onRoomJoined(roomId: roomId) }
    }

    public func onRoomLeft(roomId: String) {
        settle(.leave)
        fanOut { $0.onRoomLeft(roomId: roomId) }
    }

    public func onPeerJoined(peerId: String) { fanOut { $0.onPeerJoined(peerId: peerId) } }
    public func onPeerLeft(peerId: String) { fanOut { $0.onPeerLeft(peerId: peerId) } }
    public func onPeerSpeaking(peerId: String) { fanOut { $0.onPeerSpeaking(peerId: peerId) } }
    public func onPeerStopped(peerId: String) { fanOut { $0.onPeerStopped(peerId: peerId) } }

    public func onMicEnabled() {
        settle(.micOn)
        fanOut { $0.onMicEnabled() }
    }

    public func onMicDisabled() {
        settle(.micOff)
        fanOut { $0.onMicDisabled() }
    }

    public func onSpeakerEnabled() { fanOut { $0.onSpeakerEnabled() } }
    public func onSpeakerDisabled() { fanOut { $0.onSpeakerDisabled() } }

    public func onStateChanged(newState: VoiceClientState) {
        fanOut { $0.onStateChanged(newState: newState) }
    }

    public func onTransportDegraded(reason: String) {
        fanOut { $0.onTransportDegraded(reason: reason) }
    }

    public func onCodecChanged(codec: String) {
        fanOut { $0.onCodecChanged(codec: codec) }
    }

    public func onLatencyMeasured(latencyMicros: Int64) {
        fanOut { $0.onLatencyMeasured(latencyMicros: latencyMicros) }
    }

    public func onPeerMoved(peerId: String, x: Float, y: Float, z: Float) {
        fanOut { $0.onPeerMoved(peerId: peerId, x: x, y: y, z: z) }
    }

    /// Any delegate error ends pending async operations: VoiceClient routes
    /// local precondition failures ("Not connected", "Must be in a room") and
    /// transport/auth errors here.
    public func onError(error: Error) {
        failAll(.serverRejected(reason: error.localizedDescription))
        fanOut { $0.onError(error: error) }
    }
}
