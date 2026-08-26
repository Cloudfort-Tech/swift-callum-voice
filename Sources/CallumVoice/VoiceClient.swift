// Copyright Cloudfort. All Rights Reserved.

import Foundation

/// Cross-platform voice-chat client for iOS/macOS
public class VoiceClient {
    private static let speakingThresholdCheckSeconds = 0.08
    private static let speakingRmsThreshold = 0.012
    private static let peerRingCapacity = 96000
    
    private var config: VoiceConfig
    private var audio: AudioEngine
    private weak var listener: VoiceEventListener?
    
    private var webSocket: URLSessionWebSocketTask?
    private var urlSession: URLSession?
    private var state: VoiceClientState = .disconnected
    private var currentRoom: String?
    private var micEnabled = false
    private var speakerEnabled = false
    private var reconnectAttempts = 0
    private var prevRoom: String?
    private var prevMicEnabled = false
    
    private var peers: [String: PeerState] = [:]
    private let peersLock = NSLock()
    private var speakingTimer: Timer?
    private var reconnectTimer: Timer?
    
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
        return state >= .connected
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
    
    /// Connect to server
    public func connect() {
        if state >= .connected { return }
        
        setState(.connecting)
        
        let scheme = config.useTls ?? false ? "wss" : "ws"
        let encodedPeerId = config.peerId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? config.peerId
        let encodedApiKey = config.apiKey.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? config.apiKey
        
        let urlString = "\(scheme)://\(config.server)/ws?room=__lobby__&peer=\(encodedPeerId)&api_key=\(encodedApiKey)"
        
        guard let url = URL(string: urlString) else {
            raiseError(NSError(domain: "VoiceClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid URL"]))
            return
        }
        
        urlSession = URLSession(configuration: .default)
        webSocket = urlSession?.webSocketTask(with: url)
        
        webSocket?.resume()
        receiveMessage()
        
