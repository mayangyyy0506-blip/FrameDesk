import Foundation
import Network
import WebRTC
import CryptoKit
import ApplicationServices

struct PendingHostApproval: Identifiable {
    let id = UUID()
    let peerIP: String
    let peerName: String
    let peerID: String
    let digits: String
    let requestTrust: Bool
    let resolve: (_ input: Bool, _ audio: Bool, _ trust: Bool, _ ok: Bool) -> Void
}

private struct IncomingOffer: Decodable {
    let Version: Int
    let Mode: String
    let Nonce: String
    let SDP: String
    let Quality: Quality
    let Audio: Bool
    let DeviceName: String
    let DevicePub: String
    let Signature: String
    let Trust: Bool
    let ScreenWidth: Int?
    let ScreenHeight: Int?
    let Privacy: Bool?
    let HideCursor: Bool?
    let WANRetry: Bool?
}

/// Only collapse absolute phone positions still waiting for the main thread.
/// A button, relative delta or any other message seals the preceding position.
final class TouchInputQueue {
    private final class Slot {
        let channel: ObjectIdentifier
        var message: [String: Any]

        init(_ channel: ObjectIdentifier, _ message: [String: Any]) {
            self.channel = channel
            self.message = message
        }
    }

    private let lock = NSLock()
    private var pending: Slot?
    private let queue: DispatchQueue

    init(queue: DispatchQueue = .main) { self.queue = queue }

    func submit(_ message: [String: Any], from channel: ObjectIdentifier,
                deliver: @escaping ([String: Any]) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard message["type"] as? String == "move", message["touch"] as? Bool == true else {
            pending = nil
            queue.async { deliver(message) }
            return
        }
        if let pending, pending.channel == channel {
            pending.message = message
            return
        }
        let slot = Slot(channel, message)
        pending = slot
        queue.async {
            self.lock.lock()
            if self.pending === slot { self.pending = nil }
            let latest = slot.message
            self.lock.unlock()
            deliver(latest)
        }
    }
}

/// Mac Controlled Host: listens on TLS 1.3 port 47988 with the exact same v2
/// Ed25519 challenge-response + WebRTC protocol as Windows Host, allowing
/// Windows (or another Mac) to view and control this Mac with crisp native
/// resolution adaptation, ScreenCaptureKit system audio, and zero-capture privacy curtain.
final class MacHost: NSObject, ObservableObject {
    @Published private(set) var listening = false
    @Published private(set) var listeningIP = ""
    @Published private(set) var listeningPort: UInt16 = 47988
    @Published private(set) var inviteString = ""
    @Published private(set) var invitePin = ""
    @Published private(set) var mobileBaseURL = ""
    @Published private(set) var mobileInviteURL = ""
    @Published private(set) var activePeer = ""
    @Published private(set) var statusNote = ""
    @Published private(set) var relayStatus = ""
    @Published private(set) var directWANNote = ""
    @Published private(set) var localTCPBridgePort: UInt16 = WebRTCTCPBridge.preferredPort
    @Published var pendingApproval: PendingHostApproval?
    @Published var allowIncoming = true {
        didSet {
            if !allowIncoming {
                closeInvite()
                stopActiveSession("本机已关闭允许被连接")
            }
        }
    }
    var ctrlAsCommand = true {
        didSet { injector.ctrlAsCommand = ctrlAsCommand }
    }
    var externalBusy: (() -> Bool)?
    var headlessTestMode = false
    var onTestInput: (([String: Any]) -> Void)?
    var onReadyPort: ((UInt16) -> Void)?

    private let store: TrustStore
    private let displayManager: MacDisplayManager
    private let netQueue = DispatchQueue(label: "framedesk.machost.net")
    private var listener: NWListener?
    private var certHash = ""
    private var inviteUntil = Date.distantPast
    private var nonces: [String: Date] = [:]
    private let tcpBridge = WebRTCTCPBridge()
    private let upnpMapper = UPnPPortMapper()
    private var discoveredPublicIPv4 = ""
    private var mappedExternalTCPPort: UInt16 = 0
    private var mappedProtocolName = ""
    var manualPublicTCPPort: UInt16 = 0 {
        didSet { updateDirectWANNote() }
    }

    private let factory = RTCPeerConnectionFactory(
        encoderFactory: RTCVideoEncoderFactoryH264(),
        decoderFactory: RTCVideoDecoderFactoryH264()
    )
    private var pc: RTCPeerConnection?
    private var videoSender: RTCRtpSender?
    private var activeQuality = Quality()
    private let touchInputs = TouchInputQueue()
    private var dc: RTCDataChannel?
    private var audioDC: RTCDataChannel?
    private var capture: MacCapture?
    private var injector = MacInputInjector()
    private var allowInput = false
    private var inputActive = false
    private var activePeerPub = ""
    private var activeSessionID = ""
    private var handshakeStartedAt: Double = 0
    private var pendingPrivacy = false
    private var hostIceCandidates: [[String: Any]] = []
    private var cachedTurnServers: [[String: Any]] = []
    private var cachedTurnFetchedAt: Date = .distantPast
    private var leaseTimer: Timer?
    private var lastPing: Double = 0
    private var releasedForGap = false
    private var activityToken: NSObjectProtocol?
    private var disconnectGraceWork: DispatchWorkItem?
    private var inviteTimer: Timer?
    private var lastClipCount = NSPasteboard.general.changeCount
    private var lastClipText = ""
    private var lastClipCheck: Double = 0

    // WAN Relay (Built-in zero-config WSS MQTT auto-relay + optional custom Cloudflare Worker)
    private var relayURL = ""
    private var turnURL = ""
    private var turnUser = ""
    private var turnPass = ""
    private var relayTask: Task<Void, Never>?
    private var mqttRelay: MQTTSignalingRelay?
    var relayRoomID: String { store.deviceID.replacingOccurrences(of: " ", with: "").lowercased() }

    init(store: TrustStore) {
        self.store = store
        self.displayManager = MacDisplayManager(stateDir: store.stateDirectory)
        super.init()
        self.displayManager.recoverPending()
        self.displayManager.onEmergencyBreakout = { [weak self] in
            self?.stopActiveSession("Mac 本机按下急停热键（Control+Option+F10），已恢复亮屏并断开", userStopped: true)
        }
    }

    var isBusy: Bool { pc != nil || pendingApproval != nil }

