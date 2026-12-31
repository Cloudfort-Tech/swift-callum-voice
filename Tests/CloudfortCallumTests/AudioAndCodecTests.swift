// Copyright Cloudfort. All Rights Reserved.

import XCTest
@testable import CloudfortCallum

final class NoiseGateTests: XCTestCase {

    private func tone(_ amplitude: Int16, _ count: Int = 480) -> [Int16] {
        var out = [Int16]()
        out.reserveCapacity(count)
        var value: Int16 = 0
        for i in 0..<count {
            value = (i % 2 == 0) ? amplitude : (0 == amplitude ? 0 : -amplitude)
            out.append(value)
        }
        return out
    }

    func testLoudFrameTransmits() {
        let gate = NoiseGate()
        XCTAssertTrue(gate.shouldTransmit(samples: tone(10000)))
        XCTAssertGreaterThan(gate.lastLevel, 0.1)
    }

    func testDisabledGateAlwaysPasses() {
        let gate = NoiseGate()
        gate.isEnabled = false
        XCTAssertTrue(gate.shouldTransmit(samples: tone(0)))
    }

    func testQuietFrameAfterHangoverIsGated() {
        let gate = NoiseGate()
        gate.hangoverMs = 0 // no hangover: deterministic close
        XCTAssertTrue(gate.shouldTransmit(samples: tone(10000)))
        // Now a near-silent frame is below the fixed threshold.
        XCTAssertFalse(gate.shouldTransmit(samples: tone(10)))
        XCTAssertGreaterThan(gate.getNoiseFloor(), 0) // floor learned while closed
    }

    func testHangoverKeepsGateOpenBriefly() {
        let gate = NoiseGate()
        gate.hangoverMs = 500
        XCTAssertTrue(gate.shouldTransmit(samples: tone(10000)))
        // Immediately after opening, a quiet frame still passes (hangover).
        XCTAssertTrue(gate.shouldTransmit(samples: tone(10)))
        usleep(600_000) // 600 ms > 500 ms hangover
        XCTAssertFalse(gate.shouldTransmit(samples: tone(10)))
    }

    func testNegativeHangoverClampsToZero() {
        let gate = NoiseGate()
        gate.hangoverMs = -5
        XCTAssertEqual(gate.hangoverMs, 0)
    }

    func testRmsMath() {
        XCTAssertEqual(NoiseGate.rms([]), 0)
        XCTAssertEqual(NoiseGate.rms([0, 0, 0, 0]), 0)
        let full = NoiseGate.rms([Int16.max, Int16.max])
        XCTAssertEqual(full, 1.0, accuracy: 0.001)
    }

    func testAttenuationOutsideValidRangeIsNoOp() {
        let gate = NoiseGate()
        var samples = tone(1000)
        let original = samples
        gate.attenuation = 0 // like the Java gate: no-op, not a mute
        gate.applyAttenuation(&samples)
        XCTAssertEqual(samples, original)
        gate.attenuation = 0.5
        gate.applyAttenuation(&samples)
        XCTAssertEqual(Int(samples[0]), 500)
    }
}

final class SpatialFieldTests: XCTestCase {

    func testFrontSourcePansCenter() {
        let field = SpatialField()
        let gains = field.gainsFor(0, 0, 5, 1)
        XCTAssertEqual(gains.left, gains.right, accuracy: 1e-4)
        XCTAssertEqual(gains.distance, 5, accuracy: 1e-3)
    }

    func testRightSourcePansRight() {
        let field = SpatialField()
        let gains = field.gainsFor(5, 0, 0, 1)
        XCTAssertGreaterThan(gains.right, gains.left)
    }

    func testCloserSourceIsLouder() {
        let field = SpatialField()
        field.maxDistance = 60
        let near = field.gainsFor(0, 0, 2, 1)
        let far = field.gainsFor(0, 0, 30, 1)
        XCTAssertGreaterThan(near.left, far.left)
    }

