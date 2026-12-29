import Foundation

/// Zero-config Dual-Active MQTT 3.1.1 over WSS (TLS) signaling transport for LuXian MacHost.
/// Connects SIMULTANEOUSLY to ALL public TLS WebSocket MQTT brokers (EMQX + HiveMQ) with
/// independent PINGRESP dead-socket watchdogs and request-ID deduplication so a single
/// broker idle-disconnect can NEVER cause broker split-brain between Mac and phone.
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
    private var workers: [BrokerWorker] = []
    private var stopped = false

    // Request deduplication & cached replies so dual-broker racing executes onRequest EXACTLY ONCE
    private struct InFlightOrDone {
        let createdAt: Date
        var reply: (Int, Data)?
        var extraReplyCallbacks: [(Int, Data) -> Void]
    }
    private var seenRequests: [String: InFlightOrDone] = [:]

    init(
        roomID: String,
        onStatus: @escaping (String) -> Void,
        onRequest: @escaping (_ path: String, _ body: Data, _ reply: @escaping (Int, Data) -> Void) -> Void
    ) {
        self.roomID = roomID.lowercased()
        self.onStatus = onStatus
        self.onRequest = onRequest
    }

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopped = false
            self.stopWorkersLocked()
            self.onStatus("正在连接双活跨网穿透通道…")
            for (idx, broker) in Self.defaultBrokers.enumerated() {
                let worker = BrokerWorker(
                    index: idx,
                    urlString: broker,
                    roomID: self.roomID,
                    queue: self.queue,
                    onStateChange: { [weak self] in self?.publishStatusLocked() },
                    onPublish: { [weak self] body, replyOnWorker in
                        self?.handleWorkerPublishLocked(body: body, replyOnWorker: replyOnWorker)
                    }
                )
                self.workers.append(worker)
                worker.start()
            }
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopped = true
            self.stopWorkersLocked()
            self.seenRequests.removeAll()
        }
    }

    private func stopWorkersLocked() {
        for w in workers { w.stop() }
        workers.removeAll()
    }

    private func publishStatusLocked() {
        guard !stopped else { return }
        let total = workers.count
        let online = workers.filter { $0.isReady }.count
        if online == total && total > 0 {
            onStatus("跨网双活穿透已在线（\(online)/\(total) · 5G / 异地 Wi-Fi 一键直连）")
        } else if online > 0 {
            onStatus("跨网穿透已在线（\(online)/\(total) · 备用通道热备中）")
        } else {
            onStatus("跨网穿透重连中…")
        }
    }

    private func pruneSeenLocked() {
        let cutoff = Date().addingTimeInterval(-30)
        seenRequests = seenRequests.filter { $0.value.createdAt > cutoff }
    }

    private func handleWorkerPublishLocked(body: Data, replyOnWorker: @escaping (String, Int, Data) -> Void) {
        guard !stopped,
              let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let reqID = obj["id"] as? String, !reqID.isEmpty, reqID.count <= 64,
              let path = obj["path"] as? String,
              let reqBodyStr = obj["body"] as? String else { return }

        pruneSeenLocked()
        if var existing = seenRequests[reqID] {
            if let cached = existing.reply {
                replyOnWorker(reqID, cached.0, cached.1)
            } else {
                existing.extraReplyCallbacks.append { status, data in
                    replyOnWorker(reqID, status, data)
                }
                seenRequests[reqID] = existing
            }
            return
        }

        seenRequests[reqID] = InFlightOrDone(createdAt: Date(), reply: nil, extraReplyCallbacks: [])
        let reqData = Data(reqBodyStr.utf8)
        onRequest(path, reqData) { [weak self] status, respData in
            guard let self else { return }
            self.queue.async {
                guard !self.stopped else { return }
                replyOnWorker(reqID, status, respData)
                if var entry = self.seenRequests[reqID] {
                    entry.reply = (status, respData)
                    let extras = entry.extraReplyCallbacks
                    entry.extraReplyCallbacks.removeAll()
                    self.seenRequests[reqID] = entry
                    for cb in extras { cb(status, respData) }
                }
            }
        }
    }

    // MARK: - Per-Broker Independent Worker with PINGRESP Watchdog

    private final class BrokerWorker {
        let index: Int
        let urlString: String
        let roomID: String
        let queue: DispatchQueue
        let onStateChange: () -> Void
        let onPublish: (_ body: Data, _ replyOnWorker: @escaping (String, Int, Data) -> Void) -> Void

        private let session: URLSession
        private var ws: URLSessionWebSocketTask?
        private var pingTimer: DispatchSourceTimer?
        private var pongDeadlineWork: DispatchWorkItem?
        private var reconnectWork: DispatchWorkItem?
        private var stopped = false
        private(set) var isReady = false
        private var backoffSec: Double = 1.5
        private var rxBuffer = Data()

        init(
            index: Int,
            urlString: String,
            roomID: String,
            queue: DispatchQueue,
            onStateChange: @escaping () -> Void,
            onPublish: @escaping (_ body: Data, _ replyOnWorker: @escaping (String, Int, Data) -> Void) -> Void
        ) {
            self.index = index
            self.urlString = urlString
            self.roomID = roomID
            self.queue = queue
            self.onStateChange = onStateChange
            self.onPublish = onPublish
            let cfg = URLSessionConfiguration.ephemeral
            cfg.waitsForConnectivity = true
            cfg.timeoutIntervalForRequest = 18
            self.session = URLSession(configuration: cfg)
        }

        func start() {
            stopped = false
            connect()
        }

        func stop() {
            stopped = true
            isReady = false
            reconnectWork?.cancel()
            reconnectWork = nil
            pongDeadlineWork?.cancel()
            pongDeadlineWork = nil
            pingTimer?.cancel()
            pingTimer = nil
            ws?.cancel(with: .normalClosure, reason: nil)
            ws = nil
            session.invalidateAndCancel()
        }

        private func connect() {
            guard !stopped else { return }
            isReady = false
            onStateChange()
            pongDeadlineWork?.cancel()
            pongDeadlineWork = nil
            pingTimer?.cancel()
            pingTimer = nil
            ws?.cancel(with: .goingAway, reason: nil)
            ws = nil
            rxBuffer.removeAll(keepingCapacity: false)

            guard let url = URL(string: urlString) else { return }
            let task = session.webSocketTask(with: url, protocols: ["mqtt"])
            self.ws = task
            task.resume()

            // Guard against stuck TCP/TLS connect that never receives CONNACK
            let handshakeWatch = DispatchWorkItem { [weak self, weak task] in
                guard let self, let task, self.ws === task, !self.isReady, !self.stopped else { return }
                self.scheduleReconnect()
            }
            pongDeadlineWork = handshakeWatch
            queue.asyncAfter(deadline: .now() + 12, execute: handshakeWatch)

            let clientID = "lxm\(index)_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(11).lowercased()
            sendPacket(MQTTSignalingRelay.encodeConnect(clientID: clientID, keepAlive: 30), on: task) { [weak self] ok in
                guard let self, self.ws === task, !self.stopped else { return }
                guard ok else { self.scheduleReconnect(); return }
                self.receiveLoop(on: task)
            }
        }

        private func startPing(on task: URLSessionWebSocketTask) {
            pingTimer?.cancel()
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 10, repeating: 10)
            t.setEventHandler { [weak self] in
                guard let self, self.ws === task, !self.stopped else { return }
                // Require PINGRESP within 5s so half-open NAT/proxy sockets reconnect immediately!
                self.pongDeadlineWork?.cancel()
                let wd = DispatchWorkItem { [weak self, weak task] in
                    guard let self, let task, self.ws === task, !self.stopped else { return }
                    self.scheduleReconnect()
                }
                self.pongDeadlineWork = wd
                self.queue.asyncAfter(deadline: .now() + 5, execute: wd)
                self.sendPacket(Data([0xC0, 0x00]), on: task) { ok in
                    if !ok, self.ws === task { self.scheduleReconnect() }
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
                        case .data(let d): self.rxBuffer.append(d)
                        case .string(let s): self.rxBuffer.append(Data(s.utf8))
                        @unknown default: break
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
            while let (type, payload) = MQTTSignalingRelay.popPacket(from: &rxBuffer) {
                switch type {
                case 2: // CONNACK
                    guard payload.count >= 2, payload[1] == 0 else {
                        scheduleReconnect()
                        return
                    }
                    let topic = "luxian/v1/\(roomID)/req"
                    sendPacket(MQTTSignalingRelay.encodeSubscribe(packetID: 1, topic: topic), on: task) { [weak self] ok in
                        if !ok, self?.ws === task { self?.scheduleReconnect() }
                    }
                case 9: // SUBACK
                    guard payload.count >= 3, payload[2] < 0x80 else {
                        scheduleReconnect()
                        return
                    }
                    backoffSec = 1.5
                    startPing(on: task)
                    pongDeadlineWork?.cancel()
                    pongDeadlineWork = nil
                    isReady = true
                    onStateChange()
                case 3: // PUBLISH
                    if let (_, body) = MQTTSignalingRelay.decodePublish(payload: payload) {
                        onPublish(body) { [weak self, weak task] reqID, status, respData in
                            guard let self, let task, self.ws === task, !self.stopped else { return }
                            let resTopic = "luxian/v1/\(self.roomID)/res/\(reqID)"
                            let respObj: [String: Any] = [
                                "id": reqID,
                                "status": status,
                                "body": String(data: respData, encoding: .utf8) ?? "{}"
                            ]
                            guard let json = try? JSONSerialization.data(withJSONObject: respObj) else { return }
                            let pkt = MQTTSignalingRelay.encodePublish(topic: resTopic, payload: json)
                            self.sendPacket(pkt, on: task) { _ in }
                        }
                    }
                case 13: // PINGRESP
                    pongDeadlineWork?.cancel()
                    pongDeadlineWork = nil
                default:
                    break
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
            isReady = false
            onStateChange()
            pongDeadlineWork?.cancel()
            pongDeadlineWork = nil
            pingTimer?.cancel()
            pingTimer = nil
            ws?.cancel(with: .goingAway, reason: nil)
            ws = nil
            let delay = backoffSec
            backoffSec = min(10.0, backoffSec * 1.6)
            reconnectWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.connect()
            }
            reconnectWork = work
            queue.asyncAfter(deadline: .now() + delay, execute: work)
        }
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
