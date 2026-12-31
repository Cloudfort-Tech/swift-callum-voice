// Copyright Cloudfort. All Rights Reserved.

import Foundation

/// Cross-platform voice-chat client for iOS/macOS. Call it from the main thread;
/// connection events are handled there too.
public class VoiceClient {
    private static let speakingThresholdCheckSeconds = 0.08
    private static let speakingRmsThreshold = 0.012
    private static let peerRingCapacity = 96000

    private var config: VoiceConfig
    private var audio: AudioEngine
    private weak var listener: VoiceEventListener?

    /// Protocol v2 data plane (Opus/PCM-in-v2 over UDP, WebSocket fallback).
    /// Nil when `config.useProtocolV2` is false; then the legacy path runs.
    private var channel: VoiceChannelV2?

    private var webSocket: URLSessionWebSocketTask?
    private var urlSession: URLSession?
    private var state: VoiceClientState = .disconnected
    private var currentRoom: String?
    private var micEnabled = false
    // AudioEngine configures the session with .defaultToSpeaker, so a fresh call is audible on
    // the loudspeaker and the client has to say so: a false default made isSpeakerEnabled
    // contradict what the user hears, and the first toggleSpeaker() enabled a route the phone
    // was already on.
    private var speakerEnabled = true
    private var reconnectAttempts = 0
    /// True from the first successful connect until `disconnect()`: a drop is unexpected.
    private var mayReconnect = false
    private var reconnectWork: DispatchWorkItem?
    /// Tells the current socket from the ones it replaced; their late events are ignored.
    private var connectionId = 0
    private let connectionLock = NSLock()
    private var prevRoom: String?
    private var prevMicEnabled = false

    private var peers: [String: PeerState] = [:]
    private let peersLock = NSLock()
    private var speakingTimer: Timer?
    private var latencyTimer: Timer?

    private var degradedReason: String?
    private var lastReportedLatencyMicros: Int64 = 0

    /// Peer state for speaking detection
    private class PeerState {
        let peerId: String
        var isSpeaking = false
        var rmsLevel: Double = 0.0
        private var ring: [Int16]
        private var writePos = 0
        private var length = 0
        private let lock = NSLock()

        init(peerId: String) {
            self.peerId = peerId
            self.ring = [Int16](repeating: 0, count: VoiceClient.peerRingCapacity)
        }

        func enqueue(_ samples: [Int16]) {
            lock.lock()
            defer { lock.unlock() }

            if length + samples.count > ring.count {
                let drop = length + samples.count - ring.count
                length -= drop
            }

            for i in 0..<samples.count {
                ring[(writePos + i) % ring.count] = samples[i]
            }
            writePos = (writePos + samples.count) % ring.count
            length += samples.count
        }

        func computeRms() -> Double {
            lock.lock()
            defer { lock.unlock() }

            let count = min(length, 480)
            if count == 0 { return 0.0 }

            var sum = 0.0
            let start = (writePos - count + ring.count) % ring.count
            for i in 0..<count {
                let v = Double(ring[(start + i) % ring.count]) / 32768.0
                sum += v * v
            }
            return sqrt(sum / Double(count))
        }

        func clear() {
            lock.lock()
            defer { lock.unlock() }
            writePos = 0
            length = 0
            isSpeaking = false
            rmsLevel = 0.0
        }
    }

    public init(config: VoiceConfig, audio: AudioEngine) {
        self.config = config
        self.audio = audio

        if config.useProtocolV2 {
            channel = VoiceChannelV2(config: config, control: self, listener: self)
            channel?.onPeersCleared = { [weak self] in
                // A room codec flip invalidates every decode stream.
                self?.audio.clearPeers()
            }
            audio.configureSpatial(min: config.spatialMinDistance, max: config.spatialMaxDistance)
        }
        audio.setPlatformEffects(echoCancellation: config.echoCancellation,
                                 noiseSuppression: config.noiseSuppression,
                                 autoGainControl: config.autoGainControl)

        audio.onAudioCaptured = { [weak self] samples in
            self?.onAudioCaptured(samples: samples)
        }

        audio.onError = { [weak self] message in
            self?.raiseError(NSError(domain: "AudioEngine", code: -1, userInfo: [NSLocalizedDescriptionKey: message]))
        }
    }