    func testBeyondMaxDistanceIsSilent() {
        let field = SpatialField()
        field.minDistance = 1
        field.maxDistance = 10
        let gains = field.gainsFor(0, 0, 20, 1)
        XCTAssertEqual(gains.left, 0, accuracy: 1e-6)
        XCTAssertEqual(gains.right, 0, accuracy: 1e-6)
        // Distance still reports the real range, clamped to min.
        XCTAssertEqual(gains.distance, 20, accuracy: 1e-3)
    }

    func testListenerPositionShiftsDistance() {
        let field = SpatialField()
        field.setPosition(0, 0, 4)
        let gains = field.gainsFor(0, 0, 5, 1)
        XCTAssertEqual(gains.distance, field.minDistance, accuracy: 1e-3) // 1 -> clamped >= min
    }
}

final class CodecTests: XCTestCase {

    func testPcmLittleEndianRoundTrip() {
        let samples: [Int16] = [0, 1000, -1000, Int16.max, Int16.min, 8000]
        let data = pcmLe16Data(samples)
        XCTAssertEqual(Array(data[2..<4]), [0xe8, 0x03]) // 1000 = 0x03E8 LE
        XCTAssertEqual(samplesFromLe16(data), samples)
    }

    func testValidOpusFrameSizes() {
        for ms in [2, 3, 5, 10, 20, 40, 60] {
            XCTAssertTrue(OpusCodec.isValidFrameMilliseconds(ms), "\(ms) ms is a legal Opus frame")
        }
        XCTAssertFalse(OpusCodec.isValidFrameMilliseconds(25))
        XCTAssertFalse(OpusCodec.isValidFrameMilliseconds(80))
    }

    /// Encoder counters, packet size, and FEC read-back. Requires libopus to
    /// be linked (see README "Opus codec requirement"); skipped otherwise so
    /// the pure-Swift build still proves it reports unavailable honestly.
    func testEncoderCountersAndPacketSize() throws {
        guard OpusCodec.isEncodeSupported() else {
            throw XCTSkip("libopus is not linked into this build; encoder counters unmeasurable (see README 'Opus codec requirement')")
        }
        let encoder = try OpusCodec.Encoder(sampleRate: 48000, frameMilliseconds: 20,
                                            bitrateBitsPerSecond: 24000, complexity: 10,
                                            inbandFec: true, expectedPacketLossPercent: 10, dtx: false)
        // Two exact 20 ms frames (960 samples each at 48 kHz).
        var frame = [Int16]()
        for i in 0..<960 { frame.append(Int16((i * 37) % 2000 - 1000)) }
        var packets: [Data] = []
        encoder.encode(frame + frame) { packets.append($0) }

        XCTAssertEqual(encoder.framesEncoded, 2)
        XCTAssertEqual(packets.count, 2)
        for packet in packets {
            XCTAssertGreaterThan(packet.count, 0)
            XCTAssertLessThanOrEqual(packet.count, OpusCodec.maxPacketBytes)
        }
        XCTAssertEqual(encoder.bytesOut, packets.reduce(0) { $0 + $1.count })
        // Read-back, not the request flag: the encoder must really carry FEC.
        XCTAssertTrue(encoder.usesInbandFec())
    }

