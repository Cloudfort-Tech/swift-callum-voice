// Copyright Cloudfort. All Rights Reserved.

import Foundation

/// Callum wire protocol v2 — the byte layout the Go relay speaks.
///
/// ```text
/// [1B magic=0xCF][1B version=2][1B type][1B roomLen][room][1B peerLen][peer][payload]
/// ```
///
/// The same framing is used on the UDP data plane and, once negotiated, as the
/// payload of WebSocket binary frames, so a UDP peer and a WebSocket peer
/// exchange byte-identical audio. Identical to `CallumProtocol` (Java),
/// `Callum.Voice.Wire.CallumProtocol` (.NET/Unity) and `web/callum-v2.js`.
public enum CallumProtocol {
    public static let magic: UInt8 = 0xCF
    public static let version: UInt8 = 0x02

    public static let typeHandshake: UInt8 = 0x01
    public static let typeAudio: UInt8 = 0x02
    public static let typeSpatial: UInt8 = 0x03
    public static let typePing: UInt8 = 0x04
    public static let typePong: UInt8 = 0x05
    public static let typeBye: UInt8 = 0x06
    public static let typeAck: UInt8 = 0x07
    public static let typeError: UInt8 = 0x08

    public static let codecOpus = "opus"
    public static let codecPcm16 = "pcm16"

    /// Audio payloads carry a sequence number so receivers can detect loss and run PLC.
    public static let seqHeaderBytes = 4

    static let maxIdBytes = 255
    static let maxHeaderBytes = 2 + 1 + 1 + maxIdBytes + 1 + maxIdBytes

    /// Largest payload a v2 frame may carry. Sized for the codec a room falls back
    /// to, not the preferred one: a 60 ms frame at 48 kHz PCM is 5760 bytes plus the
    /// 4-byte sequence header, where an Opus packet never exceeds 1275. A cap sized
    /// for Opus alone silently drops every frame of a room that pinned PCM.
    static let maxPayloadBytes = 8192
    /// A v2 frame never exceeds this many bytes, which is also the size a UDP
    /// receive buffer must be to hold one.
    static let maxPacketBytes = maxHeaderBytes + maxPayloadBytes

    /// Serialises a packet. Room and peer ids are UTF-8, clamped to the one byte
    /// length header, so an over-long identifier never fragments a datagram.
    public static func encode(_ type: UInt8, roomId: String, peerId: String, payload: Data) -> Data {
        let room = clampId(roomId)
        let peer = clampId(peerId)
        var out = Data(capacity: 5 + room.count + peer.count + payload.count)
        out.append(magic)
        out.append(version)
        out.append(type)
        out.append(UInt8(room.count))
        out.append(room)
        out.append(UInt8(peer.count))
        out.append(peer)
        out.append(payload)
        return out
    }

    /// Audio frame: big-endian sequence number plus the Opus (or PCM) payload.
    public static func encodeAudio(roomId: String, peerId: String, seq: UInt32, frame: Data) -> Data {
        var payload = Data(capacity: seqHeaderBytes + frame.count)
        payload.append(UInt8((seq >> 24) & 0xFF))
        payload.append(UInt8((seq >> 16) & 0xFF))
        payload.append(UInt8((seq >> 8) & 0xFF))
        payload.append(UInt8(seq & 0xFF))
        payload.append(frame)
        return encode(typeAudio, roomId: roomId, peerId: peerId, payload: payload)
    }

    /// Reads the sequence header out of an audio payload; -1 when too short.
    /// The unsigned sequence is widened to Int64 so -1 stays an error sentinel.
    public static func readAudioSeq(_ payload: Data) -> Int64 {
        guard payload.count >= seqHeaderBytes else { return -1 }
        let b = [UInt8](payload)
        let seq = (UInt32(b[0]) << 24) | (UInt32(b[1]) << 16) | (UInt32(b[2]) << 8) | UInt32(b[3])
        return Int64(seq)
    }

    /// Strips the sequence header off an audio payload.
    public static func audioFrame(_ payload: Data) -> Data {
        guard payload.count > seqHeaderBytes else { return Data() }
        return payload.subdata(in: seqHeaderBytes..<payload.count)
    }

    public static func encodeSpatial(roomId: String, peerId: String, json: String) -> Data {
        encode(typeSpatial, roomId: roomId, peerId: peerId, payload: Data(json.utf8))
    }

    public static func encodeHandshake(roomId: String, peerId: String, json: String) -> Data {
        encode(typeHandshake, roomId: roomId, peerId: peerId, payload: Data(json.utf8))
    }

