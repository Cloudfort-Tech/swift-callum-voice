// Copyright Cloudfort. All Rights Reserved.

import Foundation

/// Connection state of the VoiceClient
public enum VoiceClientState: Int, Comparable {
    /// Not connected, not attempting to connect
    case disconnected = 0
    
    /// Establishing WebSocket connection
    case connecting = 1
    
    /// Connected to server, not yet in a room
    case connected = 2
    
    /// Joined a room and ready for audio
    case inRoom = 3
    
    /// Attempting to reconnect after an unexpected disconnect
    case reconnecting = 4
    
    public static func < (lhs: VoiceClientState, rhs: VoiceClientState) -> Bool {
        return lhs.rawValue < rhs.rawValue
    }
}
