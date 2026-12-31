// Copyright Cloudfort. All Rights Reserved.

import Foundation

/// Protocol v2 data plane: Opus carried over an authenticated UDP channel, with
/// the WebSocket control connection as the fallback path and the same framing on
/// both. One instance is owned by `VoiceClient`.
///
/// Port of `VoiceChannelV2` (Java), `Callum.Voice.VoiceChannelV2` (.NET/Unity)
/// and `web/callum-v2.js`.
final class VoiceChannelV2 {
    /// Writes produced by the channel onto the control connection.
    protocol Control: AnyObject {
        func sendText(_ json: String)
        func sendBinary(_ data: Data)
    }

    protocol Listener: AnyObject {
        /// Decoded PCM for a peer, ready for the playback engine.
        func onPcmReady(peerId: String, samples: [Int16])
        /// A remote peer moved in the spatial field.
        func onPeerPosition(peerId: String, x: Float, y: Float, z: Float)
        /// The relay refused the v2 upgrade or the data plane failed.
        func onDegraded(_ reason: String)
        /// The room's negotiated codec ("opus" or "pcm16") is now pinned.
        func onCodecConfigured(_ roomCodec: String)
        /// The relay named the room's current members in its `hello_ack` /
        /// `join_ack`. A peer that has not spoken yet is still in the room, and a
        /// client that only lists the streams it can hear reports an empty call.
        func onPeersListed(_ peers: [String])
    }

    private let configLock = NSLock()
    /// Not a constant: `CallumClient.setTransportMode` / `setUdpEndpointOverride`
    /// mutate the transport selection between joins. Guarded by `configLock`.
    private var config: VoiceConfig

    /// Test seam: replaces the UDP data channel construction so the transport
    /// mode gate can be asserted without a live relay. Production never sets it.
    var udpChannelFactory: () -> UdpDataChannel = { UdpDataChannel() }

    /// The transport mode this session was joined under. Captured at
    /// `setRoom`/`announce` so a mid-session flip applies on the next join
    /// rather than tearing the live plane down underneath the audio path.
    private var sessionMode: CallumTransportMode = .auto
    private var udpRequiredReported = false
    private weak var control: Control?
    private weak var listener: Listener?
    private let udpQueue = DispatchQueue(label: "ir.cloudfort.callum.channel")

    let gate = NoiseGate()
    let field = SpatialField()

    /// Hook so a codec flip can also reset the playback engine; VoiceClient wires it.
    var onPeersCleared: (() -> Void)?

    private let lock = NSLock()
    private var decoders: [String: OpusCodec.Decoder] = [:]
    private var encoder: OpusCodec.Encoder?
    private var udp: UdpDataChannel?
    /// Counts data-plane attempts. A handshake that finishes after its room was left
    /// carries an old number and is closed instead of becoming the current plane.
    private var udpEpoch = 1
    private var bindingEpoch = 0
    private var sendSeq: UInt32 = 0
    private var room = ""
    private var roomCodecValue = CallumProtocol.codecOpus
    private var roomUsesOpus = true
    private var udpToken = ""
    private var udpHost = ""
    private var udpPort = 0
    private var pingSentNs: Int64 = 0
    private var activeFlag = false
    private var latencyNanosValue: Int64 = 0
    private var receiveUnsupportedReported = false
    private var transmitUnsupportedReported = false
    private var audioFramesReceivedValue = 0
    private var encodeFailuresReported = false
    private var lastStatsReportNs: Int64 = 0

    /// The dashboard shows this peer's RTT only if we report it back: the Go
    /// relay records WS-peer latency solely from `{"type":"stats","rtt_us":N}`
    /// control messages (a pong tells the client nothing the server can see).
    /// Throttled to ~every 2 s because probes run on a timer; identical to the
    /// .NET/Unity/Java/web SDKs.
    static let statsReportIntervalNs: Int64 = 2_000_000_000

    init(config: VoiceConfig, control: Control?, listener: Listener?) {
        self.config = config
        self.control = control
        self.listener = listener

        gate.isEnabled = config.enableNoiseGate
        if config.noiseGateThreshold > 0 { gate.threshold = config.noiseGateThreshold }
        gate.hangoverMs = max(0, config.noiseGateHangoverMs)
        field.minDistance = config.spatialMinDistance
        field.maxDistance = config.spatialMaxDistance
    }