    /// Ping/pong RTT payload is 16 bytes big-endian: int64 clientTsNs then int64 serverTsNs.
    public static func encodePing(roomId: String, peerId: String, clientTsNs: Int64, serverTsNs: Int64) -> Data {
        var payload = Data(capacity: 16)
        appendInt64BE(clientTsNs, to: &payload)
        appendInt64BE(serverTsNs, to: &payload)
        return encode(typePing, roomId: roomId, peerId: peerId, payload: payload)
    }

    public static func encodeBye(roomId: String, peerId: String) -> Data {
        encode(typeBye, roomId: roomId, peerId: peerId, payload: Data())
    }

    public static func isV2(_ data: Data) -> Bool {
        guard data.count >= 2 else { return false }
        return data[data.startIndex] == magic && data[data.startIndex + 1] == version
    }

    /// Parses a v2 packet. Returns nil when the buffer is not a well-formed v2
    /// frame, which is how legacy v1 audio stays readable on the same socket.
    public static func tryDecode(_ data: Data) -> CallumPacket? {
        guard isV2(data), data.count >= 5 else { return nil }
        let bytes = [UInt8](data)

        let type = bytes[2]
        let roomLen = Int(bytes[3])
        guard bytes.count >= 5 + roomLen else { return nil }

        let peerLenAt = 4 + roomLen
        let peerLen = Int(bytes[peerLenAt])
        let peerStart = peerLenAt + 1
        guard bytes.count >= peerStart + peerLen else { return nil }

        let payloadStart = peerStart + peerLen
        let payloadLen = bytes.count - payloadStart
        guard payloadLen <= maxPayloadBytes else { return nil }

        let roomId = decodeId(bytes, from: 4, length: roomLen)
        let peerId = decodeId(bytes, from: peerStart, length: peerLen)
        let payload = Data(bytes[payloadStart..<bytes.count])
        return CallumPacket(type: type, roomId: roomId, peerId: peerId, payload: payload)
    }

    /// Big-endian nanosecond stamp from a ping/pong payload, or 0 when absent.
    /// A client that only sends 8 bytes is still valid (the Go `decodeRTT`
    /// tolerates it), so index 1 may legitimately read as 0.
    public static func readTsNs(_ payload: Data, index: Int) -> Int64 {
        let bytes = [UInt8](payload)
        let at = index * 8
        guard bytes.count >= at + 8 else { return 0 }
        var value: UInt64 = 0
        for i in 0..<8 {
            value = (value << 8) | UInt64(bytes[at + i])
        }
        return Int64(bitPattern: value)
    }

    static func decodeId(_ bytes: [UInt8], from offset: Int, length: Int) -> String {
        String(decoding: bytes[offset..<(offset + length)], as: UTF8.self)
    }

    static func appendInt64BE(_ value: Int64, to data: inout Data) {
        let u = UInt64(bitPattern: value)
        data.append(UInt8((u >> 56) & 0xFF))
        data.append(UInt8((u >> 48) & 0xFF))
        data.append(UInt8((u >> 40) & 0xFF))
        data.append(UInt8((u >> 32) & 0xFF))
        data.append(UInt8((u >> 24) & 0xFF))
        data.append(UInt8((u >> 16) & 0xFF))
        data.append(UInt8((u >> 8) & 0xFF))
        data.append(UInt8(u & 0xFF))
    }

    /// Ids travel as UTF-8 bytes — the way the Go relay encodes them
    /// (`[]byte(id)`) — so a room named in any script, Persian included,
    /// matches between clients. The length header is one byte, so an over-long
    /// id is clamped to 255 bytes on a code-point boundary: casting the length
    /// down (300 bytes announced as 44) would split the frame, and cutting a
    /// multi-byte character in half would corrupt the id.
    static func clampId(_ value: String) -> Data {
        guard !value.isEmpty else { return Data() }
        let bytes = Array(value.utf8)
        guard bytes.count > maxIdBytes else { return Data(bytes) }

        var end = maxIdBytes
        // A continuation byte here means the clamp landed inside a multi-byte
        // character; drop back to the start of that character.
        while end > 0 && (bytes[end] & 0xC0) == 0x80 {
            end -= 1
        }
        return Data(bytes[0..<end])
    }
}

/// A decoded v2 packet: type plus the two routing ids and the raw payload.
public struct CallumPacket {
    public let type: UInt8
    public let roomId: String
    public let peerId: String
    public let payload: Data

    public init(type: UInt8, roomId: String, peerId: String, payload: Data) {
        self.type = type
        self.roomId = roomId
        self.peerId = peerId
        self.payload = payload
    }
}
