// Copyright Cloudfort. All Rights Reserved.

import CryptoKit
import Foundation
import Network

/// A local relay: accepts the WebSocket upgrade or refuses it with a status, records the
/// text messages, and can drop every client. State is touched on the main queue only.
final class FakeRelay {
    private(set) var requests: [String] = []
    private(set) var texts: [String] = []
    /// HTTP statuses for the next upgrades; empty means accept.
    var refusals: [Int] = []
    private(set) var port: UInt16 = 0

    private var listener: NWListener?
    private var clients: [NWConnection] = []

    func start(ready: @escaping () -> Void) throws {
        let listener = try NWListener(using: .tcp, on: .any)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .main)
            self?.readRequest(connection, Data())
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard case .ready = state, let port = listener?.port else { return }
            self?.port = port.rawValue
            ready()
        }
        listener.start(queue: .main)
    }

    func stop() {
        listener?.cancel()
        drop()
    }

    /// Cuts the connections without a close frame, as a network loss does.
    func drop() {
        clients.forEach { $0.forceCancel() }
        clients.removeAll()
    }

    func count(_ type: String) -> Int {
        return texts.filter { $0.contains("\"type\":\"\(type)\"") }.count
    }

    /// Sends a text message to the newest client.
    func push(_ text: String) {
        let bytes = [UInt8](text.utf8)
        precondition(bytes.count < 65536)
        var frame: [UInt8] = [0x81]
        if bytes.count < 126 {
            frame.append(UInt8(bytes.count))
        } else {
            frame += [126, UInt8(bytes.count >> 8), UInt8(bytes.count & 0xFF)]
        }
        clients.last?.send(content: Data(frame + bytes), completion: .contentProcessed { _ in })
    }

    private func readRequest(_ connection: NWConnection, _ received: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, error in
            guard let self = self, let data = data, error == nil else { return }
            let buffer = received + data
            guard let text = String(data: buffer, encoding: .utf8), text.contains("\r\n\r\n") else {
                self.readRequest(connection, buffer)
                return
            }
            self.answer(connection, text)
        }
    }

    private func answer(_ connection: NWConnection, _ request: String) {
        let lines = request.components(separatedBy: "\r\n")
        requests.append(lines[0])
        if !refusals.isEmpty {
            let status = refusals.removeFirst()
            let reply = "HTTP/1.1 \(status) Refused\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        let header = "sec-websocket-key:"
        let key = lines.first { $0.lowercased().hasPrefix(header) }?
            .dropFirst(header.count).trimmingCharacters(in: .whitespaces) ?? ""
        let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
        let reply = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            + "Sec-WebSocket-Accept: \(Data(digest).base64EncodedString())\r\n\r\n"
        connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in })
        clients.append(connection)
        readFrame(connection)
    }

    private func readFrame(_ connection: NWConnection) {
        read(connection, 2) { head in
            let length = Int(head[1] & 0x7F)
            guard length >= 126 else {
                self.readBody(connection, head[0] & 0x0F, length)
                return
            }
            self.read(connection, length == 126 ? 2 : 8) { more in
                self.readBody(connection, head[0] & 0x0F, more.reduce(0) { $0 << 8 | Int($1) })
            }
        }
    }

    /// Client frames are masked: four key bytes, then the payload.
    private func readBody(_ connection: NWConnection, _ opcode: UInt8, _ length: Int) {
        read(connection, 4 + length) { bytes in
            let payload = (0..<length).map { bytes[4 + $0] ^ bytes[$0 % 4] }
            if opcode == 1 { self.texts.append(String(decoding: payload, as: UTF8.self)) }
            self.readFrame(connection)
        }
    }

    private func read(_ connection: NWConnection, _ count: Int, _ body: @escaping ([UInt8]) -> Void) {
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, _ in
            if let data = data, data.count == count { body([UInt8](data)) }
        }
    }
}