    /// Set event listener
    public func setListener(_ listener: VoiceEventListener?) {
        self.listener = listener
    }

    /// Get current state
    public func getState() -> VoiceClientState {
        return state
    }

    /// Check if connected
    public func isConnected() -> Bool {
        return state == .connected || state == .inRoom
    }

    /// Check if in room
    public func isInRoom() -> Bool {
        return state == .inRoom
    }

    /// Check if mic is enabled
    public func isMicEnabled() -> Bool {
        return micEnabled
    }

    /// Check if speaker is enabled
    public func isSpeakerEnabled() -> Bool {
        return speakerEnabled
    }

    /// Get current room
    public func getCurrentRoom() -> String? {
        return currentRoom
    }

    /// Get peers
    public func getPeers() -> [String] {
        peersLock.lock()
        defer { peersLock.unlock() }
        return Array(peers.keys)
    }

    // MARK: - Protocol v2 surface

    /// "udp" when the authenticated UDP data plane carries audio, else
    /// "websocket". Falls back to the legacy transport name when v2 is off.
    public func getTransport() -> String {
        return channel?.transportName ?? "websocket"
    }

    public func isUsingUdp() -> Bool {
        return channel?.hasUdp ?? false
    }

    /// The transport mode currently configured for the next join.
    public func getTransportMode() -> CallumTransportMode {
        return config.transportMode
    }

    /// Flip the UDP-vs-WebSocket data plane at runtime. Applies on the next
    /// join; a live session is left intact (its bound plane keeps carrying
    /// audio until leave/disconnect). `auto` binds on a relay `udp_token`,
    /// `webSocket` never opens a UDP socket, `udp` requires the plane and
    /// reports a failed establishment loudly instead of degrading silently.
    public func setTransportMode(_ mode: CallumTransportMode) {
        config.transportMode = mode
        channel?.setTransportMode(mode)
    }

    /// Pin the UDP endpoint independently of the advertised one (empty host /
    /// zero port = advertised value). The hosted control plane is behind a
    /// domain/reverse proxy (`callem.cloudfort.ir`) while UDP only answers on
    /// a raw public IP (`194.62.43.188:1111`); an HTTP reverse proxy cannot
    /// carry UDP, so the two must be settable apart. Applies to the next bind.
    public func setUdpEndpointOverride(host: String, port: Int) {
        config.udpHostOverride = host
        config.udpPortOverride = port
        channel?.setUdpEndpointOverride(host: host, port: port)
    }

    /// The codec pinned for the current room ("opus" or "pcm16").
    public func getAudioCodec() -> String {
        return channel?.codecName ?? "pcm16"
    }

    /// Measured round-trip time in microseconds; 0 until the first pong.
    /// Measured against the relay on this device, not modelled. The channel
    /// keeps nanoseconds; this converts (a previous 1e3 unit slip lived here).
    public func getLatencyMicros() -> Int64 {
        return (channel?.latencyNanos ?? 0) / 1000
    }

    /// Measured round-trip time in milliseconds.
    public func getLatencyMs() -> Int {
        return Int(getLatencyMicros() / 1000)
    }

    /// Microphone RMS level (0-1) as last seen by the noise gate.
    public func getMicrophoneLevel() -> Double {
        return channel?.gate.lastLevel ?? 0
    }

    /// Why protocol v2 did not fully come up, or nil.
    public func getDegradedReason() -> String? {
        return degradedReason
    }

    /// Toggle the transmit-side noise gate at runtime.
    public func setNoiseGateEnabled(_ enabled: Bool) {
        channel?.gate.isEnabled = enabled
    }

    /// Publish the local user's position in the room's spatial field, so
    /// remote peers can place this stream. `gain` scales the source level.
    public func setPosition(x: Float, y: Float, z: Float) {
        setPosition(x: x, y: y, z: z, gain: 1.0)
    }

    public func setPosition(x: Float, y: Float, z: Float, gain: Float) {
        channel?.publishPosition(x, y, z, gain)
        audio.setListenerPosition(x: x, y: y, z: z)
    }

    /// Rotate the local listener; changes how incoming peer audio pans.
    public func setListenerYaw(radians: Float) {
        audio.setListenerYaw(radians: radians)
    }