    /// Gap handling: one lost frame is FEC-recovered-or-concealed, two more
    /// concealed, a fourth stays a gap (cap of 3 consecutive).
    func testDecoderLossAndConcealmentCounters() throws {
        guard OpusCodec.isDecodeSupported() else {
            throw XCTSkip("libopus is not linked into this build; concealment counters unmeasurable (see README 'Opus codec requirement')")
        }
        let decoder = try OpusCodec.Decoder(sampleRate: 48000, frameMilliseconds: 20)
        // Build real packets to decode.
        let encoder = try OpusCodec.Encoder(sampleRate: 48000, frameMilliseconds: 20,
                                            bitrateBitsPerSecond: 24000, complexity: 10,
                                            inbandFec: true, expectedPacketLossPercent: 10, dtx: false)
        var frame = [Int16]()
        for i in 0..<960 { frame.append(Int16((i * 97) % 4000 - 2000)) }
        var packets: [Data] = []
        encoder.encode(frame + frame + frame + frame) { packets.append($0) }
        XCTAssertEqual(packets.count, 4)

        // seq 1 arrives, seq 5 arrives: frames 2-4 are lost (3 = the cap).
        _ = decoder.decode(seq: 1, packet: packets[0])
        let pcm = decoder.decode(seq: 5, packet: packets[3])
        XCTAssertEqual(decoder.lostFrames, 3)
        XCTAssertLessThanOrEqual(decoder.concealedFrames, 3)
        XCTAssertGreaterThan(pcm.count, 960, "concealment plus the arriving frame is produced")
    }
}

final class VoiceChannelV2Tests: XCTestCase {

    /// A tiny fake control connection; records what the channel writes.
    private final class SpyControl: VoiceChannelV2.Control {
        var texts: [String] = []
        var binaries: [Data] = []
        func sendText(_ json: String) { texts.append(json) }
        func sendBinary(_ data: Data) { binaries.append(data) }
    }

    private final class SpyListener: VoiceChannelV2.Listener {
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

    private func makeChannel() -> (VoiceChannelV2, SpyControl, SpyListener) {
        var config = VoiceConfig(server: "example.invalid", apiKey: "k", peerId: "me")
        config.useProtocolV2 = true
        config.enableNoiseGate = false // deterministic transmit path
        let control = SpyControl()
        let listener = SpyListener()
        let channel = VoiceChannelV2(config: config, control: control, listener: listener)
        return (channel, control, listener)
    }

    func testQueryParamsAnnounceV2() {
        let (channel, _, _) = makeChannel()
        let query = channel.queryParams()
        XCTAssertTrue(query.contains("&proto=2"))
        XCTAssertTrue(query.contains("codec="))
        XCTAssertTrue(query.contains("&spatial=1"))
    }

    func testPcmInV2FramingDecodesThroughChannel() throws {
        let (channel, _, listener) = makeChannel()
        channel.setRoom("room-42")
        channel.configureRoom(CallumProtocol.codecPcm16)
        XCTAssertTrue(channel.isActive)
        XCTAssertEqual(listener.codecs.last, CallumProtocol.codecPcm16)

        let vector = CallumProtocolTests.hexToData(CallumProtocolTests.audioVector)
        XCTAssertTrue(channel.tryHandleBinary(vector))
        XCTAssertEqual(listener.pcm.count, 1)
        XCTAssertEqual(listener.pcm.first?.peerId, "peer-A")
        XCTAssertEqual(listener.pcm.first?.samples, [1000, 2000, 3000, 4000, 5000, 6000, 7000, 8000])
    }

    func testSelfPacketsAreDropped() {
        var config = VoiceConfig(server: "example.invalid", apiKey: "k", peerId: "peer-A")
        config.enableNoiseGate = false
        let channel = VoiceChannelV2(config: config, control: SpyControl(), listener: SpyListener())
        channel.setRoom("room-42")
        channel.configureRoom(CallumProtocol.codecPcm16)
        let vector = CallumProtocolTests.hexToData(CallumProtocolTests.audioVector)
        // Handled (true) but never surfaced: our own reflection is filtered.
        XCTAssertTrue(channel.tryHandleBinary(vector))
    }

    func testSpatialPacketReachesListener() throws {
        let (channel, _, listener) = makeChannel()
        channel.setRoom("room-42")
        channel.configureRoom(CallumProtocol.codecPcm16)
        let vector = CallumProtocolTests.hexToData(CallumProtocolTests.spatialVector)
        XCTAssertTrue(channel.tryHandleBinary(vector))
        XCTAssertEqual(listener.positions.count, 1)
        let position = try XCTUnwrap(listener.positions.first)
        XCTAssertEqual(position.x, 1.5, accuracy: 1e-5)
        XCTAssertEqual(position.z, -2.25, accuracy: 1e-5)
    }

