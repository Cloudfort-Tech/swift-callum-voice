// Copyright Cloudfort. All Rights Reserved.

import XCTest
@testable import CloudfortCallum

/// Four transport-switch behaviours, asserted at the `VoiceChannelV2` seam with
/// a recording control channel and a fake UDP plane — no network, no relay:
///
/// 1. `webSocket` mode never binds, even when the relay pushes a `udp_token`;
///    audio keeps riding the WebSocket with byte-identical v2 framing.
/// 2. `udp` mode does not carry audio over the WebSocket: with no bound plane
///    the frame is dropped and the failure is reported loudly once.
/// 3. `auto` mode still binds on a token push (today's behaviour).
/// 4. `udpHostOverride`/`udpPortOverride` beat the advertised endpoint — the
///    measured reason the overrides exist: the hosted control plane is behind
///    a domain/reverse proxy (`callem.cloudfort.ir`) while UDP only answers
///    on a raw public IP (`194.62.43.188:1111`).
final class TransportModeTests: XCTestCase {

    // MARK: - Fakes

    private final class RecordingControl: VoiceChannelV2.Control {
        var texts: [String] = []
        var binaries: [Data] = []
        func sendText(_ json: String) { texts.append(json) }
        func sendBinary(_ data: Data) { binaries.append(data) }
    }

    private final class RecordingListener: VoiceChannelV2.Listener {
        var pcm: [(peerId: String, samples: [Int16])] = []
        var positions: [(peerId: String, x: Float, y: Float, z: Float)] = []
        var degraded: [String] = []
        var codecs: [String] = []
        var listed: [String] = []
        func onPcmReady(peerId: String, samples: [Int16]) { pcm.append((peerId, samples)) }
        func onPeerPosition(peerId: String, x: Float, y: Float, z: Float) { positions.append((peerId, x, y, z)) }
        func onDegraded(_ reason: String) { degraded.append(reason) }
        func onCodecConfigured(_ roomCodec: String) { codecs.append(roomCodec) }
        func onPeersListed(_ peers: [String]) { listed.append(contentsOf: peers) }
    }

    /// A UDP plane that records what it was asked to bind to instead of
    /// opening a socket. `bind` succeeds or fails by flag.
    private final class FakeUdpPlane: UdpDataChannel {
        let succeeds: Bool
        var bindHost = ""
        var bindPort: UInt16 = 0
        var bindToken = ""
        var bindCalls = 0
        var audioSends: [(seq: UInt32, frame: Data)] = []
        private var boundFlag = false
        private let fakeLock = NSLock()

        init(succeeds: Bool) {
            self.succeeds = succeeds
            super.init()
        }

        override func bind(host: String, port: UInt16, token: String, room: String, peer: String,
                           codec: String, frameMs: Int, spatial: Bool, bitrateBitsPerSecond: Int,
                           timeoutSeconds: Int) -> Bool {
            fakeLock.lock()
            bindCalls += 1
            bindHost = host
            bindPort = port
            bindToken = token
            fakeLock.unlock()
            if succeeds {
                // Mirror the real channel: the ack pins the room codec and the
                // plane becomes usable.
                onAcknowledged?(CallumProtocol.codecPcm16, [])
                fakeLock.lock()
                boundFlag = true
                fakeLock.unlock()
                return true
            }
            onFailed?("fake udp plane refused")
            return false
        }

        override var isBound: Bool {
            fakeLock.lock()
            defer { fakeLock.unlock() }
            return boundFlag
        }

        override func sendAudio(seq: UInt32, frame: Data) {
            fakeLock.lock()
            audioSends.append((seq, frame))
            fakeLock.unlock()
        }

        override func sendPing() {}

        override func close() {
            fakeLock.lock()
            boundFlag = false
            fakeLock.unlock()
        }
    }

    // MARK: - Helpers

    private func makeConfig(mode: CallumTransportMode,
                            hostOverride: String = "",
                            portOverride: Int = 0) -> VoiceConfig {
        var config = VoiceConfig(server: "relay", apiKey: "k", peerId: "swift-A", useOpus: false)
        config.transportMode = mode
        config.udpHostOverride = hostOverride
        config.udpPortOverride = portOverride
        config.udpHandshakeTimeoutSeconds = 1
        return config
    }

