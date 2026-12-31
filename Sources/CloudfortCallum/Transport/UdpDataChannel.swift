// Copyright Cloudfort. All Rights Reserved.

import Foundation
import Network

/// The UDP data plane. A short-lived token issued on the WebSocket control
/// channel authenticates these datagrams, so voice travels without WebSocket
/// framing or TCP head-of-line blocking while still being billed and gated by
/// the account's plan. Mirrors `UdpDataChannel` (Java) and
/// `Callum.Voice.Transport.UdpDataChannel` (.NET).
/// final-free so `@testable` transport-mode tests can substitute the plane;
/// production code never subclasses it.
class UdpDataChannel {
    /// One datagram is a whole v2 frame, PCM fallback included. A receive length
    /// below the frame size hands back a truncated datagram, and the tail of a PCM
    /// frame is audio: it would play as noise instead of going missing.
    static let maxDatagramBytes = CallumProtocol.maxPacketBytes
    static let keepaliveIntervalSeconds: Double = 10.0
    static let handshakeResendSeconds: Double = 0.7
    /// Every ping is answered; this long without any datagram means the path is gone.
    static let silenceLimitSeconds: Double = 25.0

    // Listener callbacks, invoked on the channel's serial queue.
    var onAudio: ((String, Int64, Data) -> Void)?
    var onSpatial: ((String, Data) -> Void)?
    /// Round trip measured on the data plane, in nanoseconds.
    var onRoundTrip: ((Int64) -> Void)?
    /// Handshake accepted: the room codec plus everyone already in it.
    var onAcknowledged: ((String, [String]) -> Void)?
    /// The server refused the token or the socket died.
    var onFailed: ((String) -> Void)?

    private let queue = DispatchQueue(label: "ir.cloudfort.callum.udp")
    private let lock = NSLock()

    private var connection: NWConnection?
    private var running = false
    private var closed = false
    private var failed = false
    private var lastReceivedNanos: Int64 = 0
    private var boundFlag = false
    private var acknowledged = false
    private var handshakeWaiter: DispatchSemaphore?
    private var rttValue: Int64 = 0

    private var host = ""
    private var port: UInt16 = 0
    private var token = ""
    private var room = ""
    private var peer = ""
    private var keepaliveItem: DispatchWorkItem?

    var isBound: Bool {
        lock.lock()
        defer { lock.unlock() }
        return boundFlag
    }

