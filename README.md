# CloudfortCallum — Swift SDK for Callum Voice

> **نام ماژول:** این پکیج با نام `CloudfortCallum` منتشر می‌شود (همان نامی که در
> مستندات عمومی cloudfort.ir آمده است). اگر نسخه‌های قدیمی‌تر را با نام
> `CallumVoice` دیده‌اید، همان کد است با نام جدید؛ فقط `import CloudfortCallum`
> را بنویسید. — The SPM product, target and pod are all `CloudfortCallum`;
> `import CloudfortCallum` is the documented entry point.

A **Swift library** for iOS, iPadOS, macOS, visionOS (and tvOS/watchOS, reduced)
real-time voice communication over the Callum Go relay. Implements
**Callum protocol v2**: authenticated UDP data plane (Network.framework) with a
WebSocket fallback, shared v2 framing on both, Opus with in-band FEC when the
codec dependency is linked, noise gate, spatial per-peer audio, measured RTT,
and honest degraded/codec events when a platform capability does not exist.
All **microphone capture**, **audio playback**, **connection**, **multi-peer
audio mixing**, **speaking detection**, and **room management** logic is
implemented in this library.

---

## Quick start (the published snippet, verbatim)

```swift
// Works on iOS, iPadOS, macOS, visionOS
import CloudfortCallum

let client = CallumClient(apiKey: "vc_live_YOUR_API_KEY")
try await client.joinRoom("game-lobby")
```

`CallumClient` is the async/await façade the docs advertise:

- `init(apiKey:)` needs nothing else — server defaults to `callem.cloudfort.ir`
  over wss, protocol v2 is on, and a per-install peer id is generated and
  persisted (pass `server:`/`peerId:`/`configure:` to override).
- `connect()`, `joinRoom(_:)`, `leaveRoom()`, `enableMic()`, `disableMic()`,
  `toggleMic()` are `async throws`; `disconnect()`/speaker toggles are `async`.
- Synchronous surface: `peers`, `isPeerSpeaking(_:)`, `currentRoom`,
  `latencyMicros`/`latencyMs`, `transport`, `codec`, `getStats()`,
  `setPosition`/`setListenerYaw`/`setPeerPosition`, `setNoiseGateEnabled`.
- The callback style still works: `addEventListener(_:)` receives every
  `VoiceEventListener` event (`VoiceClient` remains the low-level API).

---


## Protocol v2 (what runs by default)

```
[1B magic=0xCF][1B version=0x02][1B type][1B roomLen][room UTF-8][1B peerLen][peer UTF-8][payload]
```

- **Types**: 01 handshake, 02 audio, 03 spatial, 04 ping, 05 pong, 06 bye, 07 ack, 08 error.
- **Audio payload**: `[4B big-endian seq][Opus packet | int16-LE mono PCM]`.
- Room/peer ids are UTF-8 (Persian room names round-trip), clamped to 255 bytes
  on a code-point boundary — never a mid-character cut, never ASCII folding.
- The byte layout is identical to the Go relay, the Java, .NET/Unity and web
  SDKs; the shared hex vectors are asserted in `Tests/CloudfortCallumTests`.
