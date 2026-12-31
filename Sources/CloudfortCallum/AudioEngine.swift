// Copyright Cloudfort. All Rights Reserved.

import Foundation
import AVFoundation
#if os(iOS)
import UIKit
#endif

/// Audio engine for iOS/macOS using AVAudioEngine.
///
/// Capture: installs a tap on the engine input node and forwards mono Int16
/// frames (converted from the hardware buffer format) to `onAudioCaptured`.
/// Platform echo cancellation / noise suppression / AGC are attached through
/// the iOS 13+ voice-processing APIs on the input node, and the
/// `is...Applied()` getters report what the platform actually attached
/// (read back from the engine, not from what was requested).
///
/// Playback: each remote peer gets its own `AVAudioPlayerNode` feeding an
/// `AVAudioEnvironmentNode` (per-peer 3D position + gain), which mixes into
/// the engine's main mixer. Using a single engine for capture and playback is
/// deliberate: the voice-processing unit uses the engine's own output as its
/// echo reference, so peer audio routed through this graph is cancelled from
/// the microphone signal.
///
/// watchOS: `AVAudioEnvironmentNode` is unavailable there, so the spatial
/// playback graph is compiled out and playback degrades to silence.
public final class AudioEngine {
    private let sampleRate: Int
    private var audioEngine: AVAudioEngine?
    private var inputNode: AVAudioInputNode?

    private var captureRunning = false
    private var playbackRunning = false

    /// Hardware sample rate observed when the capture tap was installed.
    /// Zero until capture has started; callers should prefer this over the
    /// configured rate when configuring codecs.
    private var observedCaptureRate: Double = 0

    // MARK: - Platform effects (honest applied/read-back state)

    private var echoCancellationRequested = true
    private var noiseSuppressionRequested = true
    private var autoGainControlRequested = false

    private var echoCancellationApplied = false
    private var noiseSuppressionApplied = false
    private var autoGainControlApplied = false

    /// Guards capture/playback state and the peer map. Never held across
    /// engine.start()/stop() or when calling createPeerPlayback.
    private let graphLock = NSLock()

    /// Callback for captured audio
    public var onAudioCaptured: (([Int16]) -> Void)?

    /// Callback for errors
    public var onError: ((String) -> Void)?

    /// The host app's own engine whose input node carries the capture tap
    /// (set by `attach(to:)`), or nil when the SDK owns capture.
    private var hostEngine: AVAudioEngine?

    /// Test seam: connection tests turn the microphone on where there is none.
    var usesNoHardware = false

    /// When set, decoded peer PCM is delivered here INSTEAD of the SDK's
    /// internal player/environment graph: the app mixes/plays it itself
    /// (AudioKit nodes, custom render callbacks, ...). This is the honest
    /// half of "AudioKit Compatible" — a PCM bridge, not an AudioKit
    /// dependency (see README).
    public var externalPlaybackSink: ((String, [Int16]) -> Void)?

    public init(sampleRate: Int = 48000) {
        self.sampleRate = sampleRate
    }

    public func getSampleRate() -> Int {
        return sampleRate
    }

    /// Hardware capture rate observed by the input tap, or the configured
    /// rate if capture hasn't started. Codecs should be configured with this.
    public func getCaptureSampleRate() -> Int {
        return observedCaptureRate > 0 ? Int(observedCaptureRate) : sampleRate
    }

    // MARK: - Platform effects configuration

    /// Request platform AEC/NS/AGC. Must be called before `startCapture()`
    /// for the settings to be attached; if capture is already running the
    /// effects are re-attached immediately.
    ///
    /// Honesty note: Apple's iOS 13+ voice-processing unit bundles echo
    /// cancellation and microphone noise suppression into one attachment;
    /// there is no documented independent noise-suppression toggle on this
    /// API surface. `isNoiseSuppressionApplied()` therefore reports "the
    /// voice-processing unit is attached AND noise suppression was
    /// requested", not an independently verified NS stage.
    public func setPlatformEffects(echoCancellation: Bool, noiseSuppression: Bool, autoGainControl: Bool) {
        graphLock.lock()
        echoCancellationRequested = echoCancellation
        noiseSuppressionRequested = noiseSuppression
        autoGainControlRequested = autoGainControl
        let running = captureRunning
        let engine = audioEngine
        graphLock.unlock()

        if running, let engine = engine {
            attachPlatformEffects(to: engine)
        }
    }