        // Wait for actual WebSocket connection before firing onConnected
        verifyConnection(maxAttempts: 40) // up to 2s at 50ms intervals
    }
    
    /// Disconnect from server
    public func disconnect() {
        config.autoReconnect = false
        cleanup()
        setState(.disconnected)
        listener?.onDisconnected()
    }
    
    /// Join a room
    public func joinRoom(_ roomId: String) {
        guard state >= .connected else {
            raiseError(NSError(domain: "VoiceClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "Not connected"]))
            return
        }
        
        if currentRoom != nil {
            leaveRoom()
        }
        
        audio.startPlayback()
        
        let joinObj: [String: Any] = [
            "type": "join",
            "room": roomId,
            "peer": config.peerId,
            "sampleRate": audio.getSampleRate()
        ]
        
        if let jsonData = try? JSONSerialization.data(withJSONObject: joinObj),
           let jsonString = String(data: jsonData, encoding: .utf8) {
            sendText(jsonString)
        }
        
        currentRoom = roomId
        setState(.inRoom)
        
        // Start speaking detection timer
        DispatchQueue.main.async { [weak self] in
            self?.speakingTimer = Timer.scheduledTimer(withTimeInterval: VoiceClient.speakingThresholdCheckSeconds, repeats: true) { [weak self] _ in
                self?.checkSpeaking()
            }
        }
        
        listener?.onRoomJoined(roomId: roomId)
    }
    
    /// Leave current room
    public func leaveRoom() {
        guard currentRoom != nil else { return }
        
        stopMic()
        speakingTimer?.invalidate()
        speakingTimer = nil
        
        let room = currentRoom
        
        peersLock.lock()
        let peerIds = Array(peers.keys)
        peers.removeAll()
        peersLock.unlock()
        
        for peerId in peerIds {
            listener?.onPeerLeft(peerId: peerId)
        }
        
        audio.clearPeers()
        audio.stopPlayback()
        
        currentRoom = nil
        setState(.connected)
        listener?.onRoomLeft(roomId: room ?? "")
    }
    
    /// Enable microphone
    public func enableMic() {
        guard !micEnabled else { return }
        guard state == .inRoom else {
            raiseError(NSError(domain: "VoiceClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "Must be in a room to enable mic"]))
            return
        }
        
        audio.startCapture()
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
        guard !speakerEnabled else { return }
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
        config.autoReconnect = false
        cleanup()
        audio.dispose()
    }
    
    // MARK: - Private Methods
    
    /// Polls URLSessionWebSocketTask.state until .running, then fires onConnected.
    /// Falls back to firing onConnected after maxAttempts if state never reaches .running.
    private func verifyConnection(attempt: Int = 0, maxAttempts: Int) {
        if webSocket?.state == .running {
            handleWebSocketConnected()
        } else if attempt < maxAttempts {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.verifyConnection(attempt: attempt + 1, maxAttempts: maxAttempts)
            }
        } else {
            // Connection didn't reach .running state — fire connected anyway;
            // receiveMessage() will surface any connection error via handleDisconnect.
            handleWebSocketConnected()
        }
    }
    
    private func handleWebSocketConnected() {
        setState(.connected)
        reconnectAttempts = 0
        listener?.onConnected()
        
        if let prevRoom = prevRoom {
            let restoreMic = prevMicEnabled
            self.prevRoom = nil
            self.prevMicEnabled = false
            
            joinRoom(prevRoom)
            if restoreMic {
                enableMic()
            }
        }
    }
    
    private func receiveMessage() {
        webSocket?.receive { [weak self] result in
            guard let self = self else { return }
            
            switch result {
            case .success(let message):
                switch message {
                case .string(let text):
                    self.handleTextMessage(text)
                case .data(let data):
                    self.handleBinaryMessage(data)
                default:
                    break
                }
                self.receiveMessage()
                
            case .failure(let error):
                self.raiseError(error)
                self.handleDisconnect()
            }
        }
    }
    
    private func handleTextMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else {
            return
        }
        
        if type == "udp_token" {
            // Handle UDP token if needed
        }
    }
    
    private func handleBinaryMessage(_ data: Data) {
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
    
    private func onAudioCaptured(samples: [Int16]) {
        guard micEnabled, webSocket?.state == .running else { return }
        
        var bytes = [UInt8](repeating: 0, count: samples.count * 2)
        _ = samples.withUnsafeBytes { bufferPointer in
            bytes.withUnsafeMutableBytes { bytesPointer in
                bytesPointer.copyMemory(from: bufferPointer)
            }
        }
        
        let message = URLSessionWebSocketTask.Message.data(Data(bytes))
        webSocket?.send(message) { [weak self] error in
            if let error = error {
                self?.raiseError(error)
            }
        }
    }
    
    private func sendText(_ text: String) {
        let message = URLSessionWebSocketTask.Message.string(text)
        webSocket?.send(message) { [weak self] error in
            if let error = error {
                self?.raiseError(error)
            }
        }
    }
    
    private func handleDisconnect() {
        let wasConnected = state >= .connected
        
        prevRoom = currentRoom
        prevMicEnabled = micEnabled
        
        cleanup()
        
        guard wasConnected else { return }
        
        setState(.disconnected)
        listener?.onDisconnected()
        
        if config.autoReconnect && reconnectAttempts < config.maxReconnectAttempts {
            reconnectAttempts += 1
            setState(.reconnecting)
            listener?.onReconnecting(attempt: reconnectAttempts)
            
            DispatchQueue.main.asyncAfter(deadline: .now() + config.reconnectDelaySeconds) { [weak self] in
                self?.connect()
            }
        }
    }
    
    private func cleanup() {
        stopMic()
        
        speakingTimer?.invalidate()
        speakingTimer = nil
        
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        
        audio.clearPeers()
        audio.stopPlayback()
        
        peersLock.lock()
        let peerIds = Array(peers.keys)
        peers.removeAll()
        peersLock.unlock()
        
        for peerId in peerIds {
            listener?.onPeerLeft(peerId: peerId)
        }
        
        webSocket?.cancel(with: .normalClosure, reason: nil)
        webSocket = nil
        urlSession = nil
        
        currentRoom = nil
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

// Dictionary extension for entries
private extension Dictionary {
    var entries: [(Key, Value)] {
        return map { ($0, $1) }
    }
}