    /// Place a specific peer in the local spatial playback graph directly
    /// (per-peer `AVAudioEnvironmentNode` position + gain), bypassing wire
    /// positions. `gain` maps onto the player volume (0.0 - 2.0).
    public func setPeerPosition(peerId: String, x: Float, y: Float, z: Float, gain: Float) {
        audio.setPeerPosition(peerId: peerId, x: x, y: y, z: z, gain: gain)
    }

    /// Left/right gain pair for a source at (x, y, z) in the field maintained
    /// by this client — for apps that mix audio themselves.
    public func gainsFor(x: Float, y: Float, z: Float, gain: Float) -> SpatialGains {
        return channel?.gainsFor(x, y, z, gain) ?? SpatialGains(left: 1, right: 1, distance: 0)
    }

    /// Take a round-trip measurement now (also runs on a timer after join).
    public func measureLatency() {
        channel?.measureLatency()
    }

    /// Snapshot of everything this client has measured this session.
    public func getStats() -> VoiceStats {
        var stats = VoiceStats()
        stats.state = state
        stats.room = currentRoom
        stats.peers = getPeers().count
        stats.micEnabled = micEnabled
        stats.speakerEnabled = speakerEnabled
        stats.transport = getTransport()
        stats.codec = getAudioCodec()
        stats.latencyMicros = getLatencyMicros()
        stats.microphoneLevel = getMicrophoneLevel()
        stats.degradedReason = degradedReason
        stats.protocolV2 = channel?.isActive ?? false
        stats.audioFramesReceived = channel?.getAudioFramesReceived() ?? 0
        stats.packetsLost = channel?.getPacketsLost() ?? 0
        stats.framesConcealed = channel?.getConcealedFrames() ?? 0
        stats.framesEncoded = channel?.getFramesEncoded() ?? 0
        stats.bytesTransmitted = channel?.getBytesOut() ?? 0
        stats.inbandFec = channel?.usingInbandFec() ?? false
        stats.echoCancellationRequested = config.echoCancellation
        stats.noiseSuppressionRequested = config.noiseSuppression
        stats.autoGainControlRequested = config.autoGainControl
        stats.echoCancellationApplied = audio.isEchoCancellationApplied()
        stats.noiseSuppressionApplied = audio.isNoiseSuppressionApplied()
        stats.autoGainControlApplied = audio.isAutoGainControlApplied()
        return stats
    }

    /// Connect to server. While a reconnect is pending this tries again at once.
    public func connect() {
        if isConnected() || state == .connecting { return }
        reconnectWork?.cancel()
        reconnectWork = nil
        if state != .reconnecting {
            reconnectAttempts = 0
            mayReconnect = false
            prevRoom = nil
            prevMicEnabled = false
        }
        openSocket()
    }

    private func openSocket() {
        setState(.connecting)

        let scheme = (config.useTls ?? VoiceConfig.defaultsToTls(config.server)) ? "wss" : "ws"
        var urlString = "\(scheme)://\(config.server)/ws?room=__lobby__&peer=\(queryValue(config.peerId))&api_key=\(queryValue(config.apiKey))"
        if let channel = channel {
            // Announce v2 on the handshake so the relay offers the UDP plane.
            urlString += channel.queryParams()
        }

        guard let url = URL(string: urlString) else {
            setState(.disconnected)
            raiseError(NSError(domain: "VoiceClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid URL"]))
            return
        }