    /// True when the platform actually attached echo cancellation (read back
    /// from `AVAudioIONode.isVoiceProcessingEnabled`).
    public func isEchoCancellationApplied() -> Bool { return echoCancellationApplied }

    /// True when the platform's voice-processing unit (which carries
    /// microphone noise suppression) is attached and NS was requested.
    public func isNoiseSuppressionApplied() -> Bool { return noiseSuppressionApplied }

    /// True when automatic gain control is active on the uplink (read back
    /// from `AVAudioInputNode.isVoiceProcessingAGCEnabled`).
    public func isAutoGainControlApplied() -> Bool { return autoGainControlApplied }

    #if !os(watchOS)
    private func attachPlatformEffects(to engine: AVAudioEngine) {
        let input = engine.inputNode
        var vpApplied = false
        if echoCancellationRequested || noiseSuppressionRequested {
            do {
                try input.setVoiceProcessingEnabled(true)
                vpApplied = input.isVoiceProcessingEnabled
            } catch {
                vpApplied = false
                onError?("Voice processing (AEC/NS) unavailable: \(error.localizedDescription)")
            }
        } else {
            try? input.setVoiceProcessingEnabled(false)
        }

        if autoGainControlRequested {
            // Read back below, so a silent no-op still reports AGC as not applied.
            input.isVoiceProcessingAGCEnabled = true
        } else {
            input.isVoiceProcessingAGCEnabled = false
        }

        graphLock.lock()
        echoCancellationApplied = vpApplied && echoCancellationRequested
        noiseSuppressionApplied = vpApplied && noiseSuppressionRequested
        autoGainControlApplied = input.isVoiceProcessingAGCEnabled && autoGainControlRequested
        graphLock.unlock()
    }
    #else
    private func attachPlatformEffects(to engine: AVAudioEngine) {
        // watchOS: AVAudioInputNode voice processing is unavailable.
        echoCancellationApplied = false
        noiseSuppressionApplied = false
        autoGainControlApplied = false
    }
    #endif

    // MARK: - Capture