    func startListening(ip: String, port: UInt16 = 47988) {
        stopListening()
        guard let tlsId = store.loadOrCreateTLSIdentity() else {
            DispatchQueue.main.async { self.statusNote = "无法初始化本机 TLS 证书" }
            return
        }
        certHash = tlsId.certHash
        let tlsOpts = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tlsOpts.securityProtocolOptions, tlsId.secIdentity)
        sec_protocol_options_set_min_tls_protocol_version(tlsOpts.securityProtocolOptions, .TLSv13)
        let params = NWParameters(tls: tlsOpts)
        params.allowLocalEndpointReuse = true
        if ip == "127.0.0.1" {
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(ip), port: port == 0 ? .any : NWEndpoint.Port(rawValue: port)!)
        }
        do {
            let ln: NWListener
            if ip == "127.0.0.1" {
                ln = try NWListener(using: params)
            } else if port == 0 {
                ln = try NWListener(using: params)
            } else {
                ln = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
            }
            ln.stateUpdateHandler = { [weak self] state in
                DispatchQueue.main.async {
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.listening = true
                        self.listeningIP = ip
                        self.listeningPort = ln.port?.rawValue ?? port
                        self.mobileBaseURL = "https://\(ip):\(self.listeningPort)/mobile"
                        self.statusNote = "已就绪：已信任设备可直接免码连接本机"
                        self.onReadyPort?(self.listeningPort)
                        if !self.headlessTestMode && ip != "127.0.0.1" {
                            self.startDirectWANServices(ip: ip)
                        }
                    case .failed(let err):
                        self.listening = false
                        self.statusNote = "监听失败：\(err.localizedDescription)"
                    default: break
                    }
                }
            }
            ln.newConnectionHandler = { [weak self] conn in
                self?.handleConnection(conn)
            }
            ln.start(queue: netQueue)
            self.listener = ln
        } catch {
            DispatchQueue.main.async { self.statusNote = "无法启动监听：\(error.localizedDescription)" }
        }
    }

    func stopListening() {
        stopRelay()
        upnpMapper.stop()
        tcpBridge.stop()
        closeInvite()
        stopActiveSession("本机已停止监听")
        listener?.cancel()
        listener = nil
        DispatchQueue.main.async {
            self.listening = false
            self.directWANNote = ""
        }
    }

    private func startDirectWANServices(ip: String) {
        tcpBridge.start(preferredPort: WebRTCTCPBridge.preferredPort)
        localTCPBridgePort = tcpBridge.listeningPort
        DirectNetwork.refreshAsync(localIP: ip) { [weak self] pubIP in
            DispatchQueue.main.async {
                guard let self else { return }
                if !pubIP.isEmpty { self.discoveredPublicIPv4 = pubIP }
                self.updateDirectWANNote()
            }
        }
        upnpMapper.start(localIP: ip, internalPort: tcpBridge.listeningPort, deviceID: store.deviceID) { [weak self] extPort, proto in
            DispatchQueue.main.async {
                guard let self else { return }
                self.mappedExternalTCPPort = extPort
                self.mappedProtocolName = proto
                self.updateDirectWANNote()
            }
        }
    }

    private func updateDirectWANNote() {
        guard !headlessTestMode, listening else {
            directWANNote = ""
            return
        }
        let hasPub = DirectNetwork.isPublicRoutableIPv4(discoveredPublicIPv4)
        if mappedExternalTCPPort > 0 {
            directWANNote = "公网直连就绪（已绕过代理虚拟网卡 · \(mappedProtocolName) TCP \(mappedExternalTCPPort) 穿墙已自动开启）"
        } else if manualPublicTCPPort > 0 {
            directWANNote = "公网直连就绪（已绕过代理虚拟网卡 · 手动 TCP \(manualPublicTCPPort) -> 本机 \(localTCPBridgePort) 穿墙已开启）"
        } else if hasPub {
            directWANNote = "真公网 IPv4 直连已就绪（已绕过代理虚拟网卡 · 路由器开启 UPnP 可自动打通纯 TCP 公司网）"
        } else {
            directWANNote = "物理网卡直通已开启（自动绕过代理 Fake-IP 虚拟网卡）"
        }
    }

    func configureRelay(url: String, turnURL: String, turnUser: String, turnPass: String, enabled: Bool) {
        stopRelay()
        let clean = url.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.relayURL = (enabled && (clean.hasPrefix("https://") || clean.hasPrefix("http://"))) ? clean : ""
        let newTurnURL = turnURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let newTurnUser = turnUser.trimmingCharacters(in: .whitespacesAndNewlines)
        let newTurnPass = turnPass.trimmingCharacters(in: .whitespacesAndNewlines)
        if newTurnURL != self.turnURL || newTurnUser != self.turnUser || newTurnPass != self.turnPass {
            self.cachedTurnServers = []
            self.cachedTurnFetchedAt = .distantPast
        }
        self.turnURL = newTurnURL
        self.turnUser = newTurnUser
        self.turnPass = newTurnPass
        if self.turnURL.hasPrefix("https://") || self.turnURL.hasPrefix("http://") {
            prefetchDynamicTurnServers()
        }
        guard !headlessTestMode else {
            DispatchQueue.main.async { self.relayStatus = "" }
            return
        }
        // Always start built-in zero-config WSS MQTT auto-relay so 5G / remote Wi-Fi works out of the box!
        let mqtt = MQTTSignalingRelay(
            roomID: relayRoomID,
            onStatus: { [weak self] msg in
                DispatchQueue.main.async {
                    guard let self, self.relayURL.isEmpty else { return }
                    self.relayStatus = msg
                }
            },
            onRequest: { [weak self] path, bodyData, replyFn in
                guard let self else { return }
                self.netQueue.async {
                    self.handleProtocolPOST(path: path, body: bodyData, remoteIP: "跨网 5G/Wi-Fi", isWAN: true, reply: replyFn)
                }
            }
        )
        self.mqttRelay = mqtt
        mqtt.start()
        if !self.relayURL.isEmpty {
            startRelayLoop()
        }
    }

    private func stopRelay() {
        mqttRelay?.stop()
        mqttRelay = nil
        relayTask?.cancel()
        relayTask = nil
    }

    private func prefetchDynamicTurnServers() {
        let urlStr = self.turnURL
        guard urlStr.hasPrefix("https://") || urlStr.hasPrefix("http://"),
              let url = URL(string: urlStr) else { return }
        let user = self.turnUser
        let pass = self.turnPass
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        if !pass.isEmpty && user.isEmpty {
            req.setValue("Bearer \(pass)", forHTTPHeaderField: "Authorization")
        }
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            guard let self, let data, let parsed = Self.parseTurnAPIResponse(data) else { return }
            self.netQueue.async {
                self.cachedTurnServers = parsed
                self.cachedTurnFetchedAt = Date()
            }
        }.resume()
    }

    private static func parseTurnAPIResponse(_ data: Data) -> [[String: Any]]? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) else { return nil }
        var rawList: [[String: Any]] = []
        if let arr = obj as? [[String: Any]] {
            rawList = arr
        } else if let dict = obj as? [String: Any] {
            if let arr = dict["iceServers"] as? [[String: Any]] { rawList = arr }
            else if let arr = dict["ice_servers"] as? [[String: Any]] { rawList = arr }
            else if let s = dict["iceServers"] as? [String: Any] { rawList = [s] }
            else if dict["urls"] != nil { rawList = [dict] }
        }
        var out: [[String: Any]] = []
        for item in rawList {
            var urls: [String] = []
            if let u = item["urls"] as? String, !u.isEmpty { urls = [u] }
            else if let arr = item["urls"] as? [String] { urls = arr.filter { !$0.isEmpty } }
            guard !urls.isEmpty else { continue }
            var entry: [String: Any] = ["urls": urls]
            if let u = item["username"] as? String, !u.isEmpty { entry["username"] = u }
            if let c = item["credential"] as? String, !c.isEmpty { entry["credential"] = c }
            out.append(entry)
        }
        return out.isEmpty ? nil : out
    }

    /// Returns configured TURN ICE server dicts (either fetched from Metered/Turnix API URL or direct turn:/turns: URI).
    private func resolveTurnServerDicts() -> [[String: Any]] {
        let raw = self.turnURL
        guard !raw.isEmpty else { return [] }
        if raw.hasPrefix("https://") || raw.hasPrefix("http://") {
            if Date().timeIntervalSince(cachedTurnFetchedAt) > 240 || cachedTurnServers.isEmpty {
                let sem = DispatchSemaphore(value: 0)
                if let url = URL(string: raw) {
                    var req = URLRequest(url: url)
                    req.timeoutInterval = 3.5
                    if !turnPass.isEmpty && turnUser.isEmpty {
                        req.setValue("Bearer \(turnPass)", forHTTPHeaderField: "Authorization")
                    }
                    URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
                        if let self, let data, let parsed = Self.parseTurnAPIResponse(data) {
                            self.cachedTurnServers = parsed
                            self.cachedTurnFetchedAt = Date()
                        }
                        sem.signal()
                    }.resume()
                    _ = sem.wait(timeout: .now() + 3.6)
                }
            }
            return cachedTurnServers
        }
        let urls = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !urls.isEmpty else { return [] }
        var entry: [String: Any] = ["urls": urls]
        if !turnUser.isEmpty { entry["username"] = turnUser }
        if !turnPass.isEmpty { entry["credential"] = turnPass }
        return [entry]
    }

    private func startRelayLoop() {
        let base = self.relayURL
        let room = self.relayRoomID
        guard !base.isEmpty else { return }
        DispatchQueue.main.async { self.relayStatus = "正在连接外网穿透中继…" }
        let htmlSnapshot = self.loadMobileAsset("index.html")
        relayTask = Task.detached(priority: .utility) { [weak self] in
            // Upload mobile HTML once so 5G phone can load it over Cloudflare trusted HTTPS
            if let html = htmlSnapshot,
               let upURL = URL(string: "\(base)/r/\(room)/upload-mobile") {
                var req = URLRequest(url: upURL)
                req.httpMethod = "POST"
                req.setValue("text/html; charset=utf-8", forHTTPHeaderField: "Content-Type")
                req.httpBody = html
                _ = try? await URLSession.shared.data(for: req)
            }
            var connectedOnce = false
            while !Task.isCancelled {
                guard let self, let pollURL = URL(string: "\(base)/r/\(room)/poll") else { break }
                var req = URLRequest(url: pollURL)
                req.httpMethod = "POST"
                req.timeoutInterval = 35
                do {
                    let (data, resp) = try await URLSession.shared.data(for: req)
                    guard let http = resp as? HTTPURLResponse else { continue }
                    if !connectedOnce && (http.statusCode == 200 || http.statusCode == 204) {
                        connectedOnce = true
                        await MainActor.run { self.relayStatus = "外网穿透已在线（支持 5G / 跨网直连）" }
                    }
                    if http.statusCode == 204 { continue }
                    if http.statusCode == 200,
                       let job = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let jobID = job["id"] as? String,
                       let path = job["path"] as? String,
                       let bodyStr = job["body"] as? String {
                        let bodyData = Data(bodyStr.utf8)
                        let replyFn: (Int, Data) -> Void = { status, respBody in
                            Task.detached {
                                guard let replyURL = URL(string: "\(base)/r/\(room)/reply") else { return }
                                var rReq = URLRequest(url: replyURL)
                                rReq.httpMethod = "POST"
                                rReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
                                let payload: [String: Any] = [
                                    "id": jobID,
                                    "status": status,
                                    "body": String(data: respBody, encoding: .utf8) ?? "{}"
                                ]
                                rReq.httpBody = try? JSONSerialization.data(withJSONObject: payload)
                                _ = try? await URLSession.shared.data(for: rReq)
                            }
                        }
                        self.netQueue.async { [weak self] in
                            self?.handleProtocolPOST(path: path, body: bodyData, remoteIP: "外网 5G/WAN", isWAN: true, reply: replyFn)
                        }
                    } else {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                    }
                } catch {
                    if Task.isCancelled { break }
                    connectedOnce = false
                    await MainActor.run { self.relayStatus = "外网中继重连中…" }
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                }
            }
        }
    }

    func openInvite() {
        guard listening, !listeningIP.isEmpty, !certHash.isEmpty else { return }
        allowIncoming = true
        inviteUntil = Date().addingTimeInterval(300)
        let full = "\(listeningIP):\(listeningPort)#\(certHash)"
        let prefix = String(certHash.prefix(20))
        let formatted = stride(from: 0, to: 20, by: 5).map {
            String(prefix.dropFirst($0).prefix(5))
        }.joined(separator: " ")
        var mobileURL = "https://\(self.listeningIP):\(self.listeningPort)/mobile#code=\(prefix)&room=\(self.relayRoomID)"
        if !self.relayURL.isEmpty {
            let encRelay = self.relayURL.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? self.relayURL
            mobileURL += "&relay=\(encRelay)"
        }
        DispatchQueue.main.async {
            self.inviteString = full
            self.invitePin = formatted
            self.mobileInviteURL = mobileURL
            self.inviteTimer?.invalidate()
            self.inviteTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: false) { [weak self] _ in
                self?.closeInvite()
            }
        }
    }

    func closeInvite() {
        inviteUntil = .distantPast
        DispatchQueue.main.async {
            self.inviteTimer?.invalidate()
            self.inviteTimer = nil
            self.inviteString = ""
            self.invitePin = ""
            self.mobileInviteURL = ""
        }
    }

    func stopActiveSession(_ reason: String = "已断开连接", userStopped: Bool = false) {
        if Thread.isMainThread {
            stopActiveSessionOnMain(reason, userStopped: userStopped)
        } else {
            DispatchQueue.main.async {
                self.stopActiveSessionOnMain(reason, userStopped: userStopped)
            }
        }
    }

    private func stopActiveSessionOnMain(_ reason: String, userStopped: Bool) {
        // Restore Mac display & remove black privacy curtain FIRST (<10ms instant wake!)
        self.displayManager.restore()
        self.injector.releaseAll()
        self.tcpBridge.setTarget(ip: "127.0.0.1", port: 0)
        if userStopped {
            self.sendControl(["type": "bye", "reason": "peer_stopped"])
        }
        self.disconnectGraceWork?.cancel()
        self.disconnectGraceWork = nil
        self.leaseTimer?.invalidate()
        self.leaseTimer = nil
        if let token = self.activityToken {
            ProcessInfo.processInfo.endActivity(token)
            self.activityToken = nil
        }
        self.capture?.stop()
        self.capture = nil
        self.videoSender = nil
        self.audioDC?.close()
        self.audioDC = nil
        self.dc?.delegate = nil
        self.dc?.close()
        self.dc = nil
        self.pc?.delegate = nil
        self.pc?.close()
        self.pc = nil
        self.allowInput = false
        self.inputActive = false
        self.activePeer = ""
        self.activePeerPub = ""
        self.activeSessionID = ""
        self.handshakeStartedAt = 0
        self.pendingPrivacy = false
        self.hostIceCandidates.removeAll()
        if let pending = self.pendingApproval {
            self.pendingApproval = nil
            pending.resolve(false, false, false, false)
        }
        if self.listening {
            self.statusNote = reason
        }
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: netQueue)
        var buffer = Data()
        func readMore() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
                guard let self else { conn.cancel(); return }
                if let data { buffer.append(data) }
                if let (method, path, headers, body) = self.parseHTTP(buffer) {
                    self.routeHTTP(conn: conn, method: method, path: path, headers: headers, body: body)
                    return
                }
                if isComplete || error != nil || buffer.count > 131072 {
                    conn.cancel()
                    return
                }
                readMore()
            }
        }
        readMore()
    }

    private func parseHTTP(_ data: Data) -> (String, String, [String: String], Data)? {
        let sep = Data("\r\n\r\n".utf8)
        guard let range = data.range(of: sep) else { return nil }
        guard let headerText = String(data: data[..<range.lowerBound], encoding: .utf8) else { return nil }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }
        let bodyStart = range.upperBound
        let contentLen = Int(headers["content-length"] ?? "0") ?? 0
        guard data.count - bodyStart >= contentLen else { return nil }
        let body = data[bodyStart..<(bodyStart + contentLen)]
        return (String(parts[0]), String(parts[1]), headers, Data(body))
    }

    private func sendHTTP(_ conn: NWConnection, status: Int, body: Data, contentType: String = "application/json", headOnly: Bool = false) {
        let statusText: String
        switch status {
        case 200: statusText = "OK"
        case 400: statusText = "Bad Request"
        case 403: statusText = "Forbidden"
        case 404: statusText = "Not Found"
        case 409: statusText = "Conflict"
        case 422: statusText = "Unprocessable Entity"
        default: statusText = "Error"
        }
        let head = "HTTP/1.1 \(status) \(statusText)\r\nContent-Type: \(contentType)\r\nX-Content-Type-Options: nosniff\r\nCache-Control: no-store\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(head.utf8)
        if !headOnly {
            payload.append(body)
        }
        conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
    }

    private func loadMobileAsset(_ name: String) -> Data? {
        let parts = name.split(separator: ".", maxSplits: 1).map(String.init)
        if parts.count == 2,
           let url = Bundle.main.url(forResource: parts[0], withExtension: parts[1], subdirectory: "mobile"),
           let data = try? Data(contentsOf: url) {
            return data
        }
        let devPaths = [
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("apps/mobile-web/\(name)"),
            Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/mobile/\(name)")
        ]
        for u in devPaths {
            if let data = try? Data(contentsOf: u) { return data }
        }
        return nil
    }

    private func isPrivateOrLoopback(_ ip: String) -> Bool {
        if ip == "127.0.0.1" || ip == "::1" { return true }
        let parts = ip.split(separator: ".").compactMap { UInt8($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 10 || (parts[0] == 192 && parts[1] == 168) || (parts[0] == 172 && (16...31).contains(parts[1]))
    }

    private func sendJSONError(_ conn: NWConnection, status: Int, code: String, detail: String? = nil) {
        var obj: [String: String] = ["error": code]
        if let detail, !detail.isEmpty { obj["detail"] = detail }
        let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
        sendHTTP(conn, status: status, body: data)
    }

    private func remoteIP(_ conn: NWConnection) -> String {
        if case .hostPort(let host, _) = conn.endpoint {
            var s = "\(host)"
            if let pct = s.firstIndex(of: "%") { s = String(s[..<pct]) }
            if s.hasPrefix("::ffff:") { s = String(s.dropFirst(7)) }
            return s
        }
        return ""
    }

    private func issueNonce() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let nonce = TrustStore.hexEncode(bytes)
        let now = Date()
        nonces = nonces.filter { $0.value > now }
        nonces[nonce] = now.addingTimeInterval(30)
        return nonce
    }

    private func consumeNonce(_ nonce: String) -> Bool {
        guard nonce.count == 64, let exp = nonces.removeValue(forKey: nonce) else { return false }
        return exp > Date()
    }

    private func extractSDPFingerprint(_ sdp: String) -> (digits: String, full: String)? {
        let lines = sdp.components(separatedBy: .newlines)
        let hashes = lines.compactMap { line -> String? in
            let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard t.hasPrefix("a=fingerprint:sha-256 ") else { return nil }
            return t.split(separator: " ").last.map { String($0).replacingOccurrences(of: ":", with: "").uppercased() }
        }
        guard let full = hashes.first, full.count == 64, Set(hashes).count == 1 else { return nil }
        let digits = stride(from: 0, to: 16, by: 4).map { String(full.dropFirst($0).prefix(4)) }.joined(separator: " ")
        return (digits, full)
    }

    private func routeHTTP(conn: NWConnection, method: String, path: String, headers: [String: String], body: Data) {
        let ip = remoteIP(conn)
        guard isPrivateOrLoopback(ip) else {
            sendJSONError(conn, status: 403, code: "forbidden")
            return
        }
        let cleanPath = path.split(separator: "?").first.map(String.init) ?? path
        if method == "GET" || method == "HEAD" {
            let asset: (String, String)?
            switch cleanPath {
            case "/", "/mobile", "/mobile/": asset = ("index.html", "text/html; charset=utf-8")
            case "/manifest.webmanifest": asset = ("manifest.webmanifest", "application/manifest+json; charset=utf-8")
            case "/icon.png": asset = ("icon.png", "image/png")
            case "/icon.svg": asset = ("icon.svg", "image/svg+xml")
            default: asset = nil
            }
            if let (file, ct) = asset, let data = loadMobileAsset(file) {
                sendHTTP(conn, status: 200, body: data, contentType: ct, headOnly: method == "HEAD")
                return
            }
            sendJSONError(conn, status: 404, code: "not_found")
            return
        }
        let origin = headers["origin"]
        let hostHeader = headers["host"] ?? ""
        let sameOrigin = origin == nil || (!hostHeader.isEmpty && origin == "https://\(hostHeader)")
        guard method == "POST", sameOrigin, headers["content-type"]?.contains("application/json") == true else {
            sendJSONError(conn, status: 403, code: "forbidden")
            return
        }
        handleProtocolPOST(path: cleanPath, body: body, remoteIP: ip, isWAN: false) { status, data in
            self.sendHTTP(conn, status: status, body: data)
        }
    }

    private func jsonErrorData(_ code: String, detail: String? = nil) -> Data {
        var obj: [String: String] = ["error": code]
        if let detail, !detail.isEmpty { obj["detail"] = detail }
        return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
    }

    private func handleProtocolPOST(path: String, body: Data, remoteIP ip: String, isWAN: Bool, reply: @escaping (Int, Data) -> Void) {
        if path == "/bye" {
            if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let sid = obj["SessionID"] as? String, !sid.isEmpty,
               let pub = (obj["DevicePub"] as? String)?.lowercased(), !pub.isEmpty {
                DispatchQueue.main.async {
                    if self.activeSessionID == sid && self.activePeerPub == pub {
                        self.stopActiveSession("对端已退出远程")
                    }
                }
            }
            reply(200, Data("{\"ok\":true}".utf8))
            return
        }
        if path == "/ice" {
            guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let sid = obj["SessionID"] as? String, !sid.isEmpty,
                  let pub = (obj["DevicePub"] as? String)?.lowercased(), !pub.isEmpty else {
                reply(400, jsonErrorData("bad_request"))
                return
            }
            let since = (obj["Since"] as? Int) ?? 0
            let incoming = obj["Candidates"] as? [[String: Any]] ?? []
            DispatchQueue.main.async {
                guard let peer = self.pc,
                      !self.activeSessionID.isEmpty,
                      self.activeSessionID == sid,
                      self.activePeerPub == pub else {
                    reply(404, self.jsonErrorData("no_session"))
                    return
                }
                for item in incoming {
                    if let candStr = item["candidate"] as? String, !candStr.isEmpty {
                        let mid = item["sdpMid"] as? String
                        let idx = Int32((item["sdpMLineIndex"] as? Int) ?? 0)
                        let ice = RTCIceCandidate(sdp: candStr, sdpMLineIndex: idx, sdpMid: mid)
                        peer.add(ice) { _ in }
                    }
                }
                let start = max(0, min(since, self.hostIceCandidates.count))
                let slice = Array(self.hostIceCandidates[start...])
                let respObj: [String: Any] = [
                    "Candidates": slice,
                    "Total": self.hostIceCandidates.count
                ]
                let data = (try? JSONSerialization.data(withJSONObject: respObj)) ?? Data("{}".utf8)
                reply(200, data)
            }
            return
        }
        if path == "/challenge" {
            let nonce = issueNonce()
            let turnServers = resolveTurnServerDicts()
            var resp: [String: Any] = [
                "Nonce": nonce,
                "DeviceID": store.deviceID,
                "DeviceName": store.deviceName,
                "DevicePub": store.publicKeyHex,
                "Sig": store.signHostChallenge(nonce: nonce, certHash: certHash),
                "CertHash": certHash,
                "RoomID": relayRoomID
            ]
            if !relayURL.isEmpty { resp["RelayURL"] = relayURL }
            if !turnServers.isEmpty {
                resp["IceServers"] = turnServers
                if let first = turnServers.first,
                   let urls = first["urls"] as? [String], let u = urls.first {
                    resp["TurnURL"] = u
                    if let usr = first["username"] as? String { resp["TurnUser"] = usr }
                    if let pwd = first["credential"] as? String { resp["TurnPass"] = pwd }
                }
            }
            let data = (try? JSONSerialization.data(withJSONObject: resp)) ?? Data()
            reply(200, data)
            return
        }
        guard path == "/pair" else {
            reply(404, jsonErrorData("not_found"))
            return
        }
        guard let offer = try? JSONDecoder().decode(IncomingOffer.self, from: body),
              offer.Version == 2, offer.Quality.valid,
              let fp = extractSDPFingerprint(offer.SDP) else {
            reply(400, jsonErrorData("bad_request"))
            return
        }
        guard consumeNonce(offer.Nonce) else {
            reply(403, jsonErrorData("invalid_nonce"))
            return
        }
        guard TrustStore.verifyClientPair(pubHex: offer.DevicePub, nonce: offer.Nonce, certHash: certHash, sdpFingerprint: fp.full, sigHex: offer.Signature) else {
            reply(403, jsonErrorData("bad_signature"))
            return
        }
        let resolvedTurnServers = isWAN ? resolveTurnServerDicts() : []
        let wanEndpoints = isWAN ? DirectNetwork.resolveWANEndpoints(localIP: self.listeningIP) : ([], "")
        DispatchQueue.main.async {
            if !wanEndpoints.1.isEmpty {
                self.discoveredPublicIPv4 = wanEndpoints.1
                self.updateDirectWANNote()
            }
            guard self.allowIncoming else {
                reply(403, self.jsonErrorData("disabled"))
                return
            }
            if self.externalBusy?() == true {
                reply(409, self.jsonErrorData("busy"))
                return
            }
            let offerPub = offer.DevicePub.lowercased()
            let trustedPeer = self.store.device(pubKey: offer.DevicePub)
            if self.isBusy {
                // Allow same trusted peer to cleanly take over its own stale/zombie session,
                // OR reclaim any stuck handshake (no DataChannel opened after 10s) — eliminates 409 lockouts!
                let isSameTrusted = (trustedPeer != nil && !self.activePeerPub.isEmpty && self.activePeerPub == offerPub)
                let isStaleHandshake = (self.pc != nil && self.dc == nil && self.handshakeStartedAt > 0 && (CACurrentMediaTime() - self.handshakeStartedAt) > 10.0)
                if isSameTrusted || isStaleHandshake {
                    self.stopActiveSessionOnMain("已接管新连接请求", userStopped: false)
                } else {
                    reply(409, self.jsonErrorData("busy"))
                    return
                }
            }
            let peerName = offer.DeviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? ip : offer.DeviceName
            if let trusted = trustedPeer {
                self.store.touch(pubKey: offer.DevicePub, name: peerName, endpoint: isWAN ? trusted.endpoint : ip)
                self.negotiateWebRTC(reply: reply, offer: offer, peerLabel: "已信任 · \(peerName)", allowInput: true, allowAudio: offer.Audio, mutualGranted: trusted.mutual, isWAN: isWAN, directStunURLs: wanEndpoints.0, extraTurnServers: resolvedTurnServers)
                return
            }
            if offer.Mode == "trusted" {
                reply(403, self.jsonErrorData("untrusted"))
                return
            }
            guard offer.Mode == "invite", Date() < self.inviteUntil else {
                reply(403, self.jsonErrorData("invite_closed"))
                return
            }
            NSApp.requestUserAttention(.criticalRequest)
            self.pendingApproval = PendingHostApproval(
                peerIP: ip,
                peerName: peerName,
                peerID: TrustStore.fingerprint(offer.DevicePub),
                digits: fp.digits,
                requestTrust: offer.Trust
            ) { [weak self] allowIn, allowAu, allowTrust, ok in
                guard let self else { return }
                self.pendingApproval = nil
                guard ok else {
                    reply(403, self.jsonErrorData("denied"))
                    return
                }
                self.closeInvite()
                let mutual = offer.Trust && allowTrust
                if mutual {
                    self.store.trust(pubKey: offer.DevicePub, name: peerName, endpoint: isWAN ? "" : ip, mutual: true)
                }
                self.negotiateWebRTC(reply: reply, offer: offer, peerLabel: peerName, allowInput: allowIn, allowAudio: allowAu && offer.Audio, mutualGranted: mutual, isWAN: isWAN, directStunURLs: wanEndpoints.0, extraTurnServers: resolvedTurnServers)
            }
        }
    }

    /// Upgrades H.264 profile-level-id level byte (last 2 hex chars, e.g. 1f = Level 3.1)
    /// to Level 5.1 (33) in the remote offer copy passed to VideoToolbox so libwebrtc does
    /// not reject >720p screen frames (encoded=0) or downscale them to blurry 672x438.
    private static func upgradeH264LevelInSDP(_ sdp: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "profile-level-id=([0-9a-fA-F]{4})([0-9a-fA-F]{2})") else {
            return sdp
        }
        let ns = sdp as NSString
        let matches = regex.matches(in: sdp, range: NSRange(location: 0, length: ns.length))
        var out = sdp
        for m in matches.reversed() {
            let prefix = ns.substring(with: m.range(at: 1))
            let lvlHex = ns.substring(with: m.range(at: 2))
            if let lvl = UInt8(lvlHex, radix: 16), lvl < 0x33 {
                let replacement = "profile-level-id=\(prefix)33"
                if let range = Range(m.range, in: out) {
                    out.replaceSubrange(range, with: replacement)
                }
            }
        }
        return out
    }

    private func applyVideoEncoding(sender: RTCRtpSender, quality: Quality) {
        let params = sender.parameters
        guard !params.encodings.isEmpty else { return }
        params.degradationPreference = NSNumber(value: RTCDegradationPreference.maintainResolution.rawValue)
        let maxBps = max(quality.Kbps, 8000) * 1000
        for enc in params.encodings {
            enc.isActive = true
            enc.maxBitrateBps = NSNumber(value: maxBps)
            enc.minBitrateBps = nil
            enc.maxFramerate = NSNumber(value: quality.FPS)
            enc.scaleResolutionDownBy = NSNumber(value: 1.0)
        }
        sender.parameters = params
    }

    private func negotiateWebRTC(reply: @escaping (Int, Data) -> Void, offer: IncomingOffer, peerLabel: String,
                                 allowInput: Bool, allowAudio: Bool, mutualGranted: Bool, isWAN: Bool,
                                 directStunURLs: [String] = [], extraTurnServers: [[String: Any]] = []) {
        // Tell the phone why video cannot start before opening the control channel.
        if !headlessTestMode && offer.HideCursor == true && !MacPermissions.hasScreenRecording {
            let note = "Mac 无法录制屏幕，请先退出并重新打开璐线。若仍失败，请检查系统设置中的屏幕录制权限。"
            statusNote = note
            reply(422, jsonErrorData("screen_capture_denied", detail: note))
            return
        }
        let cfg = RTCConfiguration()
        cfg.sdpSemantics = .unifiedPlan
        if isWAN {
            let stuns = directStunURLs.isEmpty ? [
                "stun:stun.hitv.com:3478",
                "stun:stun.miwifi.com:3478",
                "stun:stun.chat.bilibili.com:3478"
            ] : directStunURLs
            var servers: [RTCIceServer] = [
                RTCIceServer(urlStrings: stuns)
            ]
            for entry in extraTurnServers {
                if let urls = entry["urls"] as? [String], !urls.isEmpty {
                    let usr = entry["username"] as? String
                    let pwd = entry["credential"] as? String
                    servers.append(RTCIceServer(urlStrings: urls, username: usr, credential: pwd))
                }
            }
            cfg.iceServers = servers
            cfg.tcpCandidatePolicy = .enabled
        } else {
            cfg.iceServers = []
            cfg.tcpCandidatePolicy = .disabled
        }
        cfg.bundlePolicy = .maxBundle
        cfg.continualGatheringPolicy = isWAN ? .gatherContinually : .gatherOnce
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let peer = factory.peerConnection(with: cfg, constraints: constraints, delegate: self) else {
            reply(422, jsonErrorData("negotiate"))
            return
        }
        self.pc = peer
        self.activeQuality = offer.Quality
        self.allowInput = allowInput
        self.inputActive = false
        self.activePeer = peerLabel
        self.activePeerPub = offer.DevicePub.lowercased()
        self.activeSessionID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        self.handshakeStartedAt = CACurrentMediaTime()
        self.hostIceCandidates.removeAll()
        self.pendingPrivacy = !self.headlessTestMode && (offer.Privacy ?? true)

        let videoSource = factory.videoSource(forScreenCast: true)
        let videoTrack = factory.videoTrack(with: videoSource, trackId: "screen")

        let cap = MacCapture(videoSource: videoSource, quality: offer.Quality, captureAudio: allowAudio && !headlessTestMode)
        if offer.HideCursor == true {
            cap.setShowCursor(false)
        }
        cap.excludedWindowNumbers = { [weak self] in
            self?.displayManager.curtainWindowNumbers ?? []
        }
        cap.onAudioPCM = { [weak self] data in
            guard let self, let adc = self.audioDC, adc.readyState == .open, adc.bufferedAmount < 32768 else { return }
            adc.sendData(RTCDataBuffer(data: data, isBinary: true))
        }
        cap.onInfo = { [weak self] info in
            DispatchQueue.main.async { self?.sendControl(["type": "media", "message": info]) }
        }
        cap.onError = { [weak self, weak cap] err in
            DispatchQueue.main.async {
                guard let self, let cap, self.capture === cap else { return }
                self.sendControl(["type": "error", "message": err])
                self.stopActiveSession(err)
            }
        }
        self.capture = cap

        let patchedOfferSDP = Self.upgradeH264LevelInSDP(offer.SDP)
        peer.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: patchedOfferSDP)) { [weak self] err in
            DispatchQueue.main.async {
                guard let self, self.pc === peer else { return }
                if let err {
                    reply(422, self.jsonErrorData("negotiate", detail: "setRemoteDescription: \(err.localizedDescription)"))
                    self.stopActiveSession("协商失败：\(err.localizedDescription)")
                    return
                }
                if let videoTransceiver = peer.transceivers.first(where: { $0.mediaType == .video }) {
                    videoTransceiver.setDirection(.sendOnly, error: nil)
                    videoTransceiver.sender.streamIds = ["framedesk"]
                    videoTransceiver.sender.track = videoTrack
                    self.videoSender = videoTransceiver.sender
                } else {
                    let sender = peer.add(videoTrack, streamIds: ["framedesk"])
                    self.videoSender = sender
                }
                if allowAudio && !self.headlessTestMode {
                    let adcCfg = RTCDataChannelConfiguration()
                    adcCfg.isOrdered = false
                    adcCfg.maxRetransmits = 0
                    self.audioDC = peer.dataChannel(forLabel: "framedesk.audio.v1", configuration: adcCfg)
                }

                peer.answer(for: constraints) { [weak self] answerSDP, err in
                    DispatchQueue.main.async {
                        guard let self, self.pc === peer else { return }
                        guard let answerSDP, err == nil else {
                            let msg = err?.localizedDescription ?? "无法生成应答"
                            reply(422, self.jsonErrorData("negotiate", detail: msg))
                            self.stopActiveSession("无法生成应答：\(msg)")
                            return
                        }
                        peer.setLocalDescription(answerSDP) { [weak self] err in
                            DispatchQueue.main.async {
                                guard let self, self.pc === peer else { return }
                                if let err {
                                    reply(422, self.jsonErrorData("negotiate", detail: err.localizedDescription))
                                    self.stopActiveSession("本地媒体配置失败：\(err.localizedDescription)")
                                    return
                                }
                                let maxBps = max(offer.Quality.Kbps, 10000) * 1000
                                peer.setBweMinBitrateBps(
                                    NSNumber(value: isWAN ? 1_000_000 : 2_000_000),
                                    currentBitrateBps: NSNumber(value: isWAN ? 6_000_000 : 12_000_000),
                                    maxBitrateBps: NSNumber(value: maxBps)
                                )
                                if let sender = self.videoSender {
                                    self.applyVideoEncoding(sender: sender, quality: offer.Quality)
                                }
                                var adapt = MacDisplayAdaptResult(width: offer.Quality.Width, height: offer.Quality.Height, exactAspect: true, privacyActive: self.pendingPrivacy, privacyNote: "")
                                if !self.headlessTestMode {
                                    // Adapt display geometry now, but defer privacy black curtain until ICE connects
                                    // so a failed WAN handshake NEVER leaves the Mac stuck on a black screen!
                                    adapt = self.displayManager.prepare(
                                        targetWidth: offer.ScreenWidth ?? offer.Quality.Width,
                                        targetHeight: offer.ScreenHeight ?? offer.Quality.Height,
                                        privacy: isWAN ? false : self.pendingPrivacy
                                    )
                                    if isWAN && self.pendingPrivacy {
                                        adapt = MacDisplayAdaptResult(width: adapt.width, height: adapt.height, exactAspect: adapt.exactAspect, privacyActive: true, privacyNote: "已待命（连上即自动息屏）")
                                    }
                                    // Pre-start ScreenCaptureKit IMMEDIATELY in parallel with ICE gathering
                                    // so Frame #1 is already buffered when DTLS opens (-450ms faster first frame!)
                                    self.capture?.start()
                                }
                                self.waitICEAndReply(peer: peer, reply: reply, allowInput: allowInput, allowAudio: allowAudio, mutualGranted: mutualGranted, adapt: adapt, isWAN: isWAN, attempts: isWAN ? 75 : 34, maxAttempts: isWAN ? 75 : 34)
                            }
                        }
                    }
                }
            }
        }
    }

    private func waitICEAndReply(peer: RTCPeerConnection, reply: @escaping (Int, Data) -> Void,
                                 allowInput: Bool, allowAudio: Bool, mutualGranted: Bool,
                                 adapt: MacDisplayAdaptResult, isWAN: Bool = false, attempts: Int = 34, maxAttempts: Int = 34) {
        guard self.pc === peer else { return }
        let curSDP = peer.localDescription?.sdp ?? ""
        let elapsedTicks = maxAttempts - attempts
        let hasSrflx = curSDP.contains("typ srflx")
        let hasRelay = curSDP.contains("typ relay")
        // A single usable path is enough. Continue gathering slow STUN/TURN via /ice.
        let wanReadyEarly = isWAN && elapsedTicks >= 8 && (hasSrflx || hasRelay ||
            (elapsedTicks >= 18 && curSDP.contains("a=candidate:")))
        if peer.iceGatheringState == .complete || wanReadyEarly || attempts <= 0 {
            guard let rawSDP = peer.localDescription?.sdp else {
                reply(422, jsonErrorData("negotiate"))
                stopActiveSession("收集网络地址超时")
                return
            }
            var finalSDP = rawSDP
            if isWAN {
                let localRTCTCP = DirectNetwork.extractLocalPassiveTCPPort(fromSDP: rawSDP, localIP: self.listeningIP)
                if let localRTCTCP {
                    self.tcpBridge.setTarget(ip: self.listeningIP, port: localRTCTCP)
                }
                let extTCP = (localRTCTCP != nil) ? (self.manualPublicTCPPort > 0 ? self.manualPublicTCPPort : self.mappedExternalTCPPort) : 0
                let (sanitized, injected) = DirectNetwork.sanitizeAndInjectTCP(
                    sdp: rawSDP,
                    publicIPv4: self.discoveredPublicIPv4,
                    externalTCPPort: extTCP
                )
                finalSDP = sanitized
                if let injected, !self.hostIceCandidates.contains(where: { ($0["candidate"] as? String) == injected }) {
                    self.hostIceCandidates.append([
                        "candidate": injected,
                        "sdpMid": "0",
                        "sdpMLineIndex": 0
                    ])
                }
            }
            let replyObj: [String: Any] = [
                "SDP": finalSDP,
                "SessionID": activeSessionID,
                "Input": allowInput,
                "Audio": allowAudio,
                "Trusted": mutualGranted,
                "DeviceID": store.deviceID,
                "DeviceName": store.deviceName,
                "DevicePub": store.publicKeyHex,
                "ExactAspect": adapt.exactAspect,
                "CoalescedDisplays": 1,
                "PrivacyActive": adapt.privacyActive,
                "PrivacyNote": adapt.privacyNote
            ]
            let data = (try? JSONSerialization.data(withJSONObject: replyObj)) ?? Data()
            reply(200, data)
            DispatchQueue.main.async {
                if !self.headlessTestMode {
                    self.activityToken = ProcessInfo.processInfo.beginActivity(
                        options: [.userInitiated, .latencyCritical, .idleSystemSleepDisabled, .idleDisplaySleepDisabled],
                        reason: "LuXian Mac controlled host resident session"
                    )
                }
                self.lastPing = CACurrentMediaTime()
                self.releasedForGap = false
                self.lastClipCount = NSPasteboard.general.changeCount
                self.lastClipText = ""
                self.lastClipCheck = self.lastPing
                self.leaseTimer?.invalidate()
                self.leaseTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
                    guard let self, self.pc != nil else { return }
                    let now = CACurrentMediaTime()
                    if self.dc == nil {
                        // Reclaim zombie WAN/LAN handshakes that never open DataChannel within 18s!
                        if self.handshakeStartedAt > 0 && (now - self.handshakeStartedAt) > 18.0 {
                            self.stopActiveSession("跨网通道握手超时，已自动恢复待机")
                            return
                        }
                    } else {
                        let gap = now - self.lastPing
                        if gap > 15.0 {
                            self.stopActiveSession("心跳超时，已释放键鼠并断开")
                            return
                        }
                        if gap > 1.5 && !self.releasedForGap {
                            self.injector.releaseAll()
                            self.releasedForGap = true
                        }
                    }
                    if !self.headlessTestMode && self.dc?.readyState == .open && now - self.lastClipCheck >= 0.35 {
                        self.lastClipCheck = now
                        let pb = NSPasteboard.general
                        if pb.changeCount != self.lastClipCount {
                            self.lastClipCount = pb.changeCount
                            if let str = pb.string(forType: .string), !str.isEmpty, str.utf8.count <= 6000, str != self.lastClipText {
                                self.lastClipText = str
                                self.sendControl(["type": "clipboard", "text": str])
                            }
                        }
                    }
                }
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            self?.waitICEAndReply(peer: peer, reply: reply, allowInput: allowInput, allowAudio: allowAudio, mutualGranted: mutualGranted, adapt: adapt, isWAN: isWAN, attempts: attempts - 1, maxAttempts: maxAttempts)
        }
    }

    // Accessibility calls may block on another app. Keep one bounded lookup
    // off the control and capture queues. Never fetch the field's contents.
    private static func warmElectronAccessibility() {
        guard AXIsProcessTrusted() else { return }
        DispatchQueue.global(qos: .utility).async {
            let myPid = ProcessInfo.processInfo.processIdentifier
            for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular && app.processIdentifier != myPid {
                let appEl = AXUIElementCreateApplication(app.processIdentifier)
                AXUIElementSetMessagingTimeout(appEl, 0.05)
                _ = AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            }
        }
    }

    private var checkingEditor = false
    private var pendingEditorProbe: (point: CGPoint, seq: Int, channel: RTCDataChannel)?
    private func probeEditor(_ msg: [String: Any], channel: RTCDataChannel) {
        guard let seq = msg["imeProbe"] as? Int, seq > 0,
              msg["button"] as? Int == 0, msg["down"] as? Bool == false,
              let x = msg["x"] as? Double, let y = msg["y"] as? Double,
              (0...1).contains(x), (0...1).contains(y) else { return }
        let bounds = CGDisplayBounds(CGMainDisplayID())
        let point = CGPoint(x: bounds.minX + x * bounds.width, y: bounds.minY + y * bounds.height)
        if checkingEditor {
            // Never drop Tap #2 of a fast double-tap while Tap #1 is still probing Electron/AX!
            pendingEditorProbe = (point, seq, channel)
            return
        }
        runEditorProbe(point: point, seq: seq, channel: channel)
    }

    private func runEditorProbe(point: CGPoint, seq: Int, channel: RTCDataChannel) {
        checkingEditor = true
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.045) { [weak self] in
            var res = Self.editableProbeAtPoint(point)
            if !res.editable && res.wokeElectron {
                // Newly launched Electron/Chromium app just enabled AXManualAccessibility; give renderer ~115ms to populate AX tree.
                Thread.sleep(forTimeInterval: 0.115)
                res = Self.editableProbeAtPoint(point)
            }
            let editable = res.editable
            DispatchQueue.main.async {
                guard let self else { return }
                if self.dc === channel, self.inputActive {
                    self.sendControl(["type":"imeTarget", "seq":seq, "editable":editable])
                }
                if let next = self.pendingEditorProbe, self.dc === next.channel, self.inputActive {
                    self.pendingEditorProbe = nil
                    self.runEditorProbe(point: next.point, seq: next.seq, channel: next.channel)
                } else {
                    self.pendingEditorProbe = nil
                    self.checkingEditor = false
                }
            }
        }
    }

    static func editableAtPoint(_ point: CGPoint) -> Bool {
        editableProbeAtPoint(point).editable
    }

    private static func editableProbeAtPoint(_ point: CGPoint) -> (editable: Bool, wokeElectron: Bool) {
        guard AXIsProcessTrusted() else { return (false, false) }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.10)
        func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, name as CFString, &value) != .success { return nil }
            return value
        }
        func isNonTextControl(_ element: AXUIElement) -> Bool {
            guard let role = attribute(element, "AXRole") as? String else { return false }
            return ["AXButton", "AXPopUpButton", "AXCheckBox", "AXRadioButton", "AXMenuItem",
                    "AXMenuButton", "AXTab", "AXToolbar", "AXScrollBar", "AXLink", "AXSlider"].contains(role)
        }
        func editor(_ element: AXUIElement) -> Bool {
            guard attribute(element, "AXEnabled") as? Bool != false,
                  let role = attribute(element, "AXRole") as? String else { return false }
            let editable = attribute(element, "AXEditable") as? Bool
            if editable == false { return false }
            if editable == true { return true }
            var writable = DarwinBoolean(false)
            let known = AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &writable) == .success
            if ["AXTextArea", "AXTextField", "AXComboBox", "AXSearchField"].contains(role) {
                return !known || writable.boolValue || attribute(element, "AXSubrole") as? String == "AXSecureTextField"
            }
            return false
        }

        var wokeElectron = false
        func ensureAppManualAX(_ pid: pid_t) -> AXUIElement? {
            guard pid > 0 && pid != ProcessInfo.processInfo.processIdentifier else { return nil }
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 0.08)
            let wasManual = (attribute(appEl, "AXManualAccessibility") as? Bool) == true
            if !wasManual {
                if AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success {
                    if (attribute(appEl, "AXManualAccessibility") as? Bool) != true {
                        // Electron accepts AXManualAccessibility=true even while reading back false initially
                        wokeElectron = true
                    }
                }
            }
            return appEl
        }

        var candidateApps: [AXUIElement] = []
        var seenPids = Set<pid_t>()
        if let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier, seenPids.insert(frontPid).inserted,
           let frontApp = ensureAppManualAX(frontPid) {
            candidateApps.append(frontApp)
        }

        var blockedByControl = false
        var hit: AXUIElement?
        if AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success, let hit {
            var hitPid: pid_t = 0
            if AXUIElementGetPid(hit, &hitPid) == .success, hitPid > 0, seenPids.insert(hitPid).inserted,
               let hitApp = ensureAppManualAX(hitPid) {
                candidateApps.insert(hitApp, at: 0)
            }
            // Walk hit element and up to 10 ancestors (handles rich-text / Electron contenteditable inner spans & wrappers)
            var cur: AXUIElement? = hit
            for _ in 0..<10 {
                guard let el = cur else { break }
                if editor(el) { return (true, false) }
                if isNonTextControl(el) {
                    blockedByControl = true
                    break
                }
                if let parent = attribute(el, kAXParentAttribute as String), CFGetTypeID(parent) == AXUIElementGetTypeID() {
                    cur = (parent as! AXUIElement)
                } else {
                    break
                }
            }
        }

        if blockedByControl { return (false, false) }

        // Check focused UI element on target app(s) & systemWide (handles Electron / Antigravity / WeChat padded input cards
        // where clicking inside the card focuses the inner AXTextArea even when hit-test landed on an outer wrapper div!)
        var focusedCandidates: [AXUIElement] = []
        for appEl in candidateApps {
            if let f = attribute(appEl, kAXFocusedUIElementAttribute as String), CFGetTypeID(f) == AXUIElementGetTypeID() {
                focusedCandidates.append(f as! AXUIElement)
            }
        }
        if let fSys = attribute(system, "AXFocusedUIElement"), CFGetTypeID(fSys) == AXUIElementGetTypeID() {
            focusedCandidates.append(fSys as! AXUIElement)
        }

        for startFocused in focusedCandidates {
            var cur: AXUIElement? = startFocused
            for _ in 0..<5 {
                guard let fEl = cur else { break }
                if editor(fEl),
                   let origin = attribute(fEl, "AXPosition"),
                   let size = attribute(fEl, "AXSize"),
                   CFGetTypeID(origin) == AXValueGetTypeID(),
                   CFGetTypeID(size) == AXValueGetTypeID() {
                    var p = CGPoint.zero, sz = CGSize.zero
                    if AXValueGetValue(origin as! AXValue, .cgPoint, &p),
                       AXValueGetValue(size as! AXValue, .cgSize, &sz),
                       CGRect(origin: p, size: sz).insetBy(dx: -24, dy: -32).contains(point) {
                        return (true, false)
                    }
                }
                if let parent = attribute(fEl, kAXParentAttribute as String), CFGetTypeID(parent) == AXUIElementGetTypeID() {
                    cur = (parent as! AXUIElement)
                } else {
                    break
                }
            }
        }
        return (false, wokeElectron && focusedCandidates.isEmpty)
    }

    private func sendControl(_ obj: [String: Any]) {
        guard let dc, dc.readyState == .open,
              let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        dc.sendData(RTCDataBuffer(data: data, isBinary: false))
    }
}