        let id = nextConnectionId()
        let events = SocketEvents(
            onOpen: { [weak self] in
                DispatchQueue.main.async { self?.handleOpen(id) }
            },
            onEnd: { [weak self] error, refusal in
                DispatchQueue.main.async { self?.handleEnd(id, error: error, refusal: refusal) }
            })
        let session = URLSession(configuration: .default, delegate: events, delegateQueue: nil)
        let socket = session.webSocketTask(with: url)
        socket.maximumMessageSize = 1 << 20
        urlSession = session
        webSocket = socket
        socket.resume()
        receiveMessage(from: socket, id: id)
    }

    /// Escapes everything that has a meaning in a query, `&` and `+` included.
    private func queryValue(_ value: String) -> String {
        var allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    /// Disconnect from server
    public func disconnect() {
        stopReconnecting()
        cleanup()
        setState(.disconnected)
        listener?.onDisconnected()
    }

    private func stopReconnecting() {
        reconnectWork?.cancel()
        reconnectWork = nil
        mayReconnect = false
        prevRoom = nil
        prevMicEnabled = false
    }

    /// Join a room
    public func joinRoom(_ roomId: String) {
        guard isConnected() else {
            raiseError(NSError(domain: "VoiceClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "Not connected"]))
            return
        }

        // The join itself moves this peer on the relay, so no separate leave is sent.
        exitRoom()

        degradedReason = nil
        audio.startPlayback()

        if let channel = channel {
            channel.setRoom(roomId)
            channel.clearPeers()
        }

        var joinObj: [String: Any] = [
            "type": "join",
            "room": roomId,
            "peer": config.peerId,
            "sampleRate": audio.getSampleRate()
        ]
        if let channel = channel {
            joinObj["proto"] = 2
            joinObj["codec"] = channel.wantedCodecName
            joinObj["frame_ms"] = config.opusFrameMilliseconds
            joinObj["spatial"] = config.enableSpatialAudio
        }

        peersLock.lock()
        currentRoom = roomId
        peersLock.unlock()
        setState(.inRoom)

        if let jsonData = try? JSONSerialization.data(withJSONObject: joinObj),
           let jsonString = String(data: jsonData, encoding: .utf8) {
            sendText(jsonString)
        }

        // Declares v2 intent: the relay pins the room codec and issues a UDP token.
        channel?.announce()

        // Start speaking detection timer
        speakingTimer?.invalidate()
        let timer = Timer(timeInterval: VoiceClient.speakingThresholdCheckSeconds, repeats: true) { [weak self] _ in
            self?.checkSpeaking()
        }
        speakingTimer = timer
        RunLoop.main.add(timer, forMode: .common)

        startLatencyProbes()

        listener?.onRoomJoined(roomId: roomId)
    }

    /// Leave current room
    public func leaveRoom() {
        guard currentRoom != nil else { return }
        // Without this the relay keeps the seat and goes on sending the room's audio.
        sendText("{\"type\":\"leave\"}")
        exitRoom()
    }

    /// Leaves the room on this device only.
    private func exitRoom() {
        guard let room = currentRoom else { return }

        stopMic()
        speakingTimer?.invalidate()
        speakingTimer = nil
        stopLatencyProbes()

        peersLock.lock()
        currentRoom = nil
        let peerIds = Array(peers.keys)
        peers.removeAll()
        peersLock.unlock()

        for peerId in peerIds {
            listener?.onPeerLeft(peerId: peerId)
        }

        channel?.deactivate()
        channel?.clearPeers()
        audio.clearPeers()
        audio.stopPlayback()

        setState(.connected)
        listener?.onRoomLeft(roomId: room)
    }

    /// Enable microphone
    public func enableMic() {
        guard !micEnabled else { return }
        guard state == .inRoom else {
            raiseError(NSError(domain: "VoiceClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "Must be in a room to enable mic"]))
            return
        }

        guard audio.startCapture() else { return } // the engine reported why
        micEnabled = true
        listener?.onMicEnabled()
    }

    /// Disable microphone
    public func disableMic() {
        guard micEnabled else { return }
        audio.stopCapture()
        micEnabled = false
        listener?.onMicDisabled()
    }

    /// Toggle microphone
    public func toggleMic() -> Bool {
        if micEnabled {
            disableMic()
            return false
        } else {
            enableMic()
            return true
        }
    }

    /// Enable speaker
    public func enableSpeaker() {
        guard !speakerEnabled else { return }
        speakerEnabled = true
        audio.setSpeakerphoneOn(true)
        listener?.onSpeakerEnabled()
    }

    /// Disable speaker
    public func disableSpeaker() {
        guard speakerEnabled else { return }
        speakerEnabled = false
        audio.setSpeakerphoneOn(false)
        listener?.onSpeakerDisabled()
    }

    /// Toggle speaker
    public func toggleSpeaker() -> Bool {
        if speakerEnabled {
            disableSpeaker()
            return false
        } else {
            enableSpeaker()
            return true
        }
    }

    /// Check if peer is speaking
    public func isPeerSpeaking(_ peerId: String) -> Bool {
        peersLock.lock()
        defer { peersLock.unlock() }
        return peers[peerId]?.isSpeaking ?? false
    }

    /// Dispose and cleanup
    public func dispose() {
        stopReconnecting()
        cleanup()
        channel?.dispose()
        audio.dispose()
    }

    // MARK: - Private Methods

    private func nextConnectionId() -> Int {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        connectionId += 1
        return connectionId
    }

    private func isCurrent(_ id: Int) -> Bool {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        return id == connectionId
    }

    private func handleOpen(_ id: Int) {
        guard isCurrent(id), state == .connecting else { return }
        reconnectAttempts = 0
        mayReconnect = true
        let room = prevRoom
        let restoreMic = prevMicEnabled
        prevRoom = nil
        prevMicEnabled = false

        setState(.connected)
        listener?.onConnected()

        // The app may have joined a room, or disconnected, in onConnected.
        guard let room = room, isCurrent(id), state == .connected else { return }
        joinRoom(room)
        if restoreMic {
            enableMic()
        }
    }

    /// The socket closed, broke, or never opened. Runs once for each socket.
    private func handleEnd(_ id: Int, error: Error?, refusal: String?) {
        guard isCurrent(id) else { return }
        let wasConnected = isConnected()
        if wasConnected {
            prevRoom = currentRoom
            prevMicEnabled = micEnabled
        }
        cleanup()
        if let error = error { raiseError(error) }

        if let refusal = refusal {
            // Trying the same key again cannot help.
            stopReconnecting()
            setState(.disconnected)
            if wasConnected { listener?.onDisconnected() }
            listener?.onAuthFailed(reason: refusal)
            return
        }

        if wasConnected {
            setState(.disconnected)
            listener?.onDisconnected()
            // The app may have called connect() or disconnect() in that event.
            guard state == .disconnected else { return }
        }
        guard mayReconnect, config.autoReconnect, reconnectAttempts < config.maxReconnectAttempts else {
            stopReconnecting()
            setState(.disconnected)
            return
        }

        // A failed attempt lands here again and keeps the room and the mic for the next one.
        reconnectAttempts += 1
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.state == .reconnecting else { return }
            self.openSocket()
        }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + config.reconnectDelaySeconds, execute: work)
        setState(.reconnecting)
        listener?.onReconnecting(attempt: reconnectAttempts)
    }

    private func receiveMessage(from socket: URLSessionWebSocketTask, id: Int) {
        socket.receive { [weak self] result in
            guard let self = self, self.isCurrent(id) else { return }

            switch result {
            case .success(let message):
                switch message {
                case .string(let text):
                    DispatchQueue.main.async {
                        if self.isCurrent(id) { self.handleTextMessage(text) }
                    }
                case .data(let data):
                    self.handleBinaryMessage(data)
                @unknown default:
                    break
                }
                self.receiveMessage(from: socket, id: id)

            case .failure:
                // SocketEvents reports the end of the task, with the status of a refused upgrade.
                // A task that is still open (an oversized message) has to be ended here.
                socket.cancel(with: .protocolError, reason: nil)
            }
        }
    }

    /// The relay refused a join (room full, room limit of the plan). The client is already
    /// "in" that room locally, so undo it instead of leaving the app in a silent room.
    private func handleJoinRefused(_ text: String) -> Bool {
        guard text.contains("\"error\""), let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["type"] as? String == "error", json["request"] as? String == "join" else { return false }
        let room = json["room"] as? String ?? ""
        let reason = json["error"] as? String ?? "refused"
        if room == currentRoom { exitRoom() }
        raiseError(NSError(domain: "VoiceClient", code: -2, userInfo: [
            NSLocalizedDescriptionKey: "Could not join room '\(room)': \(reason)"]))
        return true
    }

    private func handleTextMessage(_ text: String) {
        if handleJoinRefused(text) { return }

        // The v2 channel owns control messages (udp_token, hello_ack, join_ack,
        // pong, error) whenever it is running.
        if let channel = channel, channel.onControlText(text) {
            return
        }

        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else {
            return
        }

        if type == "error" {
            let reason = json["error"] as? String ?? "server error"
            markDegraded(reason)
        }
    }

    private func handleBinaryMessage(_ data: Data) {
        // v2 frames (magic 0xCF, version 0x02) are fully owned by the channel.
        if channel?.tryHandleBinary(data) == true {
            return
        }
        guard channel?.isActive != true else {
            // A v2 session is active but this frame failed v2 decoding: it is
            // server noise from the new plane, not a legacy frame.
            return
        }

        let bytes = [UInt8](data)
        guard bytes.count >= 4 else { return }

        let roomLen = Int(bytes[0])
        guard bytes.count >= 2 + roomLen else { return }

        let peerLen = Int(bytes[1 + roomLen])
        guard bytes.count >= 2 + roomLen + peerLen else { return }

        let peerIdBytes = bytes[(2 + roomLen)..<(2 + roomLen + peerLen)]
        guard let peerId = String(bytes: Array(peerIdBytes), encoding: .utf8) else { return }

        if peerId == config.peerId { return }

        let audioOffset = 2 + roomLen + peerLen
        let audioLen = bytes.count - audioOffset
        guard audioLen > 0 else { return }

        let sampleCount = audioLen / 2
        var samples = [Int16](repeating: 0, count: sampleCount)
        _ = samples.withUnsafeMutableBytes { bufferPointer in
            data.copyBytes(to: bufferPointer, from: audioOffset..<(audioOffset + audioLen))
        }

        handlePeerAudio(peerId: peerId, samples: samples)
    }

    private func handlePeerAudio(peerId: String, samples: [Int16]) {
        peersLock.lock()
        guard currentRoom != nil else { peersLock.unlock(); return } // sent before the relay saw us leave
        if peers[peerId] == nil {
            peers[peerId] = PeerState(peerId: peerId)
            peersLock.unlock()
            listener?.onPeerJoined(peerId: peerId)
        } else {
            peersLock.unlock()
        }

        audio.enqueuePeerAudio(peerId: peerId, samples: samples)

        peersLock.lock()
        peers[peerId]?.enqueue(samples)
        peersLock.unlock()
    }

    private func checkSpeaking() {
        peersLock.lock()
        let peerEntries = Array(peers.entries)
        peersLock.unlock()

        for (peerId, peer) in peerEntries {
            let rms = peer.computeRms()
            let wasSpeaking = peer.isSpeaking
            let isSpeaking = rms > VoiceClient.speakingRmsThreshold

            if isSpeaking != wasSpeaking {
                peer.isSpeaking = isSpeaking
                if isSpeaking {
                    listener?.onPeerSpeaking(peerId: peerId)
                } else {
                    listener?.onPeerStopped(peerId: peerId)
                }
            }

            peer.rmsLevel = rms
        }
    }

    private func startLatencyProbes() {
        guard channel != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.stopLatencyProbes()
            let interval = max(1.0, self.config.latencyProbeIntervalSeconds)
            // First probe after the join settles, then a steady cadence.
            self.channel?.measureLatency()
            self.latencyTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
                self?.probeLatency()
            }
        }
    }

    private func probeLatency() {
        // Report the newest completed measurement, then take the next sample.
        let micros = getLatencyMicros()
        if micros != lastReportedLatencyMicros {
            lastReportedLatencyMicros = micros
            listener?.onLatencyMeasured(latencyMicros: micros)
        }
        channel?.measureLatency()
    }

    private func stopLatencyProbes() {
        latencyTimer?.invalidate()
        latencyTimer = nil
    }

    private func markDegraded(_ reason: String) {
        degradedReason = reason
        listener?.onTransportDegraded(reason: reason)
    }

    private func onAudioCaptured(samples: [Int16]) {
        guard micEnabled, webSocket?.state == .running else { return }

        // v2 owns the uplink once the room codec is pinned: the noise gate and
        // the encoder live in the channel, which also picks UDP vs WebSocket.
        if let channel = channel, channel.sendCaptured(samples) {
            return
        }

        var bytes = [UInt8](repeating: 0, count: samples.count * 2)
        _ = samples.withUnsafeBytes { bufferPointer in
            bytes.withUnsafeMutableBytes { bytesPointer in
                bytesPointer.copyMemory(from: bufferPointer)
            }
        }

        sendBinary(Data(bytes))
    }

    func sendText(_ text: String) {
        send(.string(text))
    }

    func sendBinary(_ data: Data) {
        send(.data(data))
    }

    private func send(_ message: URLSessionWebSocketTask.Message) {
        let socket = webSocket
        socket?.send(message) { [weak self] error in
            // A send that was cut off by the end of the connection is reported with that end.
            if let error = error, socket?.state == .running {
                self?.raiseError(error)
            }
        }
    }

    private func cleanup() {
        stopMic()

        speakingTimer?.invalidate()
        speakingTimer = nil
        stopLatencyProbes()

        channel?.deactivate()
        channel?.clearPeers()
        audio.clearPeers()
        audio.stopPlayback()

        peersLock.lock()
        currentRoom = nil
        let peerIds = Array(peers.keys)
        peers.removeAll()
        peersLock.unlock()

        for peerId in peerIds {
            listener?.onPeerLeft(peerId: peerId)
        }

        _ = nextConnectionId() // whatever the old socket still reports is ignored
        webSocket?.cancel(with: .normalClosure, reason: nil)
        webSocket = nil
        // The session keeps its delegate alive until it is invalidated.
        urlSession?.finishTasksAndInvalidate()
        urlSession = nil
    }

    private func stopMic() {
        guard micEnabled else { return }
        audio.stopCapture()
        micEnabled = false
    }

    private func setState(_ newState: VoiceClientState) {
        guard state != newState else { return }
        state = newState
        listener?.onStateChanged(newState: newState)
    }

    private func raiseError(_ error: Error) {
        DispatchQueue.main.async { [weak self] in
            self?.listener?.onError(error: error)
        }
    }
}