    var rttNanos: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return rttValue
    }

    /// Bind, authenticate, and start receiving. Returns false when the server
    /// never answers the handshake, which lets the caller keep voice flowing
    /// over the control connection in the exact same v2 framing.
    func bind(host: String, port: UInt16, token: String, room: String, peer: String,
              codec: String, frameMs: Int, spatial: Bool, bitrateBitsPerSecond: Int,
              timeoutSeconds: Int) -> Bool {
        self.host = host
        self.port = port
        self.token = token
        self.room = room
        self.peer = peer

        guard let endpointPort = NWEndpoint.Port(rawValue: port), port != 0 else {
            fail("invalid udp port \(port)")
            return false
        }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: endpointPort, using: .udp)
        let waiter = DispatchSemaphore(value: 0)
        lock.lock()
        self.connection = connection
        handshakeWaiter = waiter
        running = !closed
        let mayStart = running
        lock.unlock()
        guard mayStart else { return false }

        connection.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state {
                self?.fail("udp socket failed: \(error.localizedDescription)")
            }
        }
        connection.start(queue: queue)
        receiveLoop()

        // A single datagram can be lost, so it is repeated until it is answered.
        let deadline = Date().addingTimeInterval(Double(max(1, timeoutSeconds)))
        while isWaitingForAck && Date() < deadline {
            sendHandshake(codec: codec, frameMs: frameMs, spatial: spatial,
                          bitrateBitsPerSecond: bitrateBitsPerSecond)
            let wait = min(UdpDataChannel.handshakeResendSeconds, max(0, deadline.timeIntervalSinceNow))
            if waiter.wait(timeout: .now() + wait) == .success { break }
        }

        guard isBound else {
            fail("udp handshake timed out")
            close()
            return false
        }
        startKeepalive()
        return true
    }

    private var isWaitingForAck: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running && !failed && !acknowledged
    }

    /// The v2 handshake authenticates the session and declares the codec the
    /// client will transmit and accept. `client_ts_ns` rides along so the relay
    /// can report the one-way view of the same clock.
    private func sendHandshake(codec: String, frameMs: Int, spatial: Bool, bitrateBitsPerSecond: Int) {
        let json: [String: Any] = [
            "token": token,
            "room": room,
            "peer": peer,
            "proto": 2,
            "codec": codec,
            "frame_ms": frameMs,
            "spatial": spatial,
            "bitrate_bps": bitrateBitsPerSecond,
            "client_ts_ns": UdpDataChannel.nowNanos()
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: json, options: []) else { return }
        guard let jsonString = String(data: data, encoding: .utf8) else { return }
        send(CallumProtocol.encodeHandshake(roomId: room, peerId: peer, json: jsonString))
    }

    private func receiveLoop() {
        // One message is one datagram; for UDP "complete" is not the end of the connection.
        currentConnection?.receiveMessage { [weak self] content, _, _, error in
            guard let self = self else { return }
            self.lock.lock()
            let alive = self.running
            if content != nil { self.lastReceivedNanos = UdpDataChannel.nowNanos() }
            self.lock.unlock()
            guard alive else { return }

            if let data = content, let packet = CallumProtocol.tryDecode(data) {
                self.handle(packet)
            }
            if let error = error {
                self.fail("udp receive failed: \(error.localizedDescription)")
                return
            }
            self.receiveLoop()
        }
    }

    private var currentConnection: NWConnection? {
        lock.lock()
        defer { lock.unlock() }
        return connection
    }

    private func handle(_ packet: CallumPacket) {
        switch packet.type {
        case CallumProtocol.typeAck:
            let (codec, peers) = parseAck(packet.payload)
            lock.lock()
            let firstAck = !acknowledged && !failed && !closed
            if firstAck {
                acknowledged = true
                boundFlag = true
            }
            let waiter = handshakeWaiter
            lock.unlock()
            if firstAck {
                onAcknowledged?(codec, peers)
                waiter?.signal()
            }

        case CallumProtocol.typeAudio:
            let seq = CallumProtocol.readAudioSeq(packet.payload)
            guard seq >= 0 else { return }
            onAudio?(packet.peerId, seq, CallumProtocol.audioFrame(packet.payload))

        case CallumProtocol.typeSpatial:
            onSpatial?(packet.peerId, packet.payload)

        case CallumProtocol.typePong:
            // RTT = now - clientTsNs on the pong. The 16-byte payload carries
            // (clientTsNs, serverTsNs) big-endian; an 8-byte one is tolerated.
            let clientTs = CallumProtocol.readTsNs(packet.payload, index: 0)
            guard clientTs > 0 else { return }
            let rtt = max(0, UdpDataChannel.nowNanos() - clientTs)
            lock.lock()
            rttValue = rtt
            lock.unlock()
            onRoundTrip?(rtt)

        case CallumProtocol.typeError:
            let reason = String(data: packet.payload, encoding: .utf8) ?? ""
            fail(reason.isEmpty ? "server rejected the udp session" : reason)

        default:
            break
        }
    }

    /// Ack payload: {"proto","codec","frame_ms","spatial","peers",[...],
    /// "server_ts_ns","token_expires_at"}. An ack without a readable body
    /// still means the plane is up.
    private func parseAck(_ payload: Data) -> (String, [String]) {
        var codec = CallumProtocol.codecPcm16
        var peers: [String] = []
        if let json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] {
            if let value = json["codec"] as? String, !value.isEmpty { codec = value }
            if let list = json["peers"] as? [String] { peers = list }
        }
        return (codec, peers)
    }

    private func startKeepalive() {
        let item = DispatchWorkItem { [weak self] in self?.keepaliveTick() }
        lock.lock()
        keepaliveItem = item
        lock.unlock()
        queue.asyncAfter(deadline: .now() + UdpDataChannel.keepaliveIntervalSeconds, execute: item)
    }

    private func keepaliveTick() {
        lock.lock()
        let alive = running && boundFlag
        let silentNanos = UdpDataChannel.nowNanos() - lastReceivedNanos
        lock.unlock()
        guard alive else { return }

        if Double(silentNanos) / 1_000_000_000 > UdpDataChannel.silenceLimitSeconds {
            fail("udp went silent")
            return
        }
        sendPing()
        startKeepalive()
    }

    /// Ask the relay to echo our stamp back; the answer updates `rttNanos`.
    /// Eight bytes, big-endian, exactly what the Go `decodeRTT` reads (the
    /// canonical client sends the full 16-byte ping form via
    /// `CallumProtocol.encodePing`; both are valid on the wire).
    func sendPing() {
        guard isBound else { return }
        var payload = Data(capacity: 8)
        CallumProtocol.appendInt64BE(UdpDataChannel.nowNanos(), to: &payload)
        send(CallumProtocol.encode(CallumProtocol.typePing, roomId: room, peerId: peer, payload: payload))
    }

    func sendAudio(seq: UInt32, frame: Data) {
        guard isBound else { return }
        send(CallumProtocol.encodeAudio(roomId: room, peerId: peer, seq: seq, frame: frame))
    }

    func sendSpatial(x: Float, y: Float, z: Float, gain: Float) {
        guard isBound else { return }
        send(CallumProtocol.encodeSpatial(roomId: room, peerId: peer, json: UdpDataChannel.spatialJson(x, y, z, gain)))
    }

    /// Positions travel as plain JSON numbers; trailing zeros would only waste
    /// bytes in a datagram that has to stay under the path MTU. The canonical
    /// vector from the other SDKs is {"x":1.5,"y":0,"z":-2.25,"gain":1}.
    static func spatialJson(_ x: Float, _ y: Float, _ z: Float, _ gain: Float) -> String {
        return "{\"x\":\(trim(x, 4)),\"y\":\(trim(y, 4)),\"z\":\(trim(z, 4)),\"gain\":\(trim(gain, 3))}"
    }

    static func trim(_ value: Float, _ decimals: Int) -> String {
        let scale = pow(10.0, Double(decimals))
        let rounded = (Double(value) * scale).rounded() / scale
        if rounded.isFinite && rounded == rounded.rounded(.towardZero) {
            return String(Int64(rounded))
        }
        var text = String(rounded)
        if text.contains(".") {
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
        }
        return text
    }

    private func send(_ datagram: Data) {
        currentConnection?.send(content: datagram, completion: .contentProcessed { [weak self] error in
            if let error = error {
                self?.fail("udp send failed: \(error.localizedDescription)")
            }
        })
    }

    /// Take the channel out of service and say why, once. A channel that was closed
    /// on purpose has not failed.
    private func fail(_ reason: String) {
        lock.lock()
        boundFlag = false
        let report = !failed && !closed
        failed = true
        let waiter = handshakeWaiter
        lock.unlock()
        waiter?.signal()
        if report { onFailed?(reason) }
    }

    func close() {
        lock.lock()
        let wasBound = boundFlag
        closed = true
        running = false
        boundFlag = false
        let item = keepaliveItem
        keepaliveItem = nil
        let connection = self.connection
        self.connection = nil
        let waiter = handshakeWaiter
        lock.unlock()

        item?.cancel()
        waiter?.signal()
        guard wasBound else {
            connection?.cancel()
            return
        }
        // Cancelled only once the farewell is out, or it would be dropped with the socket.
        connection?.send(content: CallumProtocol.encodeBye(roomId: room, peerId: peer),
                         completion: .contentProcessed { _ in connection?.cancel() })
    }

    /// Monotonic nanoseconds: safe for round-trip math across time-zone, NTP
    /// and wall-clock adjustments (a plain `Date()` clock can jump backwards).
    static func nowNanos() -> Int64 {
        return Int64(DispatchTime.now().uptimeNanoseconds)
    }
}
