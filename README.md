# Callum.Voice Swift SDK — Real-Time Voice Chat Library

A **Swift library** for iOS, macOS, tvOS, and watchOS real-time voice communication over a Go server (`phonil-opus`).  
All **microphone capture**, **audio playback**, **WebSocket connection**, **multi-peer audio mixing**, **speaking detection**, and **room management** logic is implemented in this library.

---

## Table of Contents

- [Architecture](#architecture)
- [File Structure](#file-structure)
- [Communication Protocol](#communication-protocol)
- [Installation](#installation)
- [Quick Start](#quick-start)
- [Complete Example](#complete-example)
- [API Reference](#api-reference)
- [VoiceConfig](#voiceconfig)
- [VoiceEventListener](#voiceeventlistener)
- [AudioEngine](#audioengine)
- [Permissions](#permissions)
- [Important Notes](#important-notes)

---

## Architecture

```
┌──────────────────────────────────────────────────────────┐
│           CallumVoice Swift SDK                          │
│                                                          │
│  ┌─────────────┐     ┌──────────────┐     ┌──────────┐ │
│  │ VoiceClient  │────▶│ AudioEngine  │────▶│ AVFoun-  │ │
│  │              │◀────│              │◀────│ dation   │ │
│  │ • WebSocket  │     │ • Capture    │     │          │ │
│  │ • Room Mgmt │     │ • Playback   │     │ • AVAudio│ │
│  │ • Peer Track│     │ • Volume     │     │ • AVSes- │ │
│  │ • Speaking  │     │ • Mixing     │     │   sion   │ │
│  │ • Reconnect │     │ • Power Mgmt │     │          │ │
│  └─────────────┘     └──────────────┘     └──────────┘ │
│         │                                      ▲         │
│         │ WebSocket (PCM 16-bit mono)          │         │
│         ▼                                      │         │
│  ┌─────────────┐                              │         │
│  │  Go Server   │────── PCM Audio ────────────┘         │
│  │ (phonil-opus)│                                        │
│  └─────────────┘                                        │
└──────────────────────────────────────────────────────────┘
```

### Layers

| Layer | Responsibility |
|-------|---------------|
| **VoiceClient** | Network logic (WebSocket), room management, peer tracking, speaking detection, auto-reconnect |
| **AudioEngine** | iOS/macOS audio capture (AVAudioEngine) and playback, multi-peer mixing, ring buffers |

---

## File Structure

```
CallumVoice/
├── Package.swift                          # Swift Package Manager configuration
├── Sources/
│   └── CallumVoice/
│       ├── VoiceClient.swift              # Core logic: WebSocket, room, mixing, speaking detection
│       ├── VoiceConfig.swift              # Connection settings (server, API key, sample rate)
│       ├── VoiceClientState.swift         # Connection states (disconnected → connected → inRoom)
│       ├── VoiceEventListener.swift       # Event callback protocol
│       └── AudioEngine.swift              # Audio capture/playback with AVAudioEngine + Ring Buffer
└── README.md                              # This file
```

---

## Communication Protocol

### WebSocket Connection

```
ws(s)://{server}/ws?room=__lobby__&peer={peerId}&api_key={apiKey}
```

### Text Message (JSON) — Join Room

```json
{
  "type": "join",
  "room": "room-id",
  "peer": "user-123",
  "sampleRate": 48000
}
```

### Binary Message (Audio) — Packet Format

```
[1B RoomLen][RoomID][1B PeerLen][PeerID][PCM Audio Data]
```

- **PCM Format**: 16-bit signed integer, mono, 48 kHz
- Each packet contains the room ID, sender ID, and raw audio data

---

## Installation

### Swift Package Manager

Add the package to your `Package.swift` or use Xcode's **File > Add Packages**:

```swift
dependencies: [
    .package(url: "https://github.com/Cloudfort-Tech/swift-callum-voice", from: "0.0.3")
]
```

Or add to your Xcode project:
1. **File > Add Packages...**
2. Enter the repository URL
3. Select version and add to your target

### Manual Installation

Copy the `Sources/CallumVoice` folder into your project.

---

## Quick Start

```swift
import CallumVoice

class VoiceViewController: UIViewController, VoiceEventListener {
    var client: VoiceClient?
    
    override func viewDidLoad() {
        super.viewDidLoad()
        
        // Create audio engine
        let audio = AudioEngine(sampleRate: 48000)
        
        // Create config
        var config = VoiceConfig()
        config.server = "callem.cloudfort.ir"
        config.apiKey = "vc_live_YOUR_API_KEY"
        config.peerId = "ios-user-\(UUID().uuidString)"
        config.autoReconnect = true
        
        // Create client
        client = VoiceClient(config: config, audio: audio)
        client?.setListener(self)
        
        // Connect
        client?.connect()
    }
    
    // MARK: - VoiceEventListener
    
    func onConnected() {
        print("Connected to server")
        client?.joinRoom("general")
    }
    
    func onRoomJoined(roomId: String) {
        print("Joined room: \(roomId)")
        client?.enableMic()
    }
    
    func onPeerJoined(peerId: String) {
        print("Peer joined: \(peerId)")
    }
    
    func onPeerSpeaking(peerId: String) {
        print("Peer speaking: \(peerId)")
    }
    
    func onError(error: Error) {
        print("Error: \(error.localizedDescription)")
    }
    
    deinit {
        client?.dispose()
    }
}
```

---

## Complete Example

A full-featured voice chat view controller:

```swift
import UIKit
import CallumVoice

class VoiceChatViewController: UIViewController {
    private var client: VoiceClient?
    
    private let statusLabel = UILabel()
    private let peersLabel = UILabel()
    private let speakingLabel = UILabel()
    private let micButton = UIButton(type: .system)
    private let speakerButton = UIButton(type: .system)
    
    override func viewDidLoad() {
        super.viewDidLoad()
        setupUI()
        initVoiceClient()
    }
    
    private func setupUI() {
        view.backgroundColor = .white
        
        let stack = UIStackView(arrangedSubviews: [
            statusLabel, peersLabel, speakingLabel, micButton, speakerButton
        ])
        stack.axis = .vertical
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.widthAnchor.constraint(equalTo: view.widthAnchor, multiplier: 0.8)
        ])
        
        statusLabel.text = "Disconnected"
        statusLabel.font = .boldSystemFont(ofSize: 18)
        
        peersLabel.text = "Peers: None"
        speakingLabel.text = ""
        
        micButton.setTitle("🎤 Unmute", for: .normal)
        micButton.addTarget(self, action: #selector(toggleMic), for: .touchUpInside)
        
        speakerButton.setTitle("🔊 Speaker OFF", for: .normal)
        speakerButton.addTarget(self, action: #selector(toggleSpeaker), for: .touchUpInside)
    }
    
    private func initVoiceClient() {
        let audio = AudioEngine(sampleRate: 48000)
        
        var config = VoiceConfig()
        config.server = "callem.cloudfort.ir"
        config.apiKey = "vc_live_YOUR_API_KEY"
        config.peerId = "ios-user-\(UUID().uuidString)"
        config.autoReconnect = true
        config.maxReconnectAttempts = 5
        config.reconnectDelaySeconds = 2.0
        
        client = VoiceClient(config: config, audio: audio)
        client?.setListener(self)
        client?.connect()
    }
    
    @objc private func toggleMic() {
        let enabled = client?.toggleMic() ?? false
        micButton.setTitle(enabled ? "🎤 Mute" : "🎤 Unmute", for: .normal)
    }
    
    @objc private func toggleSpeaker() {
        let enabled = client?.toggleSpeaker() ?? false
        speakerButton.setTitle(enabled ? "🔊 Speaker ON" : "🔊 Speaker OFF", for: .normal)
    }
    
    deinit {
        client?.dispose()
    }
}

// MARK: - VoiceEventListener
extension VoiceChatViewController: VoiceEventListener {
    func onConnected() {
        DispatchQueue.main.async {
            self.statusLabel.text = "Connected"
            self.client?.joinRoom("general")
        }
    }
    
    func onDisconnected() {
        DispatchQueue.main.async {
            self.statusLabel.text = "Disconnected"
        }
    }
    
    func onReconnecting(attempt: Int) {
        DispatchQueue.main.async {
            self.statusLabel.text = "Reconnecting... attempt \(attempt)"
        }
    }
    
    func onAuthFailed(reason: String) {
        DispatchQueue.main.async {
            self.statusLabel.text = "Auth failed: \(reason)"
        }
    }
    
    func onRoomJoined(roomId: String) {
        DispatchQueue.main.async {
            self.statusLabel.text = "In room: \(roomId)"
            self.client?.enableMic()
        }
    }
    
    func onRoomLeft(roomId: String) {
        DispatchQueue.main.async {
            self.statusLabel.text = "Left room: \(roomId)"
        }
    }
    
    func onPeerJoined(peerId: String) {
        DispatchQueue.main.async {
            let peers = self.client?.getPeers() ?? []
            self.peersLabel.text = "Peers: \(peers.joined(separator: ", "))"
        }
    }
    
    func onPeerLeft(peerId: String) {
        DispatchQueue.main.async {
            let peers = self.client?.getPeers() ?? []
            self.peersLabel.text = peers.isEmpty ? "Peers: None" : "Peers: \(peers.joined(separator: ", "))"
        }
    }
    
    func onPeerSpeaking(peerId: String) {
        DispatchQueue.main.async {
            self.speakingLabel.text = "\(peerId) is speaking..."
        }
    }
    
    func onPeerStopped(peerId: String) {
        DispatchQueue.main.async {
            self.speakingLabel.text = ""
        }
    }
    
    func onMicEnabled() {
        DispatchQueue.main.async {
            self.micButton.setTitle("🎤 Mute", for: .normal)
        }
    }
    
    func onMicDisabled() {
        DispatchQueue.main.async {
            self.micButton.setTitle("🎤 Unmute", for: .normal)
        }
    }
    
    func onSpeakerEnabled() {
        DispatchQueue.main.async {
            self.speakerButton.setTitle("🔊 Speaker ON", for: .normal)
        }
    }
    
    func onSpeakerDisabled() {
        DispatchQueue.main.async {
            self.speakerButton.setTitle("🔊 Speaker OFF", for: .normal)
        }
    }
    
    func onError(error: Error) {
        DispatchQueue.main.async {
            print("Voice error: \(error.localizedDescription)")
        }
    }
    
    func onStateChanged(newState: VoiceClientState) {
        print("State changed: \(newState)")
    }
}
```

---

## API Reference

### VoiceClient

| Method | Return Type | Description |
|--------|-------------|-------------|
| `init(config:audio:)` | — | Initialize with configuration |
| `setListener(_:)` | `void` | Set event listener |
| `connect()` | `void` | Connect to server |
| `disconnect()` | `void` | Disconnect from server |
| `joinRoom(_:)` | `void` | Join a room |
| `leaveRoom()` | `void` | Leave current room |
| `enableMic()` | `void` | Enable microphone |
| `disableMic()` | `void` | Disable microphone |
| `toggleMic()` | `Bool` | Toggle microphone state |
| `enableSpeaker()` | `void` | Enable speaker |
| `disableSpeaker()` | `void` | Disable speaker |
| `toggleSpeaker()` | `Bool` | Toggle speaker state |
| `isPeerSpeaking(_:)` | `Bool` | Check if peer is speaking |
| `getPeers()` | `[String]` | Get list of peers |
| `dispose()` | `void` | Release resources |

### Properties

| Property | Type | Description |
|----------|------|-------------|
| `getState()` | `VoiceClientState` | Current connection state |
| `isConnected()` | `Bool` | Whether connected |
| `isInRoom()` | `Bool` | Whether in a room |
| `isMicEnabled()` | `Bool` | Whether mic is enabled |
| `isSpeakerEnabled()` | `Bool` | Whether speaker is enabled |
| `getCurrentRoom()` | `String?` | Current room ID |

---

## VoiceConfig

| Property | Type | Default | Description |
|----------|------|---------|-------------|
| `server` | `String` | — | Server address |
| `apiKey` | `String` | — | API key |
| `peerId` | `String` | — | Unique peer identifier |
| `useTls` | `Bool?` | `nil` | Use WSS |
| `sampleRate` | `Int` | `48000` | Sample rate (Hz) |
| `autoReconnect` | `Bool` | `true` | Auto reconnect |
| `maxReconnectAttempts` | `Int` | `5` | Max reconnect attempts |
| `reconnectDelaySeconds` | `Double` | `2.0` | Delay between attempts |
| `echoCancellation` | `Bool` | `true` | Echo cancellation |
| `noiseSuppression` | `Bool` | `true` | Noise suppression |
| `autoGainControl` | `Bool` | `true` | Auto gain control |

---

## VoiceEventListener

All methods have default empty implementations:

| Method | Description |
|--------|-------------|
| `onConnected()` | Connection established |
| `onDisconnected()` | Connection lost |
| `onReconnecting(attempt:)` | Reconnection attempt |
| `onAuthFailed(reason:)` | Authentication failed |
| `onRoomJoined(roomId:)` | Joined a room |
| `onRoomLeft(roomId:)` | Left a room |
| `onPeerJoined(peerId:)` | Peer joined |
| `onPeerLeft(peerId:)` | Peer left |
| `onPeerSpeaking(peerId:)` | Peer started speaking |
| `onPeerStopped(peerId:)` | Peer stopped speaking |
| `onMicEnabled()` | Microphone enabled |
| `onMicDisabled()` | Microphone disabled |
| `onSpeakerEnabled()` | Speaker enabled |
| `onSpeakerDisabled()` | Speaker disabled |
| `onError(error:)` | Error occurred |
| `onStateChanged(newState:)` | State changed |

---

## AudioEngine

The `AudioEngine` class handles all audio capture and playback on iOS/macOS:

### Key Features

- **AVAudioEngine** for microphone capture and playback
- **AVAudioSession** configuration for voice chat
- **Ring buffers** for jitter absorption (~2s per peer)
- **Multi-peer mixing** with automatic volume scaling
- **Speaker routing** (earpiece vs loudspeaker)
- **Screen awake** management

### Methods

| Method | Description |
|--------|-------------|
| `startCapture()` | Start microphone capture |
| `stopCapture()` | Stop microphone capture |
| `startPlayback()` | Start playback engine |
| `stopPlayback()` | Stop playback engine |
| `enqueuePeerAudio(peerId:samples:)` | Enqueue audio from a remote peer |
| `removePeer(peerId:)` | Remove peer's audio buffers |
| `clearPeers()` | Clear all peer buffers |
| `setPlaybackVolume(_:)` | Set playback volume (0.0 to 2.0) |
| `setSpeakerphoneOn(_:)` | Route audio to speaker or earpiece |
| `keepScreenAwake()` | Keep screen awake |
| `releaseScreenAwake()` | Release screen awake |
| `dispose()` | Release all resources |

---

## Permissions

### iOS

Add to your `Info.plist`:

```xml
<key>NSMicrophoneUsageDescription</key>
<string>This app needs microphone access for voice chat</string>
```

Request permission at runtime:

```swift
import AVFoundation

AVAudioSession.sharedInstance().requestRecordPermission { granted in
    if granted {
        // Permission granted
    }
}
```

### macOS

Add to your `Info.plist`:

```xml
<key>NSMicrophoneUsageDescription</key>
<string>This app needs microphone access for voice chat</string>
```

---

## Important Notes

### Audio Format

- **PCM 16-bit signed integer**
- **Mono** (single channel)
- **48,000 Hz** sample rate (default)
- **Bitrate**: ~768 kbps

### Minimum Platform Versions

- **iOS**: 13.0+
- **macOS**: 10.15+
- **tvOS**: 13.0+
- **watchOS**: 6.0+

### Dependencies

- **AVFoundation** — Audio capture and playback
- **Foundation** — Networking, JSON, timers

### Thread Safety

- All event callbacks are dispatched on the **main thread**
- You can safely update UI directly in event handlers
- Audio capture and playback run on **background threads**

### Lifecycle Management

- Call `client.dispose()` in `deinit` or `viewWillDisappear()`
- The SDK automatically stops mic, playback, and WebSocket on disconnect
- Use `keepScreenAwake()` to prevent screen timeout during calls

### Server

The Go server (`phonil-opus`) is available at `callem.cloudfort.ir`.

### API Key Security

- **Never** expose your API key in public repositories
- Use Keychain or secure storage in production
- Regenerate compromised keys from the admin dashboard

---

## Comparison with Other SDKs

| Feature | C# SDK | Java SDK | Unreal SDK | Swift SDK |
|---------|--------|----------|------------|-----------|
| VoiceClient | ✅ | ✅ | ✅ | ✅ |
| AudioEngine interface | ✅ | ❌ (concrete) | ✅ | ❌ (concrete) |
| WebSocket | ClientWebSocket | OkHttp | Unreal WS | URLSession |
| Events | C# events | Interface | Delegates | Protocol |
| Speaking detection | ✅ | ✅ | ✅ | ✅ |
| Auto-reconnect | ✅ | ✅ | ✅ | ✅ |
| Multi-peer mixing | ✅ | ✅ | ✅ | ✅ |
| Blueprint support | ❌ | ❌ | ✅ | ❌ |

---

## License

MIT

---

## Support

For issues, questions, or contributions, please contact the Cloudfort team.
