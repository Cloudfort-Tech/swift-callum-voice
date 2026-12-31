// Copyright Cloudfort. All Rights Reserved.

import XCTest
import AVFoundation
@testable import CloudfortCallum

/// Shape tests for the published quickstart:
///
/// ```swift
/// import CloudfortCallum
///
/// let client = CallumClient(apiKey: "vc_live_YOUR_API_KEY")
/// try await client.joinRoom("game-lobby")
/// ```
///
/// These do not touch the network; they prove the exact call sites compile
/// against this module (which is the acceptance criterion the docs page sets)
/// and that the zero-argument defaults are what the docs promise.
final class CallumClientTests: XCTestCase {

    func testDefaultsMatchPublishedDocs() {
        XCTAssertEqual(CallumClient.defaultServer, "callem.cloudfort.ir")

        // Constructible from an API key alone; nothing else required.
        let client = CallumClient(apiKey: "vc_live_TEST_KEY")
        XCTAssertFalse(client.isConnected)
        XCTAssertNil(client.currentRoom)
        XCTAssertTrue(client.peers.isEmpty)
        XCTAssertEqual(client.latencyMicros, 0, "latency is measured, never preset")
        client.dispose()
    }

    /// The quickstart's `try await client.joinRoom("game-lobby")` must exist
    /// with this exact async/throws shape.
    func testQuickstartJoinRoomSignatureCompiles() {
        let join: (CallumClient, String) async throws -> Void = { try await $0.joinRoom($1) }
        let connect: (CallumClient) async throws -> Void = { try await $0.connect() }
        let enableMic: (CallumClient) async throws -> Void = { try await $0.enableMic() }
        _ = (join, connect, enableMic)
    }

    func testGeneratedPeerIdIsStable() {
        let first = CallumClient.generatedPeerId()
        let second = CallumClient.generatedPeerId()
        XCTAssertEqual(first, second, "the default peer id persists across calls/launches")
        XCTAssertFalse(first.isEmpty)
    }

    func testAsyncSurfaceSignatures() {
        // Every advertised async operation must be async and, where it can
        // fail, throwing.
        let leave: (CallumClient) async throws -> Void = { try await $0.leaveRoom() }
        let disconnect: (CallumClient) async -> Void = { await $0.disconnect() }
        let toggle: (CallumClient) async throws -> Bool = { try await $0.toggleMic() }
        let speaker: (CallumClient) async -> Bool = { await $0.toggleSpeaker() }
        _ = (leave, disconnect, toggle, speaker)
    }

    /// The engine routes a call to the loudspeaker (`.defaultToSpeaker`, and
    /// `overrideOutputAudioPort(.speaker)` on demand), but the client reported a
    /// `false` speaker state for that same call: `isSpeakerEnabled()` contradicted
    /// what the user heard, and the first `toggleSpeaker()` "enabled" a route the
    /// phone was already on, which reads as a dead button.
    ///
    /// Asserted on `VoiceClient`, the object that owns the state: the published
    /// `CallumClient` facade dispatches to the main queue, and an XCTest already
    /// running on the main actor would wait on itself.
    func testLoudspeakerIsTheDefaultAndTheFirstToggleMovesTheRoute() {
        let client = VoiceClient(
            config: VoiceConfig(server: "example.invalid", apiKey: "vc_live_TEST_KEY", peerId: "peer-A"),
            audio: AudioEngine())
        XCTAssertTrue(client.isSpeakerEnabled(), "a fresh call is audible on the loudspeaker")
        XCTAssertFalse(client.toggleSpeaker(), "the first tap has to actually move the route")
        XCTAssertFalse(client.isSpeakerEnabled())
        XCTAssertTrue(client.toggleSpeaker(), "toggling back returns to the audible default")
        client.dispose()
    }

    func testExternalAudioBridgeSurface() {
        let client = CallumClient(apiKey: "vc_live_TEST_KEY")
        // The AudioKit bridge is push/pull PCM over AVAudioEngine only; no
        // AudioKit dependency, nothing thrown, everything detachable.
        client.onPeerAudio = { _, _ in }
        client.onPeerAudio = nil
        client.pushMicrophoneSamples([])
        let engine = AVAudioEngine()
        client.attachAudioIO(to: engine)
        client.detachAudioIO()
        client.dispose()
    }
}