- **Transport**: on join the relay issues a `udp_token`; the SDK opens an
  `NWConnection` (`.udp`) and handshakes with token + room + codec. If UDP is
  refused or unavailable the same frames ride WebSocket binary messages.
  `getTransport()` reports which one carries audio; `isUsingUdp()` says if the
  UDP plane is up. Which of these the client *may* use is a first-class
  switch — see [Transport selection](#transport-selection-udp--websocket).

### Transport selection (UDP ⇄ WebSocket)

`CallumTransportMode` is the canonical, cross-SDK switch for the audio data
plane (same name and semantics in the Flutter, .NET/Unity, Java/Unreal and
web SDKs). Three ways to flip it — all equivalent:

```swift
// 1. One variable on the config.
var config = VoiceConfig(server: "callem.cloudfort.ir", apiKey: key, peerId: id)
config.transportMode = .udp

// 2. Different object construction.
let client = CallumClient(apiKey: key)                  // .auto — today's behaviour
let overUdp = CallumClient(apiKey: key, transportMode: .udp)
let overWs  = CallumClient(apiKey: key, transportMode: .webSocket)

// 3. A checkbox at runtime (applies on the next join, never tears down a live session).
client.setTransportMode(.webSocket)
client.setUdpEndpointOverride(host: "194.62.43.188", port: 1111)
```

| Mode | On a relay `udp_token` | Audio carrier if UDP cannot come up |
| --- | --- | --- |
| `.auto` (default) | bind UDP; silently keep WebSocket on failure | WebSocket, byte-identical v2 framing |
| `.webSocket` | never opens a UDP socket | WebSocket, byte-identical v2 framing |
| `.udp` | bind UDP, **required** | no audio over WebSocket; `onTransportDegraded` names the failure (once per session, then per the handshake report) |

`VoiceConfig.enableUdp` remains the coarse legacy off-switch: `false` disables
UDP in every mode; when `true`, `transportMode` is the authority.

**Why the endpoint overrides exist (measured):** the hosted control plane is
served behind a domain/reverse proxy (`callem.cloudfort.ir`) while UDP only
answers on the raw public IP (`194.62.43.188:1111`) — an HTTP reverse proxy
cannot carry UDP — so `udpHostOverride` ("" = advertised host) and
`udpPortOverride` (0 = advertised port) pin the UDP endpoint independently of
the advertised one. The v2 wire framing is byte-identical on either carrier;
the three canonical hex vectors in `CallumProtocolTests` stay untouched.

### Noise gate

`NoiseGate` (adaptive floor + hangover, ported from Java/.NET) drops silence
before it reaches the encoder/network; `getMicrophoneLevel()` exposes the last
measured RMS. Toggle at runtime with `setNoiseGateEnabled(_:)`.

### Spatial audio

Peer positions arrive on the spatial channel (type 03, JSON
`{"x":…,"y":…,"z":…,"gain":…}`). Locally, each peer is placed on its own
`AVAudioEnvironmentNode` (position, distance model, equal-power panning), so
the platform does the mixing; `setPosition`/`setListenerYaw` publish your
location, `setPeerPosition(peerId:x:y:z:gain:)` overrides placement, and
`gainsFor(x:y:z:gain:)` returns transport-independent Stereo gains for apps
that mix themselves. `onPeerMoved` fires for every remote update.

### RTT and stats

`getLatencyMicros()` / `getLatencyMs()` (or `client.latencyMicros` on
`CallumClient`) return a **measured** round-trip time (UDP ping/pong, or WS
`ping`/`pong` before the UDP plane is up); `onLatencyMeasured` fires as new
samples arrive. After every measured round trip the SDK also reports the
number back to the relay on the control channel
(`{"type":"stats","rtt_us":…}`, throttled to ~2 s — same as the .NET, Unity,
Java and web SDKs), which is what the live dashboard renders.

**About the "Latency: 4ms" figure on the site:** this SDK never hardcodes or
models a latency number. 4 ms is an order-of-magnitude of what the UDP plane
measures on a well-connected device near the relay; what your app sees is
always the per-session measurement above (`getStats().latencyMicros`), which
will be larger on congested networks. The site's number is not a promise this
library fabricates.

`getStats()` returns a `VoiceStats` snapshot:
transport, codec, frames received, `packetsLost`, `framesConcealed`,
`framesEncoded`, `bytesTransmitted`, `inbandFec`, and per-effect
`echoCancellation/noiseSuppression/autoGainControl` **applied** flags read
back from AVAudioEngine — plus `missingPlatformEffects`.

---

## Opus codec requirement (exact build steps)

**About the "Codec: Opus HD" claim:** Opus on the wire requires a real libopus
at build time — via the `CloudfortCallum/Opus` CocoaPods subspec or your own
Opus module in an SPM build. Without it the SDK carries **48 kHz 16-bit PCM
inside the same v2 framing** (visually identical transport, heavier payload)
and says so through `onCodecChanged("pcm16")` + a degraded event. Check
`client.codec` to know which one you actually have.

Apple exposes **no public Opus encoder**: `kAudioFormatOpus` is a decode-only
format in AudioToolbox/AVAudioConverter (verified against
developer.apple.com, 2026-12-04). This SDK therefore needs a real libopus at
build time. Nothing is faked: without it the SDK carries **PCM inside v2
framing** and raises `onTransportDegraded` / `onCodecChanged` so the app knows
why the wire is heavier.

**CocoaPods** — enable the Opus subspec explicitly (it is *not* a default
subspec, because the pod name that ships libopus must be verified against your
environment first — see the comment in `CloudfortCallum.podspec`):

```ruby
pod 'CloudfortCallum', '~> 0.0.1'                       # Core: PCM-in-v2, dependency-free
pod 'CloudfortCallum/Opus', '~> 0.0.1'                  # + libopus (set the verified pod name in the subspec)
```

**Swift Package Manager** — SPM stays dependency-free; bring your own Opus:

1. Provide an Opus library exposed to Swift as module `Opus`, `COpus`, or
   `libopus` (e.g. an Opus XCFramework, or a C-shim target with a modulemap
   linking `libopus`).
2. Add `.define("CALLUM_LIBOPUS", to: "1")` to your target's `swiftSettings`
   (or pass `-D CALLUM_LIBOPUS` via `SWIFT_ACTIVE_COMPILATION_CONDITIONS`).
3. `Codec/LibopusBackend.swift` compiles in only when both the flag and the
   module import exist; `OpusCodec.isAvailable` then reports true and the room
   codec `opus` actually reaches the encoder (FEC/DTX/loss-perc configured via
   `opus_encoder_ctl`, with read-backs surfaced in `VoiceStats`).

**Verifying it is real** — run the XCTest target:

```
xcodebuild test -scheme swift-callum-voice -destination 'platform=iOS Simulator,name=iPhone 15'
```

`OpusCodecTests` self-skips (`XCTSkip`) with the reason "libopus is not linked
into this build" when the dependency is absent, and asserts frame sizes, FEC
read-back and concealment counters when present. `CallumProtocolTests` (wire
vectors, clamp, seq) never depend on the codec.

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
│        CloudfortCallum Swift SDK                         │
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
(repo root = swift-callum-voice.git)
├── Package.swift                          # SPM manifest; product = CloudfortCallum
├── CloudfortCallum.podspec                # CocoaPods spec, version 0.1.1
├── Sources/
│   └── CloudfortCallum/
│       ├── CallumClient.swift             # Published async/await facade (init(apiKey:), joinRoom, …)
│       ├── VoiceClient.swift              # Core logic: WebSocket/UDP, room, mixing, speaking detection
│       ├── VoiceChannelV2.swift           # v2 data plane: gate, codec, UDP/WS, RTT, stats reports
│       ├── VoiceConfig.swift              # Connection settings (server, API key, sample rate)
│       ├── VoiceClientState.swift         # Connection states (disconnected → connected → inRoom)
│       ├── VoiceEventListener.swift       # Event callback protocol
│       ├── VoiceStats.swift               # Measured snapshot type
│       ├── AudioEngine.swift              # AVAudioEngine capture/playback + host-engine bridge
│       ├── Wire/CallumProtocol.swift      # v2 framing + canonical vectors
│       ├── Transport/UdpDataChannel.swift # Network.framework UDP plane
│       ├── Audio/…                        # NoiseGate, SpatialField
│       └── Codec/…                        # OpusCodec + gated LibopusBackend
├── Tests/CloudfortCallumTests/            # Wire vectors (shared with Go/Java/web), gate, channel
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

Legacy v1 (used only when the relay does not negotiate v2):

```
[1B RoomLen][RoomID][1B PeerLen][PeerID][PCM Audio Data]
```

Protocol v2 (default — see [Protocol v2](#protocol-v2-what-runs-by-default)):

```
[1B 0xCF][1B 0x02][1B type][1B roomLen][room][1B peerLen][peer][payload]
audio payload: [4B big-endian seq][Opus packet | int16-LE mono PCM]
```

- **PCM Format**: 16-bit signed integer, mono, 48 kHz
- v2 frames are byte-identical on UDP datagrams and WebSocket binary messages

---

## Installation

### Swift Package Manager — iOS / iPadOS / macOS / visionOS

Add the package to your `Package.swift` or use Xcode's **File > Add Packages**:

```swift
dependencies: [
    .package(url: "https://github.com/Cloudfort-Tech/swift-callum-voice.git", from: "0.0.1")
]
```

…then link the `CloudfortCallum` product to your target.

Release floor: ask for `from: "0.1.0"`. The tags below it are a trap for different
reasons — `0.0.3` predates the `CallumVoice` → `CloudfortCallum` rename, so
`import CloudfortCallum` fails on it, and `0.0.4` carries protocol v2 but not the
`CallumTransportMode` switch. `0.1.0` is the release the docs describe.

Or add to your Xcode project:
1. **File > Add Packages...**
2. Enter the repository URL
3. Select version and add to your target

### CocoaPods

The podspec ships at `0.1.1`, so pin it explicitly (`:tag`/`:commit` if you track the
branch) until the spec is published to a pod repo:

```ruby
pod 'CloudfortCallum', '~> 0.0.1'
```

`CloudfortCallum/Core` is the pure-Swift transport; the `Opus` subspec adds the
`libopus` dependency and enables the gated codec backend (see
[Opus codec requirement](#opus-codec-requirement-exact-build-steps)).

### Manual Installation

Copy the `Sources/CloudfortCallum` folder into your project.

---

## Quick Start

The published quickstart, runnable as-is:

```swift
// Works on iOS, iPadOS, macOS, visionOS
import CloudfortCallum

let client = CallumClient(apiKey: "vc_live_YOUR_API_KEY")
try await client.joinRoom("game-lobby")
```

With the async surface plus callbacks:

```swift
import CloudfortCallum

final class Room: VoiceEventListener {
    func run() async throws {
        let client = CallumClient(apiKey: "vc_live_YOUR_API_KEY")
        client.addEventListener(self)

        try await client.joinRoom("game-lobby")   // connects first if needed
        try await client.enableMic()

        print("transport:", client.transport)      // "udp" | "websocket"
        print("codec:", client.codec)              // "opus" | "pcm16" (measured truth)
        print("rtt:", client.latencyMs, "ms")      // measured per session

        // Spatial field:
        client.setPosition(x: 0, y: 0, z: 0, gain: 1)
        client.setListenerYaw(radians: .pi / 2)

        try await client.leaveRoom()
        await client.disconnect()
        client.dispose()
    }

    func onPeerJoined(peerId: String) { print("peer joined:", peerId) }
    func onCodecChanged(codec: String) { print("room codec:", codec) }
    func onTransportDegraded(reason: String) { print("degraded:", reason) }
}
```

<details>
<summary>Low-level style (VoiceClient + VoiceConfig, unchanged since v1 of this SDK)</summary>

```swift
import CloudfortCallum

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

</details>

---

## Complete Example

A full-featured voice chat view controller:

```swift
import UIKit
import CloudfortCallum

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

### CallumClient (published entry point — async/await primary)

| Member | Kind | Description |
|--------|------|-------------|
| `init(apiKey:server:peerId:operationTimeout:configure:)` | — | API key alone is enough; defaults: `callem.cloudfort.ir`, wss, v2 on, persisted generated peer id |
| `connect()` | `async throws` | Open the control connection (idempotent) |
| `joinRoom(_:)` | `async throws` | Connect if needed, join, settle on the join event |
| `leaveRoom()` | `async throws` | Leave the current room |
| `disconnect()` | `async` | Bye + teardown |
| `enableMic()` / `disableMic()` / `toggleMic()` | `async throws` | Uplink control (mic requires a room) |
| `enableSpeaker()` / `disableSpeaker()` / `toggleSpeaker()` | `async` | Output routing |
| `addEventListener(_:)` / `removeEventListener(_:)` | — | Callback surface (`VoiceEventListener`) |
| `peers`, `isPeerSpeaking(_:)`, `currentRoom`, `state`, `isConnected`, `isInRoom`, `isMicEnabled` | sync | Room/session state |
| `transport`, `codec`, `latencyMicros`, `latencyMs`, `microphoneLevel`, `degradedReason`, `getStats()` | sync | Measured values, never presets |
| `setPosition(x:y:z:gain:)`, `setListenerYaw(radians:)`, `setPeerPosition(peerId:x:y:z:gain:)`, `gainsFor(x:y:z:gain:)`, `setNoiseGateEnabled(_:)` | sync | Spatial field + gate |
| `attachAudioIO(to:)` / `detachAudioIO()` / `onPeerAudio` / `pushMicrophoneSamples(_:)` | sync | AudioKit / own-engine bridge (see below) |
| `dispose()` | — | Release all resources |

Async operations wait for the corresponding delegate event and throw
`CallumClientError` on rejection or after a 10 s timeout (configurable via
`operationTimeout`).

### AudioKit compatibility — what is actually implemented

The site's bullet "AudioKit Compatible — Works seamlessly with AudioKit and
AVFoundation" is implemented as an **integration bridge, not a dependency**:

- `attachAudioIO(to: AVAudioEngine)` — installs the capture tap on *your*
  engine (AudioKit's `AudioEngine` is an `AVAudioEngine` subclass) instead of
  the SDK starting its own; `enableMic()` then transmits what the host graph
  captures.
- `onPeerAudio = { peerId, samples in … }` — decoded 48 kHz mono Int16 peer
  PCM is delivered to you instead of the SDK's mixing graph, so you can play
  it through AudioKit nodes.
- `pushMicrophoneSamples(_:)` — skip taps entirely and push frames.

No AudioKit pod/package is required or linked, and **no AudioKit-integrated
end-to-end run has been performed from this environment** — the bridge is
AVFoundation-level and honest about it. If you want the SDK to own audio I/O,
just don't use these hooks.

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
| `useTls` | `Bool?` | `nil` | `nil` = WSS, except for `localhost`, `*.local` and bare IP addresses. Set `false` for a plain relay behind a domain name |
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

### وضعیت راستی‌آزمایی (verification status)

همه‌ی ادعاهای صفحه‌ی مستندات در این SDK یا با کد واقعی پشتیبانی می‌شوند یا
صریحاً مشروط شده‌اند: نام پکیج/ماژول و قطعه‌ی Quick Start دقیقاً همان چیزی
است که در سایت منتشر شده؛ عدد Latency فقط اندازه‌گیری زنده‌ی هر نشست است
(ping/pong) و در SDK هیچ عدد ثابتی ساختگی نیست؛ Codec: Opus تنها با لینک
libopus واقعی فعال می‌شود و در غیر این صورت PCM داخل همان قاب‌بندی v2
می‌رود و رویداد degraded صادر می‌شود؛ پل AudioKit فقط AVFoundation است و
ادعای تست‌شده با خود AudioKit نمی‌کنیم. این مخزن روی ماشین توسعه‌دهنده با
Swift toolchain کامپایل نشده (ابزار Xcode در دسترس نبود)؛ قبل از انتشار
tag 0.1.1 حتماً روی macOS/Xcode بیلد و تست بگیرید.

(English: nothing here is compile-verified on the authoring machine — there
is no Swift toolchain available. Build and run `Tests/CloudfortCallumTests`
on macOS/Xcode before tagging `0.1.1` and pushing the podspec.)

### انتخاب پروتکل انتقال (UDP یا WebSocket)

`CallumTransportMode` کلید رسمی و یکسان در همه SDKهای Callum برای انتخاب
محلِ عبور صداست: حالت `auto` (پیش‌فرض، همان رفتار همیشگی — در صورت دریافت
`udp_token` از رله، UDP باز می‌شود و در غیر این صورت صدا روی همان WebSocket
با قاب‌بندی بایت‌به‌بایت v2 می‌ماند)؛ حالت `webSocket` هرگز سوکت UDP باز
نمی‌کند، حتی اگر توکن صادر شود؛ و حالت `udp` یعنی UDP الزامی است: فریم‌های
صدا هرگز روی WebSocket فرستاده نمی‌شوند و ناتوانی در برقراری UDP به‌صورت
صریح و بلند از طریق `onTransportDegraded` گزارش می‌شود، نه با تنزل بی‌صدا.
این حالت را می‌توان با یک متغیر در `VoiceConfig`، با ساخت شیء متفاوت
(`CallumClient(apiKey:transportMode:)`) یا هنگام اجرا با
`setTransportMode(_:)` تغییر داد — آخرین حالت در ورود بعدی به اتاق اعمال
می‌شود و نشست زنده را بی‌دلیل نمی‌شکند.

دو پارامتر `udpHostOverride` و `udpPortOverride` برای این لازم هستند:
کنترل‌پلین میزبان پشت دامنه/پراکسی معکوس (`callem.cloudfort.ir`) سرو می‌شود،
در حالی که UDP فقط روی IP خام (`194.62.43.188:1111`) پاسخ می‌دهد و پراکسی
HTTP قادر به انتقال UDP نیست؛ مقدار خالی/صفر یعنی همان مقدار اعلام‌شده توسط
رله. تست‌های `TransportModeTests` با ابزار Swift در ماشین نویسنده اجرا نشده‌اند
(بازبینی ایستا) و باید روی macOS/Xcode اجرا شوند.

### What is measured vs. what is a platform limit

- **Measured by this SDK, on your device, at runtime:** round-trip latency
  (`getLatencyMicros`, UDP ping/pong or WS pong), frames received/encoded,
  packets lost from sequence gaps, concealed-frame counts, payload bytes,
  microphone RMS (noise gate), and which platform audio effects actually
  attached (read back from `AVAudioEngine`/`AVAudioInputNode`).
- **Inherited measurements (from the 2026-12-04 Java/.NET measurement run, not
  re-measured here):** one 48 kHz mono 20 ms speech frame at 24 kbps with
  in-band FEC measured **49–86 bytes** (~34 kbps on the wire) versus
  **768 kbps** for PCM; DTX collapses silence to ~1 byte. Swift-side numbers
  are «تخمین»/estimate until the XCTest codec cases run on real hardware with
  libopus linked.
- **Platform limits, not SDK achievements:** audio I/O granularity, the
  voice-processing unit's behavior, and mic permission latency belong to iOS;
  no Swift-side sub-10 ms end-to-end figure has been measured, so none is
  claimed. AEC/NS attach together (one documented API call); an NS that was
  requested but did not attach appears in `missingPlatformEffects`.

### Audio Format

- **Protocol v2 (default):** Opus 20 ms frames with in-band FEC when the
  codec dependency is linked; otherwise int16 little-endian mono PCM inside
  the same v2 framing (plus a degraded event — never a silent lie).
- **Legacy v1 (fallback against pre-v2 relays):** PCM 16-bit signed, mono,
  48 kHz, ~768 kbps.

### Minimum Platform Versions

- **iOS**: 13.0+ (iPadOS ships with the `.iOS` platform)
- **macOS**: 11.0+
- **visionOS**: 1.0+ (declared; the visionOS audio-session path has not been
  run on device from this toolchain — see note below)
- **tvOS**: 13.0+
- **watchOS**: 6.0+ (capture/stats and the PCM sink only; no mixing or
  spatial playback — `AVAudioEnvironmentNode` is unavailable)

### Dependencies

- **AVFoundation** — audio capture, playback graph, voice processing
- **Network** — UDP data plane (`NWConnection`)
- **Foundation** — WebSocket signaling, JSON, timers
- **libopus** (optional, via CocoaPods `Opus` subspec or your own module) —
  the only way Opus encode/decode can exist on Apple platforms; see
  [Opus codec requirement](#opus-codec-requirement-exact-build-steps)

### Thread Safety

- All event callbacks are dispatched on the **main thread**
- You can safely update UI directly in event handlers
- Audio capture and playback run on **background threads**
- The UDP channel owns a private serial queue; codec state is lock-guarded

### Lifecycle Management

- Call `client.dispose()` in `deinit` or `viewWillDisappear()`
- The SDK automatically stops mic, playback, UDP and WebSocket on disconnect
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