    /// Start capturing audio from microphone. When a host engine was attached
    /// via `attach(to:)`, no SDK-owned capture graph is started: the tap on
    /// the host engine's input node already feeds `onAudioCaptured`.
    /// Returns false when capture could not start; `onError` says why.
    @discardableResult
    public func startCapture() -> Bool {
        graphLock.lock()
        if captureRunning { graphLock.unlock(); return true }
        if hostEngine != nil || usesNoHardware {
            captureRunning = true
            graphLock.unlock()
            return true
        }
        graphLock.unlock()

        #if os(iOS) || os(visionOS)
        let session = AVAudioSession.sharedInstance()
        // visionOS does not need (and this build cannot verify) the Bluetooth
        // route options; keep them on iOS where the port routing is proven.
        #if os(iOS)
        let options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetooth]
        #else
        let options: AVAudioSession.CategoryOptions = []
        #endif
        do {
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: options)
            try session.setActive(true)
        } catch {
            onError?("Failed to configure audio session: \(error.localizedDescription)")
            return false
        }
        #endif

        let engine: AVAudioEngine
        graphLock.lock()
        if let existing = audioEngine {
            engine = existing
        } else {
            engine = AVAudioEngine()
            audioEngine = engine
        }
        graphLock.unlock()

        inputNode = engine.inputNode

        // Attach platform effects BEFORE reading the input format: enabling
        // voice processing can change the formats the node reports.
        attachPlatformEffects(to: engine)

        let inputFormat = engine.inputNode.outputFormat(forBus: 0)
        // Installing a tap with an empty format raises an exception that Swift cannot catch.
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            onError?("No microphone is available")
            return false
        }
        graphLock.lock()
        observedCaptureRate = inputFormat.sampleRate
        graphLock.unlock()

        engine.inputNode.installTap(onBus: 0, bufferSize: AVAudioFrameCount(max(sampleRate / 50, 240)), format: inputFormat) { [weak self] buffer, time in
            guard let self = self else { return }
            let samples = self.bufferToSamples(buffer)
            if !samples.isEmpty {
                self.onAudioCaptured?(samples)
            }
        }

        do {
            if engine.isRunning { engine.stop() }
            try engine.start()
            graphLock.lock()
            captureRunning = true
            #if !os(watchOS)
            let players = peerPlayback.values.map { $0.player }
            #else
            let players: [AVAudioPlayerNode] = []
            #endif
            graphLock.unlock()
            for player in players { player.play() }
            return true
        } catch {
            engine.inputNode.removeTap(onBus: 0)
            onError?("Failed to start audio engine: \(error.localizedDescription)")
            return false
        }
    }

    /// Stop capturing audio
    public func stopCapture() {
        graphLock.lock()
        if !captureRunning { graphLock.unlock(); return }
        captureRunning = false
        echoCancellationApplied = false
        noiseSuppressionApplied = false
        autoGainControlApplied = false
        let engine = audioEngine
        graphLock.unlock()

        engine?.inputNode.removeTap(onBus: 0)
        // Keep the engine running if playback still needs it.
        graphLock.lock()
        let keepRunning = playbackRunning
        graphLock.unlock()
        if !keepRunning {
            engine?.stop()
        }
    }

    // MARK: - Host-engine bridge (AudioKit / custom graphs)

    /// Install the capture tap on the app's own `AVAudioEngine` (AudioKit
    /// manages its graph on top of exactly this class) instead of the SDK
    /// starting its own. Captured mono Int16 frames flow through
    /// `onAudioCaptured`, i.e. through the same noise gate and codec path as
    /// SDK-owned capture. The host engine keeps owning its lifecycle and
    /// audio-session configuration; the SDK only adds/removes the tap on bus
    /// 0 of the input node.
    public func attach(to engine: AVAudioEngine) {
        detachHostEngine()

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            onError?("Host engine input node has no usable format yet; configure/start the host engine before attaching")
            return
        }

        graphLock.lock()
        hostEngine = engine
        observedCaptureRate = format.sampleRate
        graphLock.unlock()

        let bufferSize = AVAudioFrameCount(max(Int(format.sampleRate / 50), 240))
        input.installTap(onBus: 0, bufferSize: bufferSize, format: format) { [weak self] buffer, _ in
            guard let self = self else { return }
            let samples = self.bufferToSamples(buffer)
            if !samples.isEmpty {
                self.onAudioCaptured?(samples)
            }
        }
    }

    /// Remove the tap installed by `attach(to:)` and return to SDK-owned
    /// capture. Safe to call when nothing was attached.
    public func detachHostEngine() {
        graphLock.lock()
        let engine = hostEngine
        hostEngine = nil
        graphLock.unlock()
        engine?.inputNode.removeTap(onBus: 0)
    }

    /// True while capture rides a host-attached engine instead of the SDK's.
    public func isUsingHostEngine() -> Bool {
        graphLock.lock()
        defer { graphLock.unlock() }
        return hostEngine != nil
    }

    /// Push a mono Int16 frame captured by the app itself (no tap at all —
    /// e.g. samples rendered out of an AudioKit node). Routed exactly like
    /// internal capture: gate, codec, transport.
    public func pushExternalCapture(_ samples: [Int16]) {
        guard !samples.isEmpty else { return }
        onAudioCaptured?(samples)
    }

    // MARK: - Playback

    /// Enable playback of remote peer audio.
    public func startPlayback() {
        graphLock.lock()
        playbackRunning = true
        graphLock.unlock()
    }

    /// Stop playback and tear down the per-peer nodes.
    public func stopPlayback() {
        graphLock.lock()
        playbackRunning = false
        graphLock.unlock()
        clearPeers()
        graphLock.lock()
        let engine = audioEngine
        let running = captureRunning
        graphLock.unlock()
        if !running {
            engine?.stop()
        }
    }

    #if !os(watchOS)

    // MARK: - Spatial playback graph (iOS/macOS/tvOS; watchOS has no AVAudioEnvironmentNode)

    private class PeerPlayback {
        let player: AVAudioPlayerNode
        let environment: AVAudioEnvironmentNode
        var pendingFrames: Int = 0

        init(player: AVAudioPlayerNode, environment: AVAudioEnvironmentNode) {
            self.player = player
            self.environment = environment
        }
    }

    private var peerPlayback: [String: PeerPlayback] = [:]

    private var monoFormat: AVAudioFormat?
    private var stereoFormat: AVAudioFormat?

    /// Playback latency guard: once more than half a second of audio is
    /// queued for a peer (slow consumer / stall), the node is flushed.
    private var maxPendingFrames: Int { max(sampleRate / 2, 480) }

    /// Spatial field distances applied to each peer's environment node
    /// (mirrors `SpatialField`). Defaults match `VoiceConfig.spatialMinDistance`
    /// and `VoiceConfig.spatialMaxDistance`.
    private var spatialMinDistance: Float = 1.0
    private var spatialMaxDistance: Float = 60.0
    private var listenerX: Float = 0
    private var listenerY: Float = 0
    private var listenerZ: Float = 0
    private var listenerYawRadians: Float = 0

    /// Configure the spatial field distances applied to each peer's
    /// environment node.
    public func configureSpatial(min: Float, max: Float) {
        graphLock.lock()
        spatialMinDistance = Swift.max(0.0001, min)
        spatialMaxDistance = Swift.max(spatialMinDistance + 0.0001, max)
        let environments = peerPlayback.values.map { $0.environment }
        graphLock.unlock()
        for env in environments {
            applySpatialParameters(to: env)
        }
    }

    /// Set the listener (local user) position in the playback spatial graph.
    public func setListenerPosition(x: Float, y: Float, z: Float) {
        graphLock.lock()
        listenerX = x
        listenerY = y
        listenerZ = z
        let environments = peerPlayback.values.map { $0.environment }
        graphLock.unlock()
        for env in environments {
            env.listenerPosition = AVAudio3DPoint(x: x, y: y, z: z)
        }
    }

    /// Set the listener yaw (radians around +Y) for the playback spatial graph.
    public func setListenerYaw(radians: Float) {
        graphLock.lock()
        listenerYawRadians = radians
        let environments = peerPlayback.values.map { $0.environment }
        graphLock.unlock()
        for env in environments {
            env.listenerVectorOrientation = AudioEngine.orientation(yaw: radians)
        }
    }

    /// Position a peer in the spatial playback graph and set its gain.
    /// `gain` maps onto the player node volume (0.0 ... 2.0).
    public func setPeerPosition(peerId: String, x: Float, y: Float, z: Float, gain: Float) {
        graphLock.lock()
        var peer = peerPlayback[peerId]
        let mayCreate = peer == nil && playbackRunning
        graphLock.unlock()

        if mayCreate {
            // Create lazily so positions received before first audio still apply.
            peer = createPeerPlayback(peerId: peerId)
        }

        guard let peer = peer else { return }
        // The environment spatializes its inputs, so the source position belongs to the player.
        peer.player.position = AVAudio3DPoint(x: x, y: y, z: z)
        peer.player.volume = min(max(gain, 0.0), 2.0)
    }

    /// Schedule decoded PCM from a remote peer for spatial playback — or, when
    /// `externalPlaybackSink` is set, hand the raw PCM to the app instead and
    /// leave the internal graph alone.
    public func enqueuePeerAudio(peerId: String, samples: [Int16]) {
        guard !samples.isEmpty else { return }
        graphLock.lock()
        if !playbackRunning { graphLock.unlock(); return }
        let sink = externalPlaybackSink
        var peer = peerPlayback[peerId]
        graphLock.unlock()
        if let sink = sink {
            sink(peerId, samples)
            return
        }
        if peer == nil {
            peer = createPeerPlayback(peerId: peerId)
        }
        guard let peer = peer else { return }

        let format = playbackFormat()
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        guard let channel = buffer.floatChannelData?[0] else { return }
        for i in 0..<samples.count {
            channel[i] = Float(samples[i]) / 32768.0
        }

        graphLock.lock()
        if peer.pendingFrames > maxPendingFrames {
            // Drift guard: more than half a second queued -> flush this peer.
            peer.player.stop()
            peer.pendingFrames = 0
            peer.player.play()
        }
        peer.pendingFrames += samples.count
        graphLock.unlock()

        peer.player.scheduleBuffer(buffer, at: nil, options: [], completionHandler: { [weak self, weak peer] in
            guard let self = self, let peer = peer else { return }
            self.graphLock.lock()
            peer.pendingFrames = max(0, peer.pendingFrames - samples.count)
            self.graphLock.unlock()
        })
    }

    /// Remove a peer's playback nodes and buffers.
    public func removePeer(peerId: String) {
        graphLock.lock()
        let peer = peerPlayback.removeValue(forKey: peerId)
        let engine = audioEngine
        graphLock.unlock()

        guard let peer = peer, let engine = engine else { return }
        peer.player.stop()
        engine.detach(peer.environment)
        engine.detach(peer.player)
    }

    /// Clear all peer playback state.
    public func clearPeers() {
        graphLock.lock()
        let ids = Array(peerPlayback.keys)
        graphLock.unlock()
        for id in ids {
            removePeer(peerId: id)
        }
    }

    private func playbackFormat() -> AVAudioFormat {
        graphLock.lock()
        if let monoFormat = monoFormat { graphLock.unlock(); return monoFormat }
        graphLock.unlock()
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 1)!
        graphLock.lock()
        monoFormat = format
        graphLock.unlock()
        return format
    }

    private func stereoPlaybackFormat() -> AVAudioFormat {
        graphLock.lock()
        if let stereoFormat = stereoFormat { graphLock.unlock(); return stereoFormat }
        graphLock.unlock()
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 2)!
        graphLock.lock()
        stereoFormat = format
        graphLock.unlock()
        return format
    }

    private func applySpatialParameters(to env: AVAudioEnvironmentNode) {
        env.distanceAttenuationParameters.distanceAttenuationModel = .inverse
        env.distanceAttenuationParameters.referenceDistance = spatialMinDistance
        env.distanceAttenuationParameters.maximumDistance = spatialMaxDistance
        env.distanceAttenuationParameters.rolloffFactor = 1.0
        env.reverbParameters.enable = false
        env.listenerPosition = AVAudio3DPoint(x: listenerX, y: listenerY, z: listenerZ)
        env.listenerVectorOrientation = AudioEngine.orientation(yaw: listenerYawRadians)
    }

    /// Yaw 0 looks down +Z, as in `SpatialField`.
    private static func orientation(yaw: Float) -> AVAudio3DVectorOrientation {
        return AVAudio3DVectorOrientation(forward: AVAudio3DVector(x: sin(yaw), y: 0, z: cos(yaw)),
                                          up: AVAudio3DVector(x: 0, y: 1, z: 0))
    }

    /// Attaches a player+environment pair for a peer. Caller must NOT hold
    /// graphLock. Ensures the shared engine is running and (re)starts the
    /// player.
    private func createPeerPlayback(peerId: String) -> PeerPlayback? {
        graphLock.lock()
        if let existing = peerPlayback[peerId] { graphLock.unlock(); return existing }
        var engine = audioEngine
        if engine == nil {
            engine = AVAudioEngine()
            audioEngine = engine
        }
        guard let engine = engine else { graphLock.unlock(); return nil }

        let player = AVAudioPlayerNode()
        let environment = AVAudioEnvironmentNode()
        player.renderingAlgorithm = .equalPowerPanning
        engine.attach(player)
        engine.attach(environment)
        applySpatialParameters(to: environment)

        let peer = PeerPlayback(player: player, environment: environment)
        peerPlayback[peerId] = peer
        let shouldRun = captureRunning || playbackRunning
        graphLock.unlock()

        engine.connect(player, to: environment, format: playbackFormat())
        engine.connect(environment, to: engine.mainMixerNode, format: stereoPlaybackFormat())

        if shouldRun {
            if !engine.isRunning {
                do {
                    try engine.start()
                } catch {
                    onError?("Failed to start playback engine: \(error.localizedDescription)")
                    return nil
                }
            }
            player.play()
        }
        return peer
    }

    #else

    // watchOS: AVAudioEnvironmentNode is unavailable; internal spatial
    // playback is a no-op so the public API surface stays source-compatible,
    // but an app-supplied `externalPlaybackSink` still receives peer PCM.

    public func configureSpatial(min: Float, max: Float) {}
    public func setListenerPosition(x: Float, y: Float, z: Float) {}
    public func setListenerYaw(radians: Float) {}
    public func setPeerPosition(peerId: String, x: Float, y: Float, z: Float, gain: Float) {}
    public func enqueuePeerAudio(peerId: String, samples: [Int16]) {
        graphLock.lock()
        let sink = externalPlaybackSink
        let running = playbackRunning
        graphLock.unlock()
        if running, !samples.isEmpty { sink?(peerId, samples) }
    }
    public func removePeer(peerId: String) {}
    public func clearPeers() {}

    #endif

    /// Set master playback volume (0.0 to 2.0)
    public func setPlaybackVolume(_ volume: Float) {
        let v = min(max(volume, 0.0), 2.0)
        graphLock.lock()
        let engine = audioEngine
        graphLock.unlock()
        engine?.mainMixerNode.outputVolume = v
    }

    /// Route audio to speaker or earpiece
    public func setSpeakerphoneOn(_ on: Bool) {
        #if os(iOS)
        do {
            let session = AVAudioSession.sharedInstance()
            try session.overrideOutputAudioPort(on ? .speaker : .none)
        } catch {
            onError?("Failed to set speakerphone: \(error.localizedDescription)")
        }
        #endif
    }

    /// Keep screen awake
    public func keepScreenAwake() {
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = true
        #endif
    }

    /// Release screen awake
    public func releaseScreenAwake() {
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = false
        #endif
    }

    /// Dispose and release all resources
    public func dispose() {
        detachHostEngine()
        stopCapture()
        stopPlayback()
        releaseScreenAwake()
        clearPeers()

        graphLock.lock()
        let engine = audioEngine
        audioEngine = nil
        inputNode = nil
        graphLock.unlock()
        engine?.stop()

        #if os(iOS) || os(visionOS)
        try? AVAudioSession.sharedInstance().setActive(false)
        #endif
    }

    // MARK: - Private helpers

    private func bufferToSamples(_ buffer: AVAudioPCMBuffer) -> [Int16] {
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return [] }

        // Hardware input is usually Float32; int16ChannelData only exists when
        // the tap format is actually Int16.
        if let channelData = buffer.int16ChannelData {
            let pointer = channelData[0]
            return Array(UnsafeBufferPointer(start: pointer, count: frameLength))
        }
        guard let channels = buffer.floatChannelData else { return [] }
        let channelCount = Int(buffer.format.channelCount)
        var out = [Int16](repeating: 0, count: frameLength)
        if channelCount <= 1 {
            let ch = channels[0]
            for i in 0..<frameLength {
                out[i] = clampToInt16(ch[i])
            }
        } else {
            // Downmix to mono by averaging channels.
            for i in 0..<frameLength {
                var sum: Float = 0
                for c in 0..<channelCount {
                    sum += channels[c][i]
                }
                out[i] = clampToInt16(sum / Float(channelCount))
            }
        }
        return out
    }

    private func clampToInt16(_ value: Float) -> Int16 {
        if value >= 1.0 { return Int16.max }
        if value <= -1.0 { return Int16.min }
        return Int16((value * 32767.0).rounded())
    }
}

