import Foundation

/// Zero-config MQTT 3.1.1 over WSS (TLS) signaling transport for LuXian MacHost.
/// Runs with zero user accounts and zero manual server setup: connects automatically
/// to public TLS WebSocket MQTT brokers (EMQX primary + HiveMQ fallback) so a phone
/// on 5G or any remote Wi-Fi can discover and handshake with this Mac seamlessly.
/// Every payload remains Ed25519 end-to-end signed and verified by MacHost.
final class MQTTSignalingRelay {
    static let defaultBrokers = [
        "wss://broker.emqx.io:8084/mqtt",
        "wss://broker.hivemq.com:8884/mqtt"
    ]

    private let roomID: String
    private let onStatus: (String) -> Void
    private let onRequest: (_ path: String, _ body: Data, _ reply: @escaping (Int, Data) -> Void) -> Void

    private let queue = DispatchQueue(label: "luxian.mqtt.relay")
    private let session: URLSession
    private var ws: URLSessionWebSocketTask?
    private var pingTimer: DispatchSourceTimer?
    private var reconnectWork: DispatchWorkItem?
    private var stopped = false
    private var brokerIndex = 0
    private var backoffSec: Double = 1.5
    private var rxBuffer = Data()

    init(
        roomID: String,
        onStatus: @escaping (String) -> Void,
        onRequest: @escaping (_ path: String, _ body: Data, _ reply: @escaping (Int, Data) -> Void) -> Void
    ) {
        self.roomID = roomID.lowercased()
        self.onStatus = onStatus
        self.onRequest = onRequest
        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = true
        cfg.timeoutIntervalForRequest = 20
        self.session = URLSession(configuration: cfg)
    }

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopped = false
            self.connectNext()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopped = true
            self.reconnectWork?.cancel()
            self.reconnectWork = nil
            self.pingTimer?.cancel()
            self.pingTimer = nil
            self.ws?.cancel(with: .normalClosure, reason: nil)
            self.ws = nil
            self.session.invalidateAndCancel()
        }
    }

    private func connectNext() {
        guard !stopped else { return }
        pingTimer?.cancel()
        pingTimer = nil
        ws?.cancel(with: .goingAway, reason: nil)
        ws = nil
        rxBuffer.removeAll(keepingCapacity: false)

        let urlStr = Self.defaultBrokers[brokerIndex % Self.defaultBrokers.count]
        guard let url = URL(string: urlStr) else { return }
        onStatus("正在连接内置跨网穿透…")

        var req = URLRequest(url: url)
        req.setValue("mqtt", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        let task = session.webSocketTask(with: req)
        self.ws = task
        task.resume()

        let clientID = "lxm_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
        sendPacket(Self.encodeConnect(clientID: clientID, keepAlive: 30), on: task) { [weak self] ok in
            guard let self, ok, self.ws === task, !self.stopped else {
                self?.scheduleReconnect()
                return
            }
            self.receiveLoop(on: task)
        }
    }

    private func startPing(on task: URLSessionWebSocketTask) {
        pingTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 20, repeating: 20)
        t.setEventHandler { [weak self] in
            guard let self, self.ws === task, !self.stopped else { return }
            self.sendPacket(Data([0xC0, 0x00]), on: task) { ok in
                if !ok { self.scheduleReconnect() }
            }
        }
        t.resume()
        pingTimer = t
    }

    private func receiveLoop(on task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard self.ws === task, !self.stopped else { return }
                switch result {
                case .success(let msg):
                    switch msg {
                    case .data(let d):
                        self.rxBuffer.append(d)
                    case .string(let s):
                        self.rxBuffer.append(Data(s.utf8))
                    @unknown default:
                        break
                    }
                    self.drainPackets(on: task)
                    self.receiveLoop(on: task)
                case .failure:
                    self.scheduleReconnect()
                }
            }
        }
    }

    private func drainPackets(on task: URLSessionWebSocketTask) {
        while let (type, payload) = Self.popPacket(from: &rxBuffer) {
            switch type {
            case 2: // CONNACK
                guard payload.count >= 2, payload[1] == 0 else {
                    scheduleReconnect()
                    return
                }
                backoffSec = 1.5
                let topic = "luxian/v1/\(roomID)/req"
                sendPacket(Self.encodeSubscribe(packetID: 1, topic: topic), on: task) { [weak self] ok in
                    guard let self, ok else { self?.scheduleReconnect(); return }
                }
                startPing(on: task)
            case 9: // SUBACK
                onStatus("跨网自动穿透已在线（5G / 异地 Wi-Fi 一键直连）")
            case 3: // PUBLISH
                if let (_, body) = Self.decodePublish(payload: payload) {
                    handleIncomingPublish(body: body, on: task)
                }
            case 13: // PINGRESP
                break
            default:
                break
            }
        }
    }

    private func handleIncomingPublish(body: Data, on task: URLSessionWebSocketTask) {
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let reqID = obj["id"] as? String, !reqID.isEmpty, reqID.count <= 64,
              let path = obj["path"] as? String,
              let reqBodyStr = obj["body"] as? String else { return }
        let reqData = Data(reqBodyStr.utf8)
        let resTopic = "luxian/v1/\(roomID)/res/\(reqID)"
        onRequest(path, reqData) { [weak self] status, respData in
            guard let self else { return }
            let respObj: [String: Any] = [
                "id": reqID,
                "status": status,
                "body": String(data: respData, encoding: .utf8) ?? "{}"
            ]
            guard let json = try? JSONSerialization.data(withJSONObject: respObj) else { return }
            let pkt = Self.encodePublish(topic: resTopic, payload: json)
            self.queue.async {
                guard self.ws === task, !self.stopped else { return }
                self.sendPacket(pkt, on: task) { _ in }
            }
        }
    }

    private func sendPacket(_ data: Data, on task: URLSessionWebSocketTask, completion: @escaping (Bool) -> Void) {
        task.send(.data(data)) { [weak self] err in
            self?.queue.async {
                completion(err == nil)
            }
        }
    }

    private func scheduleReconnect() {
        guard !stopped else { return }
        pingTimer?.cancel()
        pingTimer = nil
        ws?.cancel(with: .goingAway, reason: nil)
        ws = nil
        brokerIndex = (brokerIndex + 1) % Self.defaultBrokers.count
        let delay = backoffSec
        backoffSec = min(10.0, backoffSec * 1.6)
        onStatus("跨网穿透重连中…")
        reconnectWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.connectNext()
        }
        reconnectWork = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: - Minimal RFC-compliant MQTT 3.1.1 Codec

    private static func encodeRemainingLength(_ n: Int) -> Data {
        var x = n
        var out = Data()
        repeat {
            var byte = UInt8(x & 0x7F)
            x >>= 7
            if x > 0 { byte |= 0x80 }
            out.append(byte)
        } while x > 0
        return out
    }

    private static func encodeUTF8(_ s: String) -> Data {
        let bytes = Data(s.utf8)
        var out = Data(capacity: 2 + bytes.count)
        out.append(UInt8((bytes.count >> 8) & 0xFF))
        out.append(UInt8(bytes.count & 0xFF))
        out.append(bytes)
        return out
    }

    private static func encodeConnect(clientID: String, keepAlive: UInt16) -> Data {
        var body = Data()
        body.append(encodeUTF8("MQTT"))
        body.append(0x04) // MQTT 3.1.1
        body.append(0x02) // Clean session
        body.append(UInt8((keepAlive >> 8) & 0xFF))
        body.append(UInt8(keepAlive & 0xFF))
        body.append(encodeUTF8(clientID))
        var pkt = Data([0x10])
        pkt.append(encodeRemainingLength(body.count))
        pkt.append(body)
        return pkt
    }

    private static func encodeSubscribe(packetID: UInt16, topic: String) -> Data {
        var body = Data()
        body.append(UInt8((packetID >> 8) & 0xFF))
        body.append(UInt8(packetID & 0xFF))
        body.append(encodeUTF8(topic))
        body.append(0x00) // QoS 0
        var pkt = Data([0x82])
        pkt.append(encodeRemainingLength(body.count))
        pkt.append(body)
        return pkt
    }

    private static func encodePublish(topic: String, payload: Data) -> Data {
        var body = encodeUTF8(topic)
        body.append(payload)
        var pkt = Data([0x30]) // PUBLISH QoS 0
        pkt.append(encodeRemainingLength(body.count))
        pkt.append(body)
        return pkt
    }

    private static func popPacket(from buf: inout Data) -> (UInt8, Data)? {
        guard buf.count >= 2 else { return nil }
        let first = buf[buf.startIndex]
        let type = first >> 4
        var mult = 1
        var remLen = 0
        var idx = 1
        while true {
            guard idx < buf.count else { return nil }
            let b = Int(buf[buf.startIndex + idx])
            remLen += (b & 0x7F) * mult
            idx += 1
            if (b & 0x80) == 0 { break }
            mult *= 128
            if idx > 4 {
                buf.removeAll()
                return nil
            }
        }
        let total = idx + remLen
        guard buf.count >= total else { return nil }
        let payload = Data(buf[(buf.startIndex + idx)..<(buf.startIndex + total)])
        buf.removeFirst(total)
        return (type, payload)
    }

    private static func decodePublish(payload: Data) -> (String, Data)? {
        guard payload.count >= 2 else { return nil }
        let tLen = (Int(payload[0]) << 8) | Int(payload[1])
        guard payload.count >= 2 + tLen else { return nil }
        let topic = String(data: payload[2..<(2 + tLen)], encoding: .utf8) ?? ""
        let body = Data(payload[(2 + tLen)...])
        return (topic, body)
    }
}
