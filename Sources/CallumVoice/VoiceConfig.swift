// Copyright Cloudfort. All Rights Reserved.

import Foundation

/// Configuration for connecting to the voice chat service
public struct VoiceConfig {
    /// Server address (e.g. "callem.cloudfort.ir"). Do NOT include scheme or port.
    public var server: String
    
    /// API key obtained from account registration (vc_live_...)
    public var apiKey: String
    
    /// Unique identifier for this peer / user
    public var peerId: String
    
    /// Use WSS (TLS) instead of WS. Auto-detected when nil.
    public var useTls: Bool?
    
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
        autoGainControl: Bool = true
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
    }
}
