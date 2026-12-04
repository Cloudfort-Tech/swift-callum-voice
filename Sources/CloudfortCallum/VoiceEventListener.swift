// Copyright Cloudfort. All Rights Reserved.

import Foundation

/// Protocol for receiving voice client events
public protocol VoiceEventListener: AnyObject {
    /// Connection established
    func onConnected()
    
    /// Connection lost
    func onDisconnected()
    
    /// Reconnection attempt in progress
    func onReconnecting(attempt: Int)
    
    /// Authentication failed
    func onAuthFailed(reason: String)
    
    /// Joined a room
    func onRoomJoined(roomId: String)
    
    /// Left a room
    func onRoomLeft(roomId: String)
    
    /// New peer joined the room
    func onPeerJoined(peerId: String)
    
    /// Peer left the room
    func onPeerLeft(peerId: String)
    
    /// Peer started speaking
    func onPeerSpeaking(peerId: String)
    
    /// Peer stopped speaking
    func onPeerStopped(peerId: String)
    
    /// Microphone enabled
    func onMicEnabled()
    
    /// Microphone disabled
    func onMicDisabled()
    
    /// Speaker enabled
    func onSpeakerEnabled()
    
    /// Speaker disabled
    func onSpeakerDisabled()
    
    /// Error occurred
    func onError(error: Error)
    
    /// Connection state changed
    func onStateChanged(newState: VoiceClientState)

    /// The v2 upgrade or the UDP data plane did not come up; audio keeps
    /// flowing over the WebSocket control channel in the same framing.
    func onTransportDegraded(reason: String)

    /// The room's negotiated codec changed ("opus" or "pcm16").
    func onCodecChanged(codec: String)

    /// A fresh round-trip measurement, in microseconds.
    func onLatencyMeasured(latencyMicros: Int64)

    /// A remote peer reported a new position in the spatial field.
    func onPeerMoved(peerId: String, x: Float, y: Float, z: Float)
}

/// Default implementations for optional methods
public extension VoiceEventListener {
    func onConnected() {}
    func onDisconnected() {}
    func onReconnecting(attempt: Int) {}
    func onAuthFailed(reason: String) {}
    func onRoomJoined(roomId: String) {}
    func onRoomLeft(roomId: String) {}
    func onPeerJoined(peerId: String) {}
    func onPeerLeft(peerId: String) {}
    func onPeerSpeaking(peerId: String) {}
    func onPeerStopped(peerId: String) {}
    func onMicEnabled() {}
    func onMicDisabled() {}
    func onSpeakerEnabled() {}
    func onSpeakerDisabled() {}
    func onError(error: Error) {}
    func onStateChanged(newState: VoiceClientState) {}
    func onTransportDegraded(reason: String) {}
    func onCodecChanged(codec: String) {}
    func onLatencyMeasured(latencyMicros: Int64) {}
    func onPeerMoved(peerId: String, x: Float, y: Float, z: Float) {}
}