extension MacHost: RTCPeerConnectionDelegate, RTCDataChannelDelegate {
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pc === peerConnection else { return }
            // Never leak Clash Fake-IP TUN (198.18.0.0/15) or link-local candidates!
            if DirectNetwork.isBogusTUNCandidate(candidate.sdp) { return }
            if let localRTCTCP = DirectNetwork.extractLocalPassiveTCPPort(fromSDP: "a=\(candidate.sdp)", localIP: self.listeningIP) {
                self.tcpBridge.setTarget(ip: self.listeningIP, port: localRTCTCP)
                let extTCP = self.manualPublicTCPPort > 0 ? self.manualPublicTCPPort : self.mappedExternalTCPPort
                if extTCP > 0 && DirectNetwork.isPublicRoutableIPv4(self.discoveredPublicIPv4) {
                    let synth = "candidate:8888881 1 tcp 1518280447 \(self.discoveredPublicIPv4) \(extTCP) typ host tcptype passive generation 0"
                    if self.hostIceCandidates.count < 64 && !self.hostIceCandidates.contains(where: { ($0["candidate"] as? String) == synth }) {
                        self.hostIceCandidates.append([
                            "candidate": synth,
                            "sdpMid": candidate.sdpMid ?? "0",
                            "sdpMLineIndex": Int(candidate.sdpMLineIndex)
                        ])
                    }
                }
            }
            if self.hostIceCandidates.count < 64 {
                self.hostIceCandidates.append([
                    "candidate": candidate.sdp,
                    "sdpMid": candidate.sdpMid ?? "0",
                    "sdpMLineIndex": Int(candidate.sdpMLineIndex)
                ])
            }
        }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pc === peerConnection else { return }
            switch newState {
            case .connected, .completed:
                self.disconnectGraceWork?.cancel()
                self.disconnectGraceWork = nil
                if !self.headlessTestMode && self.pendingPrivacy && !self.displayManager.isPrivacyActive {
                    _ = self.displayManager.setPrivacy(true)
                    self.capture?.refreshExclusions()
                }
                self.capture?.pushLatestFrameNow()
            case .disconnected:
                if self.disconnectGraceWork == nil {
                    let work = DispatchWorkItem { [weak self] in
                        guard let self, self.pc === peerConnection else { return }
                        self.stopActiveSession("对端网络连接超时")
                    }
                    self.disconnectGraceWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)
                }
            case .failed, .closed:
                self.disconnectGraceWork?.cancel()
                self.disconnectGraceWork = nil
                self.stopActiveSession("对端已断开")
            default: break
            }
        }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        DispatchQueue.main.async {
            guard self.pc === peerConnection, dataChannel.label == "framedesk.v1" else { return }
            self.dc = dataChannel
            dataChannel.delegate = self
            self.lastPing = CACurrentMediaTime()
            if !self.headlessTestMode && self.pendingPrivacy && !self.displayManager.isPrivacyActive {
                _ = self.displayManager.setPrivacy(true)
                self.capture?.refreshExclusions()
            }
            self.capture?.pushLatestFrameNow()
        }
    }

    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        if dataChannel.readyState == .closing || dataChannel.readyState == .closed {
            DispatchQueue.main.async {
                guard self.dc === dataChannel else { return }
                self.stopActiveSession("对端已断开")
            }
        }
    }

    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard buffer.data.count <= 8192,
              let msg = try? JSONSerialization.jsonObject(with: buffer.data) as? [String: Any],
              let type = msg["type"] as? String else { return }
        touchInputs.submit(msg, from: ObjectIdentifier(dataChannel)) { msg in
            guard self.dc === dataChannel else { return }
            switch type {
            case "ping":
                self.lastPing = CACurrentMediaTime()
                self.releasedForGap = false
                if let seq = msg["seq"] { self.sendControl(["type": "pong", "seq": seq]) }
            case "keyframe":
                self.capture?.refreshExclusions()
                self.capture?.pushLatestFrameNow()
            case "activate":
                self.inputActive = self.allowInput
                self.capture?.setShowCursor(!self.inputActive)
                if self.inputActive { Self.warmElectronAccessibility() }
            case "pause":
                self.inputActive = false
                self.injector.releaseAll()
                self.capture?.setShowCursor(true)
            case "cursor":
                if let show = msg["show"] as? Bool {
                    self.capture?.setShowCursor(self.inputActive ? show : true)
                }
            case "quality":
                if let qDict = msg["quality"] as? [String: Any],
                   let data = try? JSONSerialization.data(withJSONObject: qDict),
                   let q = try? JSONDecoder().decode(Quality.self, from: data), q.valid {
                    // Never cancel user's mouse/keyboard control on quality change!
                    self.activeQuality = q
                    self.injector.releaseAll()
                    if let sender = self.videoSender {
                        self.applyVideoEncoding(sender: sender, quality: q)
                    }
                    self.capture?.updateQuality(q) { ok in
                        self.sendControl(["type": "quality", "message": ok ? "ok" : "restored"])
                    }
                }
            case "privacy":
                if let enabled = msg["enabled"] as? Bool {
                    let (active, note) = self.displayManager.setPrivacy(enabled)
                    self.capture?.refreshExclusions()
                    self.sendControl(["type": "privacy", "enabled": active, "message": note])
                }
            case "display":
                if !self.headlessTestMode, let w = msg["width"] as? Int, let h = msg["height"] as? Int, w >= 320, h >= 180 {
                    let adapt = self.displayManager.prepare(targetWidth: w, targetHeight: h, privacy: self.displayManager.isPrivacyActive)
                    self.capture?.refreshExclusions()
                    self.sendControl(["type": "display", "exactAspect": adapt.exactAspect, "width": adapt.width, "height": adapt.height])
                }
            case "clipboard":
                if self.allowInput, let clip = msg["text"] as? String, !clip.isEmpty, clip.utf8.count <= 6000, clip != self.lastClipText {
                    self.lastClipText = clip
                    if !self.headlessTestMode {
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(clip, forType: .string)
                        self.lastClipCount = pb.changeCount
                    }
                }
            case "desktop":
                if self.inputActive && !self.headlessTestMode {
                    self.injector.showDesktop()
                }
            case "bye":
                self.stopActiveSession("主控端已断开")
            default:
                if self.inputActive {
                    if self.headlessTestMode {
                        self.onTestInput?(msg)
                    } else {
                        self.injector.apply(msg)
                        if type == "button" { self.probeEditor(msg, channel: dataChannel) }
                    }
                }
            }
        }
    }
}