// MARK: - VoiceChannelV2 integration

extension VoiceClient: VoiceChannelV2.Control {}

extension VoiceClient: VoiceChannelV2.Listener {
    func onPcmReady(peerId: String, samples: [Int16]) {
        handlePeerAudio(peerId: peerId, samples: samples)
    }

    func onPeerPosition(peerId: String, x: Float, y: Float, z: Float) {
        // Map the wire position straight onto this peer's environment node;
        // the platform does the distance attenuation and panning.
        audio.setPeerPosition(peerId: peerId, x: x, y: y, z: z, gain: 1.0)
        listener?.onPeerMoved(peerId: peerId, x: x, y: y, z: z)
    }

    func onDegraded(_ reason: String) {
        markDegraded(reason)
    }

    func onCodecConfigured(_ roomCodec: String) {
        listener?.onCodecChanged(codec: roomCodec)
    }

    func onPeersListed(_ listed: [String]) {
        // The relay named these peers in its handshake / room-switch answer. One that
        // has not spoken yet is still in the room, and an app that only lists the
        // streams it can hear reports an empty call.
        for peerId in listed {
            if peerId.isEmpty || peerId == config.peerId { continue }
            peersLock.lock()
            let alreadyKnown = peers[peerId] != nil
            if !alreadyKnown { peers[peerId] = PeerState(peerId: peerId) }
            peersLock.unlock()

            if !alreadyKnown { listener?.onPeerJoined(peerId: peerId) }
        }
    }
}

/// Turns the URLSession callbacks of one socket into "opened" and "ended, once".
private final class SocketEvents: NSObject, URLSessionWebSocketDelegate {
    private let onOpen: () -> Void
    private let onEnd: (_ error: Error?, _ refusal: String?) -> Void
    private var ended = false // touched only on the session's serial delegate queue

    init(onOpen: @escaping () -> Void, onEnd: @escaping (Error?, String?) -> Void) {
        self.onOpen = onOpen
        self.onEnd = onEnd
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol protocol: String?) {
        onOpen()
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        let words = reason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        end(nil, closeCode == .policyViolation ? (words.isEmpty ? "policy violation" : words) : nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        end(error, status == 401 || status == 403 ? "HTTP \(status)" : nil)
    }

    private func end(_ error: Error?, _ refusal: String?) {
        if ended { return }
        ended = true
        onEnd(error, refusal)
    }
}

// Dictionary extension for entries
private extension Dictionary {
    var entries: [(Key, Value)] {
        return map { ($0, $1) }
    }
}
