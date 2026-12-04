// Copyright Cloudfort. All Rights Reserved.

import XCTest
@testable import CloudfortCallum

/// Wire-contract tests against the canonical hex vectors shared by every
/// Callum SDK (the same vectors live in the Go relay's `protocol_web_test.go`
/// and in the Java `CallumProtocolTest`). Byte-for-byte agreement with those
/// vectors is the cross-platform acceptance criterion.
final class CallumProtocolTests: XCTestCase {

    /// Same vectors as Go/Java: room "room-42", peer "peer-A", seq 0x12345678,
    /// samples 1000, 2000, ..., 8000 as little-endian int16 PCM.
    // Shared with the other test classes; also referenced by codec tests.
    static let audioVector =
        "cf020207726f6f6d2d343206706565722d4112345678e803d007b80ba00f88137017581b401f"
    /// Spatial packet carrying {"x":1.5,"y":0,"z":-2.25,"gain":1}.
    static let spatialVector =
        "cf020307726f6f6d2d343206706565722d417b2278223a312e352c2279223a302c227a223a2d322e32352c226761696e223a317d"
    /// Ping packet: room "r", peer "p", two big-endian nanosecond stamps.
    static let pingVector =
        "cf02040172017017979cfe362a000017979cfe362be240"

    static func hexToData(_ hex: String) -> Data {
        var data = Data(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            data.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        return data
    }

    private static func dataToHex(_ data: Data) -> String {
        return data.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Canonical encode vectors

    func testAudioEncodeMatchesCanonicalVector() {
        var pcm: [Int16] = []
        for value in stride(from: 1000, through: 8000, by: 1000) {
            pcm.append(Int16(value))
        }
        let frame = pcmLe16Data(pcm)
        let encoded = CallumProtocol.encodeAudio(roomId: "room-42", peerId: "peer-A",
                                                 seq: 0x12345678, frame: frame)
        XCTAssertEqual(Self.dataToHex(encoded), Self.audioVector)
    }

    func testSpatialEncodeMatchesCanonicalVector() {
        let encoded = CallumProtocol.encodeSpatial(roomId: "room-42", peerId: "peer-A",
                                                   json: "{\"x\":1.5,\"y\":0,\"z\":-2.25,\"gain\":1}")
        XCTAssertEqual(Self.dataToHex(encoded), Self.spatialVector)
    }

    func testPingEncodeMatchesCanonicalVector() {
        // clientTsNs 0x17979CFE362A0000, serverTsNs 0x17979CFE362BE240 — the
        // same stamps as the Go/Java vectors.
        let clientTs = Int64(bitPattern: 0x1797_9CFE_362A_0000)
        let serverTs = Int64(bitPattern: 0x1797_9CFE_362B_E240)
        let encoded = CallumProtocol.encodePing(roomId: "r", peerId: "p",
                                                clientTsNs: clientTs, serverTsNs: serverTs)
        XCTAssertEqual(Self.dataToHex(encoded), Self.pingVector)
    }

    // MARK: - Canonical decode vectors

    func testAudioVectorDecodes() throws {
        let packet = try XCTUnwrap(CallumProtocol.tryDecode(Self.hexToData(Self.audioVector)))
        XCTAssertEqual(packet.type, CallumProtocol.typeAudio)
        XCTAssertEqual(packet.roomId, "room-42")
        XCTAssertEqual(packet.peerId, "peer-A")
        XCTAssertEqual(CallumProtocol.readAudioSeq(packet.payload), 0x12345678)

        let samples = samplesFromLe16(CallumProtocol.audioFrame(packet.payload))
        XCTAssertEqual(samples, [1000, 2000, 3000, 4000, 5000, 6000, 7000, 8000])
    }

    func testSpatialVectorDecodes() throws {
        let packet = try XCTUnwrap(CallumProtocol.tryDecode(Self.hexToData(Self.spatialVector)))
        XCTAssertEqual(packet.type, CallumProtocol.typeSpatial)
        XCTAssertEqual(String(data: packet.payload, encoding: .utf8),
                       "{\"x\":1.5,\"y\":0,\"z\":-2.25,\"gain\":1}")
    }

    func testPingVectorDecodes() throws {
        let packet = try XCTUnwrap(CallumProtocol.tryDecode(Self.hexToData(Self.pingVector)))
        XCTAssertEqual(packet.type, CallumProtocol.typePing)
        XCTAssertEqual(CallumProtocol.readTsNs(packet.payload, index: 0),
                       Int64(bitPattern: 0x1797_9CFE_362A_0000))
        XCTAssertEqual(CallumProtocol.readTsNs(packet.payload, index: 1),
                       Int64(bitPattern: 0x1797_9CFE_362B_E240))
    }

    // MARK: - Id handling

    func testPersianRoomRoundTrip() {
        let room = "سالن" // "salon" — ids are UTF-8 on the wire, not ASCII-folded
        let encoded = CallumProtocol.encodeSpatial(roomId: room, peerId: "peer-A", json: "{}")
        guard let packet = CallumProtocol.tryDecode(encoded) else {
            return XCTFail("Persian room id must decode")
        }
        XCTAssertEqual(packet.roomId, room)
        // 4 Persian letters are 8 UTF-8 bytes; the wire must carry all of them.
        XCTAssertEqual(Data(room.utf8).count, 8)
        XCTAssertEqual(encoded[3], 8)
    }

    func testAsciiIdClampsTo255Bytes() {
        let room = String(repeating: "r", count: 300)
        let encoded = CallumProtocol.encodeSpatial(roomId: room, peerId: "p", json: "{}")
        // [magic][version][type][roomLen]
        XCTAssertEqual(encoded[3], UInt8(CallumProtocol.maxIdBytes))
        guard let packet = CallumProtocol.tryDecode(encoded) else {
            return XCTFail("clamped packet must decode")
        }
        XCTAssertEqual(packet.roomId.count, 255)
    }

    func testMultibyteClampStaysOnCodePointBoundary() {
        // 'ا' is 2 UTF-8 bytes; 130 of them are 260 bytes. A naive 255-byte
        // cut would land mid-character and corrupt the id on every platform
        // that validates UTF-8.
        let room = String(repeating: "ا", count: 130)
        let clamped = CallumProtocol.clampId(room)
        XCTAssertLessThanOrEqual(clamped.count, CallumProtocol.maxIdBytes)
        XCTAssertEqual(clamped.count, 254) // one whole character dropped

        let decoded = String(data: clamped, encoding: .utf8)
        XCTAssertNotNil(decoded, "clamped bytes must be valid UTF-8")
        XCTAssertFalse((decoded ?? "").contains("\u{FFFD}"), "no replacement characters")

        let encoded = CallumProtocol.encodeSpatial(roomId: room, peerId: "p", json: "{}")
        guard let packet = CallumProtocol.tryDecode(encoded) else {
            return XCTFail("clamped multibyte packet must decode")
        }
        XCTAssertEqual(packet.roomId.count, 127)
    }

    // MARK: - Sequence header

    func testSeqIsFourByteBigEndian() {
        let frame = Data([0x01, 0x02])
        let encoded = CallumProtocol.encodeAudio(roomId: "r", peerId: "p", seq: 0xDEADBEEF, frame: frame)
        // Header offset: magic, version, type, roomLen(1), 'r', peerLen(1), 'p'.
        let payloadStart = 7
        XCTAssertEqual(Array(encoded[payloadStart..<payloadStart + 4]), [0xDE, 0xAD, 0xBE, 0xEF])
    }

    func testSeqMaxUnsignedReadsPositive() {
        XCTAssertEqual(CallumProtocol.readAudioSeq(Data([0xFF, 0xFF, 0xFF, 0xFF])), 4_294_967_295)
    }

    func testShortAudioPayloadReadsAsMinusOne() {
        XCTAssertEqual(CallumProtocol.readAudioSeq(Data([0x00, 0x01, 0x02])), -1)
    }

    // MARK: - Framing guards

    func testRejectsLegacyV1Framing() {
        // v1 frames start with the room length, not the magic byte.
        XCTAssertFalse(CallumProtocol.isV2(Data([0x07, 0x72, 0x6f, 0x6f])))
        XCTAssertNil(CallumProtocol.tryDecode(Data([0x07, 0x72, 0x6f, 0x6f])))
    }

    func testRejectsTruncatedPackets() {
        // Valid magic+version but the declared room does not fit in the buffer.
        let truncated = Data([CallumProtocol.magic, CallumProtocol.version, CallumProtocol.typeAudio, 0x40])
        XCTAssertNil(CallumProtocol.tryDecode(truncated))
    }

    func testRoundTripsEmptyPayloadTypes() {
        for type in [CallumProtocol.typeBye, CallumProtocol.typeAck] {
            let encoded = CallumProtocol.encode(type, roomId: "room-42", peerId: "peer-A", payload: Data())
            let packet = CallumProtocol.tryDecode(encoded)
            XCTAssertNotNil(packet)
            XCTAssertEqual(packet?.type, type)
            XCTAssertEqual(packet?.roomId, "room-42")
            XCTAssertEqual(packet?.peerId, "peer-A")
            XCTAssertTrue(packet?.payload.isEmpty ?? false)
        }
    }
}