    /// Announces v2 support on the handshake URL.
    func queryParams() -> String {
        let codec = wantedCodecName
        let spatial = config.enableSpatialAudio ? 1 : 0
        return "&proto=2&codec=\(codec)&frame_ms=\(config.opusFrameMilliseconds)&spatial=\(spatial)"
    }

    /// The codec to ask a room for. The first joiner pins it for everyone, so a build
    /// without libopus must not pin one that it can neither send nor play.
    var wantedCodecName: String {
        return config.useOpus && OpusCodec.isEncodeSupported() && OpusCodec.isDecodeSupported()
            ? CallumProtocol.codecOpus : CallumProtocol.codecPcm16
    }

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeFlag
    }

    var hasUdp: Bool {
        lock.lock()
        let channel = udp
        lock.unlock()
        return channel?.isBound ?? false
    }

    var transportName: String {
        return hasUdp ? "udp" : "websocket"
    }

    var codecName: String {
        lock.lock()
        defer { lock.unlock() }
        return codecNameLocked()
    }

    private func codecNameLocked() -> String {
        return encoder != nil ? CallumProtocol.codecOpus : CallumProtocol.codecPcm16
    }

    var latencyNanos: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return latencyNanosValue
    }

    // MARK: - Room negotiation

    // MARK: - Transport selection (UDP vs WebSocket data plane)

    /// Applies the transport mode on the next join (`setRoom`/`announce`
    /// re-capture it). A live session is not torn down: its bound plane keeps
    /// carrying audio until leave/disconnect, exactly like a renewed token.
    func setTransportMode(_ mode: CallumTransportMode) {
        configLock.lock()
        config.transportMode = mode
        configLock.unlock()
    }

    /// Pin the UDP endpoint independently of what the relay advertises.
    /// Empty host / zero port mean "use the advertised value". Applies to the
    /// next bind attempt.
    func setUdpEndpointOverride(host: String, port: Int) {
        configLock.lock()
        config.udpHostOverride = host
        config.udpPortOverride = port
        configLock.unlock()
    }

    /// Locked snapshot of the transport-selection fields (the rest of
    /// `config` is written only before `init` completes).
    private func transportSnapshot() -> (mode: CallumTransportMode, hostOverride: String, portOverride: Int) {
        configLock.lock()
        defer { configLock.unlock() }
        return (config.transportMode, config.udpHostOverride, config.udpPortOverride)
    }

    func setRoom(_ roomId: String) {
        lock.lock()
        let changed = room != roomId
        lock.unlock()
        if changed { closeUdp() } // that data plane was authenticated for the old room
        lock.lock()
        room = roomId
        sessionMode = transportModeValue()
        udpRequiredReported = false
        lock.unlock()

        // The relay pushes its token at connect, before a room has been chosen, and
        // only re-pushes it at the half-life. A client that binds on the token alone
        // therefore never reaches UDP in the room it actually joined.
        bindUdp()
    }

    private func transportModeValue() -> CallumTransportMode {
        configLock.lock()
        defer { configLock.unlock() }
        return config.transportMode
    }

    /// Pin the negotiated codec. The room's first joiner decides it, so a late
    /// joiner has to follow rather than insist: Opus and PCM frames never mix.
    /// The ack's codec/frame_ms are authoritative for the room — every peer
    /// transmits what the room agreed, and a client that cannot do it emits a
    /// degraded event instead of silently sending something else.
    func configureRoom(_ codec: String) {
        lock.lock()
        let roomCodec = codec.isEmpty ? CallumProtocol.codecOpus : codec
        roomCodecValue = roomCodec
        let usesOpus = roomCodec == CallumProtocol.codecOpus
        roomUsesOpus = usesOpus

        var degraded: String?
        var clearedPeers = false

        let wantOpus = usesOpus && config.useOpus
        if wantOpus && encoder == nil && OpusCodec.isEncodeSupported() {
            do {
                encoder = try OpusCodec.Encoder(
                    sampleRate: config.sampleRate,
                    frameMilliseconds: config.opusFrameMilliseconds,
                    bitrateBitsPerSecond: config.opusBitrate,
                    complexity: config.opusComplexity,
                    inbandFec: config.enableOpusFec,
                    expectedPacketLossPercent: config.expectedPacketLossPercent,
                    dtx: config.enableOpusDtx)
            } catch {
                // Encoding is a codec-availability question, not a session
                // failure: the frame payload becomes PCM inside v2 and the app
                // hears why.
                degraded = "opus encode unavailable: \(error)"
            }
        } else if !wantOpus && encoder != nil {
            encoder = nil
            decoders.removeAll()
            clearedPeers = true
        }

        // v2 framing carries PCM too, so the channel is live as soon as the
        // relay has answered the handshake with a codec.
        activeFlag = true
        let configured = codecNameLocked()
        lock.unlock()

        if let degraded = degraded { listener?.onDegraded(degraded) }
        if clearedPeers { onPeersCleared?() }
        listener?.onCodecConfigured(configured)
    }

    // MARK: - Control channel

    @discardableResult
    func onControlText(_ text: String) -> Bool {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else {
            return false
        }

        switch type {
        case "udp_token":
            lock.lock()
            udpToken = json["token"] as? String ?? ""
            udpHost = json["host"] as? String ?? ""
            udpPort = json["port"] as? Int ?? 0
            lock.unlock()
            if let codec = json["room_codec"] as? String { configureRoom(codec) }
            bindUdp()
            return true

        case "hello_ack", "join_ack":
            if let codec = json["codec"] as? String { configureRoom(codec) }
            // The relay names the room's members in this answer. Without it a peer
            // only becomes visible once its audio arrives, so a room where nobody is
            // talking reads as "no peers" on this SDK while a browser lists them fine.
            // An ack that answers a room this client already left must not repopulate
            // the list, so the room it echoes is checked when it carries one.
            lock.lock()
            let currentRoom = room
            lock.unlock()
            if !currentRoom.isEmpty,
               let listed = json["peers"] as? [Any],
               (json["room"] as? String).map { $0 == currentRoom } ?? true {
                // The relay may list this client too; its own id is not a peer.
                let others = listed.map { "\($0)" }.filter { !$0.isEmpty && $0 != config.peerId }
                if !others.isEmpty { listener?.onPeersListed(others) }
            }
            bindUdp()
            return true

        case "pong":
            lock.lock()
            if pingSentNs != 0 {
                latencyNanosValue = max(0, UdpDataChannel.nowNanos() - pingSentNs)
                pingSentNs = 0
            }
            lock.unlock()
            // WS plane: echo the fresh measurement back for the dashboard.
            reportLatency()
            return true

        case "error":
            listener?.onDegraded(json["error"] as? String ?? "server rejected v2")
            return true

        default:
            // Not a control message this channel understands.
            return false
        }
    }

    /// Declares v2 intent so the relay pins the room codec and issues a UDP token.
    func announce() {
        lock.lock()
        sessionMode = transportModeValue()
        lock.unlock()
        let json: [String: Any] = [
            "type": "hello",
            "proto": 2,
            "codec": wantedCodecName,
            "frame_ms": config.opusFrameMilliseconds,
            "spatial": config.enableSpatialAudio,
            "bitrate_bps": config.opusBitrate,
            "client_ts_ns": UdpDataChannel.nowNanos()
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: json, options: []),
              let string = String(data: data, encoding: .utf8) else { return }
        control?.sendText(string)

        // The token usually arrives while the client is still in the lobby, so the join
        // is what brings the data plane up.
        bindUdp()
    }

    private func bindUdp() {
        lock.lock()
        let mode = sessionMode
        lock.unlock()
        let transport = transportSnapshot()
        // `webSocket` forbids the plane even when the relay issues a token;
        // `auto` and `udp` bind on a token. `enableUdp == false` is the coarse
        // off switch for both. The wire framing is unchanged either way.
        guard config.useProtocolV2 && config.enableUdp && mode != .webSocket else { return }

        lock.lock()
        let token = udpToken
        let advertisedHost = udpHost
        let advertisedPort = udpPort
        let room = self.room
        let peer = config.peerId
        let wantsOpus = encoder != nil
        lock.unlock()

        // The hosted control plane is served behind a domain/reverse proxy
        // while UDP only answers on a raw public IP, so the endpoint can be
        // pinned independently of what the relay advertises.
        let host = transport.hostOverride.isEmpty ? advertisedHost : transport.hostOverride
        let port = transport.portOverride != 0 ? transport.portOverride : advertisedPort

        guard !token.isEmpty, !host.isEmpty, port != 0,
              !room.isEmpty, !peer.isEmpty else { return }

        // A renewed token (the relay pushes one before the old one expires) only has to be
        // stored: tearing down a socket that already authenticated would drop audio for a
        // round-trip that is already live, and a second bind would race the first.
        lock.lock()
        if udp != nil || bindingEpoch == udpEpoch { lock.unlock(); return }
        let epoch = udpEpoch
        bindingEpoch = epoch
        lock.unlock()

        let channel = udpChannelFactory()
        channel.onAudio = { [weak self] peerId, seq, frame in
            self?.handleAudioPayload(peerId: peerId, seq: seq, frame: frame)
        }
        channel.onSpatial = { [weak self] peerId, payload in
            self?.handleSpatialJson(peerId: peerId, data: payload)
        }
        channel.onRoundTrip = { [weak self] nanos in
            guard let self = self else { return }
            self.lock.lock()
            self.latencyNanosValue = nanos
            self.lock.unlock()
            // UDP plane: the round trip lives there, but the control channel
            // is where the relay records peer latency.
            self.reportLatency()
        }
        channel.onAcknowledged = { [weak self] codec, _ in
            self?.configureRoom(codec)
        }
        channel.onFailed = { [weak self, weak channel] reason in
            guard let self = self else { return }
            self.lock.lock()
            guard epoch == self.udpEpoch else { self.lock.unlock(); return } // that room was left already
            let wasCarrying = self.udp != nil && self.udp === channel
            if wasCarrying { self.udp = nil }
            self.lock.unlock()
            if wasCarrying {
                // It was working and died (network change): ask for one fresh attempt. If that
                // fails too, the relay's next renewed token tries again.
                channel?.close()
                self.control?.sendText("{\"type\":\"udp_token_refresh\"}")
            }
            self.listener?.onDegraded("udp: \(reason)")
        }

        let codec = wantsOpus ? CallumProtocol.codecOpus : CallumProtocol.codecPcm16
        let frameMs = config.opusFrameMilliseconds
        let spatial = config.enableSpatialAudio
        let bitrate = config.opusBitrate
        let timeout = max(1, config.udpHandshakeTimeoutSeconds)

        // bind() blocks waiting for the ack, and the ack handler re-enters
        // this channel, so it runs off the caller's thread.
        udpQueue.async {
            let ok = channel.bind(host: host, port: UInt16(truncatingIfNeeded: port), token: token,
                                  room: room, peer: peer, codec: codec, frameMs: frameMs,
                                  spatial: spatial, bitrateBitsPerSecond: bitrate,
                                  timeoutSeconds: timeout)
            self.lock.lock()
            let current = epoch == self.udpEpoch
            let accepted = ok && current && channel.isBound
            if accepted { self.udp = channel }
            if self.bindingEpoch == epoch { self.bindingEpoch = 0 }
            self.lock.unlock()
            guard !accepted else { return }

            channel.close()
            // In `udp` mode the frame never rides the WebSocket, so the
            // failure has to be named, not smoothed over. `auto` keeps the
            // historic silent-keep-WS behaviour (framing identical).
            if mode == .udp && current {
                self.listener?.onDegraded("udp transport required: handshake to \(host):\(port) failed; audio is not falling back to the WebSocket carrier")
            }
        }
    }

    // MARK: - Binary frames

    /// Consume a binary frame. Returns false for legacy v1 payloads so the client
    /// can still talk to a server that predates protocol v2.
    func tryHandleBinary(_ data: Data) -> Bool {
        guard let packet = CallumProtocol.tryDecode(data) else { return false }
        if packet.peerId == config.peerId { return true }

        switch packet.type {
        case CallumProtocol.typeAudio:
            let seq = CallumProtocol.readAudioSeq(packet.payload)
            guard seq >= 0 else { return true }
            handleAudioPayload(peerId: packet.peerId, seq: seq, frame: CallumProtocol.audioFrame(packet.payload))

        case CallumProtocol.typeSpatial:
            handleSpatialJson(peerId: packet.peerId, data: packet.payload)

        case CallumProtocol.typeAck:
            if let codec = jsonString(packet.payload, key: "codec") { configureRoom(codec) }

        case CallumProtocol.typeError:
            let reason = String(data: packet.payload, encoding: .utf8) ?? "server rejected v2"
            listener?.onDegraded(reason)

        default:
            break
        }
        return true
    }

    private func jsonString(_ payload: Data, key: String) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { return nil }
        return json[key] as? String
    }

    private func handleAudioPayload(peerId: String, seq: Int64, frame: Data) {
        guard !frame.isEmpty else { return }

        lock.lock()
        audioFramesReceivedValue += 1
        let usesOpus = roomUsesOpus
        var decoder: OpusCodec.Decoder?
        var degraded: String?

        if usesOpus {
            if !OpusCodec.isDecodeSupported() {
                // A room pinned to a codec this build cannot decode: the payload
                // is dropped and the app is told once, rather than playing noise.
                if !receiveUnsupportedReported {
                    receiveUnsupportedReported = true
                    degraded = "opus codec not linked into this build; cannot decode this room"
                }
            } else if let existing = decoders[peerId] {
                decoder = existing
            } else {
                do {
                    let created = try OpusCodec.Decoder(sampleRate: config.sampleRate,
                                                        frameMilliseconds: config.opusFrameMilliseconds)
                    decoders[peerId] = created
                    decoder = created
                } catch {
                    if !receiveUnsupportedReported {
                        receiveUnsupportedReported = true
                        degraded = "opus decoder unavailable: \(error)"
                    }
                }
            }
        }
        lock.unlock()

        if let degraded = degraded {
            listener?.onDegraded(degraded)
            return
        }

        if !usesOpus {
            listener?.onPcmReady(peerId: peerId, samples: samplesFromLe16(frame))
            return
        }
        guard let decoder = decoder else { return }
        let pcm = decoder.decode(seq: seq, packet: frame)
        if !pcm.isEmpty {
            listener?.onPcmReady(peerId: peerId, samples: pcm)
        }
    }

    private func handleSpatialJson(peerId: String, data: Data) {
        guard !data.isEmpty, data.count <= 4096,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            // A malformed position is dropped rather than breaking playback.
            return
        }
        let x = (json["x"] as? Double).map(Float.init) ?? 0
        let y = (json["y"] as? Double).map(Float.init) ?? 0
        let z = (json["z"] as? Double).map(Float.init) ?? 0
        listener?.onPeerPosition(peerId: peerId, x: x, y: y, z: z)
    }

    // MARK: - Sending

    /// Send captured microphone audio. Returns false when v2 is not carrying this
    /// session, which tells `VoiceClient` to fall back to legacy PCM.
    func sendCaptured(_ samples: [Int16]) -> Bool {
        lock.lock()
        guard activeFlag else {
            lock.unlock()
            return false
        }
        lock.unlock()
        guard !samples.isEmpty else { return true }

        // The gate runs before the encoder so silence costs no bandwidth and
        // the receiver keeps its comfort-noise / DTX state.
        if gate.isEnabled && !gate.shouldTransmit(samples: samples) { return true }

        lock.lock()
        var frames: [Data] = []
        var degraded: String?

        if encoder == nil {
            if roomUsesOpus {
                // The room speaks Opus and this build cannot encode it. Sending
                // PCM into it would corrupt every peer's stream, so the
                // microphone stays quiet and the app is told once why.
                if !transmitUnsupportedReported {
                    transmitUnsupportedReported = true
                    degraded = "opus codec not linked into this build; microphone not transmitted"
                }
            } else {
                frames.append(pcmLe16Data(samples))
            }
        } else {
            encoder?.encode(samples) { frames.append($0) }
        }
        lock.unlock()

        if let degraded = degraded {
            listener?.onDegraded(degraded)
            return true
        }
        for frame in frames {
            emit(frame)
        }
        return true
    }

    private func emit(_ frame: Data) {
        lock.lock()
        sendSeq = sendSeq &+ 1
        let seq = sendSeq
        let room = self.room
        let mode = sessionMode
        let channel = udp
        lock.unlock()

        if let channel = channel, channel.isBound, mode != .webSocket {
            channel.sendAudio(seq: seq, frame: frame)
            return
        }
        if mode == .udp {
            // Required means required: dropping the frame and saying so once
            // beats quietly moving audio onto the control socket, and returns
            // through sendCaptured's true path so the legacy v1 PCM fallback
            // never engages either.
            var report = false
            lock.lock()
            if !udpRequiredReported {
                udpRequiredReported = true
                report = true
            }
            lock.unlock()
            if report {
                listener?.onDegraded("udp transport required: audio frame dropped instead of riding the WebSocket carrier")
            }
            return
        }
        control?.sendBinary(CallumProtocol.encodeAudio(roomId: room, peerId: config.peerId,
                                                       seq: seq, frame: frame))
    }

    /// Publish where the local listener is. Remote peers mix against this
    /// position, which is what turns the room into a spatial field.
    func publishPosition(_ x: Float, _ y: Float, _ z: Float, _ gain: Float) {
        field.setPosition(x, y, z)
        lock.lock()
        guard config.enableSpatialAudio, activeFlag else {
            lock.unlock()
            return
        }
        let room = self.room
        let channel = udp
        lock.unlock()

        if let channel = channel, channel.isBound {
            channel.sendSpatial(x: x, y: y, z: z, gain: gain)
            return
        }
        let json = UdpDataChannel.spatialJson(x, y, z, gain)
        control?.sendBinary(CallumProtocol.encodeSpatial(roomId: room, peerId: config.peerId, json: json))
    }

    func measureLatency() {
        lock.lock()
        let channel = udp
        if let channel = channel, channel.isBound {
            let rtt = channel.rttNanos
            latencyNanosValue = rtt
            lock.unlock()
            channel.sendPing()
            return
        }
        pingSentNs = UdpDataChannel.nowNanos()
        lock.unlock()
        let ts = UdpDataChannel.nowNanos()
        control?.sendText("{\"type\":\"ping\",\"ts_ns\":\(ts)}")
    }

    /// Per-peer gains for a source position, used to place a stream in the field.
    func gainsFor(_ x: Float, _ y: Float, _ z: Float, _ sourceGain: Float) -> SpatialGains {
        return field.gainsFor(x, y, z, sourceGain)
    }

    /// Send the newest measured round trip back on the control channel so the
    /// relay's live dashboard can show it (`peer.rttMicros` on the server only
    /// updates from this message). Sub-microsecond values round up to 1us
    /// rather than claiming zero latency; nothing is reported until a real
    /// round trip exists.
    func reportLatency() {
        lock.lock()
        let nanos = latencyNanosValue
        let now = UdpDataChannel.nowNanos()
        guard nanos > 0, now - lastStatsReportNs >= VoiceChannelV2.statsReportIntervalNs else {
            lock.unlock()
            return
        }
        lastStatsReportNs = now
        lock.unlock()
        let micros = max(1, nanos / 1000)
        control?.sendText("{\"type\":\"stats\",\"rtt_us\":\(micros)}")
    }

    // MARK: - Stats

    /// Audio frames this client has received on the v2 plane.
    func getAudioFramesReceived() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return audioFramesReceivedValue
    }

    /// Frames the sequence numbers say never arrived, summed across peers.
    func getPacketsLost() -> Int {
        lock.lock()
        let snapshot = Array(decoders.values)
        lock.unlock()
        var lost = 0
        for decoder in snapshot { lost += decoder.lostFrames }
        return lost
    }

    /// Frames the decoder generated for packets that never arrived. FEC-
    /// recovered and plain-concealed frames share this counter because the
    /// codec cannot honestly separate them (see `OpusCodec.Decoder`).
    func getConcealedFrames() -> Int {
        lock.lock()
        let snapshot = Array(decoders.values)
        lock.unlock()
        var concealed = 0
        for decoder in snapshot { concealed += decoder.concealedFrames }
        return concealed
    }

    func getFramesEncoded() -> Int {
        lock.lock()
        let active = encoder
        lock.unlock()
        return active?.framesEncoded ?? 0
    }

    func getBytesOut() -> Int {
        lock.lock()
        let active = encoder
        lock.unlock()
        return active?.bytesOut ?? 0
    }

    /// True only when the encoder really carries in-band FEC redundancy —
    /// read back from the codec, not from the config flag.
    func usingInbandFec() -> Bool {
        lock.lock()
        let active = encoder
        lock.unlock()
        return active?.usesInbandFec() ?? false
    }

    // MARK: - Lifecycle

    func forgetPeer(_ peerId: String) {
        lock.lock()
        decoders.removeValue(forKey: peerId)
        lock.unlock()
    }

    func clearPeers() {
        lock.lock()
        decoders.removeAll()
        lock.unlock()
    }

    /// Leaving a room stops the data plane; the channel is reusable on join.
    func deactivate() {
        closeUdp()
        lock.lock()
        room = ""
        activeFlag = false
        lock.unlock()
    }

    private func closeUdp() {
        lock.lock()
        udpEpoch += 1
        let existing = udp
        udp = nil
        lock.unlock()
        existing?.close()
    }

    func dispose() {
        closeUdp()
        lock.lock()
        encoder = nil
        decoders.removeAll()
        activeFlag = false
        lock.unlock()
    }
}
