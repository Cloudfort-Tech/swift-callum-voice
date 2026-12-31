// Copyright Cloudfort. All Rights Reserved.

import XCTest
@testable import CloudfortCallum

/// Runs the real client against a local relay that drops and refuses it.
final class ConnectionTests: XCTestCase {

    private final class Events: VoiceEventListener {
        var errors: [String] = []
        var authFailures: [String] = []
        var left: [String] = []
        func onError(error: Error) { errors.append(error.localizedDescription) }
        func onAuthFailed(reason: String) { authFailures.append(reason) }
        func onRoomLeft(roomId: String) { left.append(roomId) }
    }

    private var relay: FakeRelay!
    private var client: VoiceClient!
    private var events: Events!

    override func setUpWithError() throws {
        relay = FakeRelay()
        let ready = expectation(description: "relay is listening")
        try relay.start { ready.fulfill() }
        wait(for: [ready], timeout: 5)
        events = Events()
        client = makeClient()
    }

    override func tearDown() {
        client.dispose()
        relay.stop()
    }

    private func makeClient(reconnectDelay: Double = 0.02) -> VoiceClient {
        let config = VoiceConfig(server: "127.0.0.1:\(relay.port)", apiKey: "a+b&c", peerId: "me",
                                 maxReconnectAttempts: 3, reconnectDelaySeconds: reconnectDelay,
                                 enableUdp: false)
        let audio = AudioEngine(sampleRate: config.sampleRate)
        audio.usesNoHardware = true
        let client = VoiceClient(config: config, audio: audio)
        client.setListener(events)
        return client
    }

    /// Everything here lives on the main queue, so waiting has to keep it running.
    private func until(_ what: String, line: UInt = #line, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(8)
        while !condition() {
            guard Date() < end else {
                XCTFail("timed out waiting for \(what); errors: \(events.errors)", line: line)
                return
            }
            settle(0.01)
        }
    }

    private func settle(_ seconds: Double) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func joinGame() {
        client.connect()
        XCTAssertFalse(client.isConnected(), "connected only once the relay has answered")
        until("connect") { self.client.isConnected() }
        client.joinRoom("game")
        client.enableMic()
        until("join") { self.relay.count("join") == 1 }
    }

    func testFailedAttemptsAreRetriedAndTheRoomIsRemembered() {
        joinGame()
        relay.refusals = [503, 503]
        relay.drop()
        until("rejoin") { self.relay.count("join") == 2 && self.client.isMicEnabled() }
        XCTAssertTrue(client.isInRoom())
        XCTAssertEqual(client.getCurrentRoom(), "game")
        XCTAssertEqual(relay.requests.count, 4)
        XCTAssertTrue(relay.requests[0].contains("api_key=a%2Bb%26c"), relay.requests[0])
    }

    func testItGivesUpAfterTheConfiguredAttempts() {
        joinGame()
        relay.refusals = [503, 503, 503, 503]
        relay.drop()
        until("attempts") { self.relay.requests.count == 4 && self.client.getState() == .disconnected }
        settle(0.2)
        XCTAssertEqual(relay.requests.count, 4)
        XCTAssertEqual(client.getState(), .disconnected)
    }

    func testARefusedKeyIsNotRetried() {
        joinGame()
        relay.refusals = [401]
        relay.drop()
        until("auth failure") { !self.events.authFailures.isEmpty }
        settle(0.2)
        XCTAssertEqual(relay.requests.count, 2)
        XCTAssertEqual(client.getState(), .disconnected)
    }

    func testAFailedFirstConnectEndsDisconnected() {
        relay.refusals = [503]
        client.connect()
        until("failure") { self.client.getState() == .disconnected && !self.events.errors.isEmpty }
        settle(0.1)
        XCTAssertEqual(relay.requests.count, 1)
    }

    func testDisconnectCancelsAPendingReconnectAndConnectWorksAgain() {
        client.dispose()
        client = makeClient(reconnectDelay: 0.3)
        joinGame()
        relay.drop()
        until("reconnecting") { self.client.getState() == .reconnecting }
        XCTAssertFalse(client.isConnected())
        client.disconnect()
        settle(0.5)
        XCTAssertEqual(relay.requests.count, 1)

        client.connect()
        until("connect") { self.client.isConnected() }
        XCTAssertFalse(client.isInRoom())

        relay.drop()
        until("reconnect after disconnect() and connect()") { self.relay.requests.count == 3 && self.client.isConnected() }
    }

    func testLeavingTellsTheRelayButSwitchingRoomsOnlyJoins() {
        joinGame()
        client.joinRoom("other")
        until("switch") { self.relay.count("join") == 2 }
        XCTAssertEqual(relay.count("leave"), 0)
        XCTAssertEqual(events.left, ["game"])
        client.leaveRoom()
        until("leave") { self.relay.count("leave") == 1 }
        XCTAssertTrue(client.isConnected())
        XCTAssertFalse(client.isInRoom())
    }

    func testARefusedJoinIsUndoneAndReported() {
        joinGame()
        relay.push("{\"type\":\"error\",\"request\":\"join\",\"room\":\"game\",\"error\":\"room is full\"}")
        until("refusal") { self.events.errors.contains { $0.contains("room is full") } }
        XCTAssertFalse(client.isInRoom())
        XCTAssertTrue(client.isConnected())
    }

    func testSpeakerCanBeTurnedOffAndOnAgain() {
        XCTAssertTrue(client.isSpeakerEnabled())
        XCTAssertFalse(client.toggleSpeaker())
        XCTAssertFalse(client.isSpeakerEnabled())
        XCTAssertTrue(client.toggleSpeaker())
        XCTAssertTrue(client.isSpeakerEnabled())
    }

    func testNamedHostsDefaultToTls() {
        for server in ["callem.cloudfort.ir", "relay.example.com:8443"] {
            XCTAssertTrue(VoiceConfig.defaultsToTls(server), server)
        }
        for server in ["localhost:1111", "mac.local", "10.0.2.2:1111", "[::1]:1111", ""] {
            XCTAssertFalse(VoiceConfig.defaultsToTls(server), server)
        }
    }
}