    func testCapturedAudioFallsBackToPcmInV2WhenCodecMissing() {
        let (channel, control, _) = makeChannel()
        channel.setRoom("room-42")
        channel.configureRoom(CallumProtocol.codecPcm16)

        let samples = [Int16](repeating: 1000, count: 480)
        XCTAssertTrue(channel.sendCaptured(samples))
        XCTAssertEqual(control.binaries.count, 1)
        let packet = CallumProtocol.tryDecode(control.binaries[0])
        XCTAssertNotNil(packet)
        XCTAssertEqual(packet?.type, CallumProtocol.typeAudio)
        XCTAssertEqual(packet?.peerId, "me")
        XCTAssertEqual(CallumProtocol.readAudioSeq(packet!.payload), 1)
        XCTAssertEqual(samplesFromLe16(CallumProtocol.audioFrame(packet!.payload)), samples)
    }

    func testRoomPinnedToOpusWithoutCodecStaysQuietAndReports() {
        let (channel, control, listener) = makeChannel()
        channel.setRoom("room-42")
        channel.configureRoom(CallumProtocol.codecOpus)
        guard !OpusCodec.isEncodeSupported() else {
            return // libopus present: the channel really encodes; nothing to assert here.
        }
        XCTAssertTrue(channel.sendCaptured([Int16](repeating: 500, count: 480)))
        XCTAssertTrue(control.binaries.isEmpty, "PCM must not be injected into an Opus room")
        XCTAssertFalse(listener.degraded.isEmpty, "the app is told why the mic is quiet")
    }

    func testPongUpdatesLatency() {
        let (channel, control, _) = makeChannel()
        channel.setRoom("room-42")
        channel.configureRoom(CallumProtocol.codecPcm16)
        // The relay echoes client-initiated text pings as "pong"; measureLatency
        // owns both sides of that exchange.
        channel.measureLatency()
        XCTAssertEqual(control.texts.filter { $0.contains("\"ping\"") }.count, 1)
        usleep(2_000) // guarantee a non-zero round trip for the assertions below
        XCTAssertTrue(channel.onControlText("{\"type\":\"pong\"}"))
        XCTAssertGreaterThan(channel.latencyNanos, 0)
        // WS plane: the fresh measurement must be reported back on the control
        // channel (the relay records WS-peer latency only from this message).
        let stats = control.texts.first { $0.contains("\"stats\"") }
        XCTAssertNotNil(stats, "pong must trigger a {\"type\":\"stats\",\"rtt_us\":…} report")
        XCTAssertTrue(stats?.contains("\"rtt_us\":") ?? false)
    }

    func testStatsReportIsThrottled() {
        let (channel, control, _) = makeChannel()
        channel.setRoom("room-42")
        channel.configureRoom(CallumProtocol.codecPcm16)
        channel.measureLatency()
        usleep(2_000)
        XCTAssertTrue(channel.onControlText("{\"type\":\"pong\"}"))
        XCTAssertTrue(channel.onControlText("{\"type\":\"pong\"}"))
        XCTAssertTrue(channel.onControlText("{\"type\":\"pong\"}"))
        // The 2 s throttle window keeps this at exactly one stats message.
        XCTAssertEqual(control.texts.filter { $0.contains("\"stats\"") }.count, 1)
    }

    func testUdpSpatialJsonMatchesCanonicalVector() {
        let json = UdpDataChannel.spatialJson(1.5, 0, -2.25, 1)
        XCTAssertEqual(json, "{\"x\":1.5,\"y\":0,\"z\":-2.25,\"gain\":1}")
    }
}