    private func makeChannel(_ config: VoiceConfig,
                             control: RecordingControl,
                             listener: RecordingListener,
                             plane: FakeUdpPlane) -> VoiceChannelV2 {
        let channel = VoiceChannelV2(config: config, control: control, listener: listener)
        channel.udpChannelFactory = { plane }
        // The channel holds control/listener weakly; the test owns them.
        _ = (control, listener)
        return channel
    }

    private func tokenPush(host: String, port: Int, codec: String = "pcm16") -> String {
        return "{\"type\":\"udp_token\",\"token\":\"tok-1\",\"host\":\"\(host)\",\"port\":\(port),\"room_codec\":\"\(codec)\"}"
    }

    /// `bindUdp` hops to `udpQueue` before calling `bind`; give it a moment.
    private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 3.0) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return condition()
    }

    private let loud = [Int16](repeating: 12000, count: 480)

    // MARK: - 1. webSocket mode never binds on a token push

    func testWebSocketModeNeverBindsEvenWhenTokenIsIssued() {
        let control = RecordingControl()
        let listener = RecordingListener()
        let plane = FakeUdpPlane(succeeds: true)
        let channel = makeChannel(makeConfig(mode: .webSocket), control: control,
                                  listener: listener, plane: plane)

        channel.setRoom("room-42")
        XCTAssertTrue(channel.onControlText(tokenPush(host: "127.0.0.1", port: 4711)))

        XCTAssertFalse(waitUntil({ plane.bindCalls > 0 }, timeout: 0.5),
                       "webSocket mode must not even attempt a bind on a token push")
        XCTAssertFalse(channel.hasUdp)
        XCTAssertEqual(channel.transportName, "websocket")

        // Audio still flows: PCM inside v2 framing over the control socket,
        // byte-identical to the UDP carrier.
        channel.configureRoom(CallumProtocol.codecPcm16)
        XCTAssertTrue(channel.sendCaptured(loud))
        XCTAssertEqual(control.binaries.count, 1)
        let packet = CallumProtocol.tryDecode(control.binaries[0])
        XCTAssertEqual(packet?.type, CallumProtocol.typeAudio)
        XCTAssertEqual(plane.audioSends.count, 0)
    }

    // MARK: - 2. udp mode does not carry audio over the WebSocket

    func testUdpModeDropsAudioInsteadOfFallingBackToWebSocket() {
        let control = RecordingControl()
        let listener = RecordingListener()
        // Plane never comes up: no token was ever issued to this channel.
        let plane = FakeUdpPlane(succeeds: false)
        let channel = makeChannel(makeConfig(mode: .udp), control: control,
                                  listener: listener, plane: plane)

        channel.setRoom("room-42")
        channel.configureRoom(CallumProtocol.codecPcm16)

        for _ in 0..<5 {
            XCTAssertTrue(channel.sendCaptured(loud),
                          "v2 still owns the uplink; returning false would silently engage the legacy v1 WebSocket path")
        }
        XCTAssertTrue(control.binaries.isEmpty,
                      "udp mode must never put audio frames on the WebSocket")
        XCTAssertEqual(listener.degraded.filter { $0.contains("udp transport required") }.count, 1,
                       "the miss is reported loudly exactly once, not spammed per frame")
    }

    func testUdpModeFailedHandshakeIsReportedLoudly() {
        let control = RecordingControl()
        let listener = RecordingListener()
        let plane = FakeUdpPlane(succeeds: false)
        let channel = makeChannel(makeConfig(mode: .udp), control: control,
                                  listener: listener, plane: plane)

        channel.setRoom("room-42")
        XCTAssertTrue(channel.onControlText(tokenPush(host: "127.0.0.1", port: 4711)))

        XCTAssertTrue(waitUntil { listener.degraded.contains { $0.contains("udp transport required") } },
                      "a failed handshake in udp mode must surface, not degrade silently")
        channel.configureRoom(CallumProtocol.codecPcm16)
        XCTAssertTrue(channel.sendCaptured(loud))
        XCTAssertTrue(control.binaries.isEmpty)
    }

    // MARK: - 3. auto still binds (today's behaviour)

    func testAutoModeStillBindsOnTokenPush() {
        let control = RecordingControl()
        let listener = RecordingListener()
        let plane = FakeUdpPlane(succeeds: true)
        let channel = makeChannel(makeConfig(mode: .auto), control: control,
                                  listener: listener, plane: plane)

        channel.setRoom("room-42")
        XCTAssertTrue(channel.onControlText(tokenPush(host: "127.0.0.1", port: 4711)))

        XCTAssertTrue(waitUntil { channel.hasUdp }, "auto must bind when the relay issues a token")
        XCTAssertEqual(plane.bindToken, "tok-1")
        XCTAssertEqual(plane.bindHost, "127.0.0.1")
        XCTAssertEqual(Int(plane.bindPort), 4711)

        // Audio rides the UDP plane, not the control socket.
        channel.configureRoom(CallumProtocol.codecPcm16)
        XCTAssertTrue(channel.sendCaptured(loud))
        XCTAssertEqual(control.binaries.count, 0)
        XCTAssertEqual(plane.audioSends.count, 1)
        XCTAssertEqual(listener.degraded.count, 0, "auto must not degrade a successful bind")
    }

    /// The relay issues the token while the client is still in the lobby.
    func testATokenFromTheLobbyBindsOnJoinAndADeadPlaneIsRebuilt() {
        let control = RecordingControl()
        let listener = RecordingListener()
        var planes: [FakeUdpPlane] = []
        let channel = VoiceChannelV2(config: makeConfig(mode: .auto), control: control, listener: listener)
        channel.udpChannelFactory = {
            let plane = FakeUdpPlane(succeeds: true)
            planes.append(plane)
            return plane
        }

        XCTAssertTrue(channel.onControlText(tokenPush(host: "127.0.0.1", port: 4711)))
        XCTAssertTrue(planes.isEmpty, "there is no room to bind to yet")
        channel.setRoom("room-42")
        channel.announce()
        XCTAssertTrue(waitUntil { channel.hasUdp }, "joining must use the stored token")

        planes[0].onFailed?("went silent")
        XCTAssertFalse(channel.hasUdp)
        XCTAssertEqual(control.texts.filter { $0.contains("udp_token_refresh") }.count, 1)
        XCTAssertTrue(channel.onControlText(tokenPush(host: "127.0.0.1", port: 4711)))
        XCTAssertTrue(waitUntil { channel.hasUdp }, "a fresh token must rebuild the plane")
        XCTAssertEqual(planes.count, 2)

        // Changing rooms needs a plane that is authenticated for the new one.
        channel.setRoom("room-43")
        XCTAssertFalse(channel.hasUdp)
        channel.announce()
        XCTAssertTrue(waitUntil { channel.hasUdp })
        XCTAssertEqual(planes.count, 3)
    }

    // MARK: - 4. override beats the advertised endpoint

    func testUdpEndpointOverrideBeatsAdvertisedHostAndPort() {
        let control = RecordingControl()
        let listener = RecordingListener()
        let plane = FakeUdpPlane(succeeds: true)
        // A reverse-proxied control plane can advertise an address UDP cannot
        // be reached on; the override pins the raw public endpoint instead.
        let config = makeConfig(mode: .auto, hostOverride: "194.62.43.188", portOverride: 1111)
        let channel = makeChannel(config, control: control, listener: listener, plane: plane)

        channel.setRoom("room-42")
        XCTAssertTrue(channel.onControlText(tokenPush(host: "callem.cloudfort.ir", port: 443)))

        XCTAssertTrue(waitUntil { channel.hasUdp })
        XCTAssertEqual(plane.bindHost, "194.62.43.188")
        XCTAssertEqual(Int(plane.bindPort), 1111)
    }

    // MARK: - Construction surface (the "one variable" / "different object" asks)

    func testCallumClientTransportModeInitAndSettersCompile() {
        // Different object construction...
        let udpClient = CallumClient(apiKey: "vc_live_TEST_KEY", transportMode: .udp)
        XCTAssertEqual(udpClient.transportMode, .udp)
        // ...and the one-argument init stays `auto`.
        let autoClient = CallumClient(apiKey: "vc_live_TEST_KEY")
        XCTAssertEqual(autoClient.transportMode, .auto)

        // ...and the checkbox-style runtime flip, applied on the next join.
        autoClient.setTransportMode(.webSocket)
        XCTAssertEqual(autoClient.transportMode, .webSocket)
        autoClient.setUdpEndpointOverride(host: "194.62.43.188", port: 1111)
        autoClient.dispose()
        udpClient.dispose()
    }

    func testMidSessionModeFlipAppliesOnNextJoinNotByTeardown() {
        let control = RecordingControl()
        let listener = RecordingListener()
        let plane = FakeUdpPlane(succeeds: true)
        let channel = makeChannel(makeConfig(mode: .auto), control: control,
                                  listener: listener, plane: plane)

        channel.setRoom("room-42")
        XCTAssertTrue(channel.onControlText(tokenPush(host: "127.0.0.1", port: 4711)))
        XCTAssertTrue(waitUntil { channel.hasUdp })
        channel.configureRoom(CallumProtocol.codecPcm16)

        // Flip to webSocket mid-session: the live UDP plane must keep carrying
        // audio (no unconditional teardown), and the mode applies on rejoin.
        channel.setTransportMode(.webSocket)
        XCTAssertTrue(channel.sendCaptured(loud))
        XCTAssertEqual(plane.audioSends.count, 1)
        XCTAssertTrue(control.binaries.isEmpty)

        channel.setRoom("room-42") // rejoin boundary
        XCTAssertTrue(channel.sendCaptured(loud))
        XCTAssertEqual(control.binaries.count, 1, "after the next join the WebSocket carrier takes over")
    }

    // MARK: - 8. the room arrives after the token, so the bind is retried

    func testTokenIssuedBeforeTheRoomBindsWhenTheRoomIsChosen() {
        let control = RecordingControl()
        let listener = RecordingListener()
        let plane = FakeUdpPlane(succeeds: true)
        let channel = makeChannel(makeConfig(mode: .auto), control: control,
                                  listener: listener, plane: plane)

        // The relay pushes its credential at connect, before any room is joined.
        XCTAssertTrue(channel.onControlText(tokenPush(host: "127.0.0.1", port: 4711)))
        XCTAssertFalse(waitUntil({ plane.bindCalls > 0 }, timeout: 0.5),
                       "nothing can be handshaked without a room: the room travels in the UDP handshake")

        channel.setRoom("room-42")
        XCTAssertTrue(waitUntil({ channel.hasUdp }),
                      "choosing the room has to complete the bind the connect-time token started")
        XCTAssertEqual(channel.transportName, "udp")
    }

    // MARK: - 9. the handshake answer names peers that have not spoken yet

    func testAckNamesRoomMembersThatHaveNotSpoken() {
        let control = RecordingControl()
        let listener = RecordingListener()
        let plane = FakeUdpPlane(succeeds: true)
        let channel = makeChannel(makeConfig(mode: .auto), control: control,
                                  listener: listener, plane: plane)
        channel.setRoom("room-42")

        // hello_ack carries no room field; join_ack echoes it.
        XCTAssertTrue(channel.onControlText(
            "{\"type\":\"hello_ack\",\"proto\":2,\"codec\":\"pcm16\",\"peers\":[\"swift-A\",\"web-C\"]}"))
        XCTAssertEqual(listener.listed, ["web-C"], "this client's own id is not a peer")

        // An ack for a room this client already left must not repopulate the list.
        listener.listed.removeAll()
        XCTAssertTrue(channel.onControlText(
            "{\"type\":\"join_ack\",\"proto\":2,\"codec\":\"pcm16\",\"room\":\"old-room\",\"peers\":[\"web-D\"]}"))
        XCTAssertTrue(listener.listed.isEmpty)

        XCTAssertTrue(channel.onControlText(
            "{\"type\":\"join_ack\",\"proto\":2,\"codec\":\"pcm16\",\"room\":\"room-42\",\"peers\":[\"web-E\"]}"))
        XCTAssertEqual(listener.listed, ["web-E"])
    }
}
