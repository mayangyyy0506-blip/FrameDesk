import Foundation
import Network
import WebRTC
import CryptoKit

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

    private let factory = RTCPeerConnectionFactory(
        encoderFactory: RTCVideoEncoderFactoryH264(),
        decoderFactory: RTCVideoDecoderFactoryH264()
    )
    private var pc: RTCPeerConnection?
    private var videoSender: RTCRtpSender?
    private var activeQuality = Quality()
    private var dc: RTCDataChannel?
    private var audioDC: RTCDataChannel?
    private var capture: MacCapture?
    private var injector = MacInputInjector()
    private var allowInput = false
    private var inputActive = false
    private var activePeerPub = ""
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
        closeInvite()
        stopActiveSession("本机已停止监听")
        listener?.cancel()
        listener = nil
        DispatchQueue.main.async {
            self.listening = false
        }
    }

    func configureRelay(url: String, turnURL: String, turnUser: String, turnPass: String, enabled: Bool) {
        stopRelay()
        let clean = url.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.relayURL = (enabled && (clean.hasPrefix("https://") || clean.hasPrefix("http://"))) ? clean : ""
        self.turnURL = turnURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.turnUser = turnUser.trimmingCharacters(in: .whitespacesAndNewlines)
        self.turnPass = turnPass.trimmingCharacters(in: .whitespacesAndNewlines)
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

    private func startRelayLoop() {
        let base = self.relayURL
        let room = self.relayRoomID
        guard !base.isEmpty else { return }
        DispatchQueue.main.async { self.relayStatus = "正在连接外网穿透中继…" }
        relayTask = Task.detached(priority: .utility) { [weak self] in
            // Upload mobile HTML once so 5G phone can load it over Cloudflare trusted HTTPS
            if let html = self?.loadMobileAsset("index.html"),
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
                        self.netQueue.async {
                            self.handleProtocolPOST(path: path, body: bodyData, remoteIP: "外网 5G/WAN", isWAN: true, reply: replyFn)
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
        DispatchQueue.main.async {
            // Restore Mac display & remove black privacy curtain FIRST (<10ms instant wake!)
            self.displayManager.restore()
            self.injector.releaseAll()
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
            if let pending = self.pendingApproval {
                self.pendingApproval = nil
                pending.resolve(false, false, false, false)
            }
            if self.listening {
                self.statusNote = reason
            }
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
               let pub = (obj["DevicePub"] as? String)?.lowercased(), !pub.isEmpty {
                DispatchQueue.main.async {
                    if !self.activePeerPub.isEmpty && self.activePeerPub == pub {
                        self.stopActiveSession("对端已退出远程")
                    }
                }
            }
            reply(200, Data("{\"ok\":true}".utf8))
            return
        }
        if path == "/challenge" {
            let nonce = issueNonce()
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
            if !turnURL.isEmpty {
                resp["TurnURL"] = turnURL
                if !turnUser.isEmpty { resp["TurnUser"] = turnUser }
                if !turnPass.isEmpty { resp["TurnPass"] = turnPass }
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
        DispatchQueue.main.async {
            guard self.allowIncoming else {
                reply(403, self.jsonErrorData("disabled"))
                return
            }
            if self.isBusy || self.externalBusy?() == true {
                reply(409, self.jsonErrorData("busy"))
                return
            }
            let peerName = offer.DeviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? ip : offer.DeviceName
            if let trusted = self.store.device(pubKey: offer.DevicePub) {
                self.store.touch(pubKey: offer.DevicePub, name: peerName, endpoint: isWAN ? trusted.endpoint : ip)
                self.negotiateWebRTC(reply: reply, offer: offer, peerLabel: "已信任 · \(peerName)", allowInput: true, allowAudio: offer.Audio, mutualGranted: trusted.mutual, isWAN: isWAN)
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
                self.negotiateWebRTC(reply: reply, offer: offer, peerLabel: peerName, allowInput: allowIn, allowAudio: allowAu && offer.Audio, mutualGranted: mutual, isWAN: isWAN)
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
                                 allowInput: Bool, allowAudio: Bool, mutualGranted: Bool, isWAN: Bool) {
        let cfg = RTCConfiguration()
        cfg.sdpSemantics = .unifiedPlan
        if isWAN {
            var servers: [RTCIceServer] = [
                RTCIceServer(urlStrings: [
                    "stun:stun.miwifi.com:3478",
                    "stun:stun.chat.bilibili.com:3478",
                    "stun:stun.hitv.com:3478",
                    "stun:stun.syncthing.net:3478"
                ])
            ]
            if !turnURL.isEmpty {
                servers.append(RTCIceServer(urlStrings: [turnURL], username: turnUser.isEmpty ? nil : turnUser, credential: turnPass.isEmpty ? nil : turnPass))
            }
            cfg.iceServers = servers
            cfg.tcpCandidatePolicy = .enabled
        } else {
            cfg.iceServers = []
            cfg.tcpCandidatePolicy = .disabled
        }
        cfg.bundlePolicy = .maxBundle
        cfg.continualGatheringPolicy = .gatherOnce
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

        let videoSource = factory.videoSource(forScreenCast: true)
        let videoTrack = factory.videoTrack(with: videoSource, trackId: "screen")

        let cap = MacCapture(videoSource: videoSource, quality: offer.Quality, captureAudio: allowAudio && !headlessTestMode)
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
        cap.onError = { [weak self] err in
            DispatchQueue.main.async {
                self?.sendControl(["type": "error", "message": err])
                self?.stopActiveSession(err)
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
                                var adapt = MacDisplayAdaptResult(width: offer.Quality.Width, height: offer.Quality.Height, exactAspect: true, privacyActive: false, privacyNote: "")
                                if !self.headlessTestMode {
                                    let wantPrivacy = offer.Privacy ?? true
                                    adapt = self.displayManager.prepare(
                                        targetWidth: offer.ScreenWidth ?? offer.Quality.Width,
                                        targetHeight: offer.ScreenHeight ?? offer.Quality.Height,
                                        privacy: wantPrivacy
                                    )
                                }
                                self.waitICEAndReply(peer: peer, reply: reply, allowInput: allowInput, allowAudio: allowAudio, mutualGranted: mutualGranted, adapt: adapt, isWAN: isWAN, attempts: isWAN ? 45 : 30)
                            }
                        }
                    }
                }
            }
        }
    }

    private func waitICEAndReply(peer: RTCPeerConnection, reply: @escaping (Int, Data) -> Void,
                                 allowInput: Bool, allowAudio: Bool, mutualGranted: Bool,
                                 adapt: MacDisplayAdaptResult, isWAN: Bool = false, attempts: Int = 30) {
        guard self.pc === peer else { return }
        let curSDP = peer.localDescription?.sdp ?? ""
        let wanReadyEarly = isWAN && attempts <= 30 && (curSDP.contains("typ srflx") || curSDP.contains("typ relay"))
        if peer.iceGatheringState == .complete || wanReadyEarly || attempts <= 0 {
            guard let sdp = peer.localDescription?.sdp else {
                reply(422, jsonErrorData("negotiate"))
                stopActiveSession("收集局域网地址超时")
                return
            }
            let replyObj: [String: Any] = [
                "SDP": sdp,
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
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                        guard let self, self.pc != nil else { return }
                        self.capture?.start()
                    }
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
                    if self.dc != nil {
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
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.waitICEAndReply(peer: peer, reply: reply, allowInput: allowInput, allowAudio: allowAudio, mutualGranted: mutualGranted, adapt: adapt, isWAN: isWAN, attempts: attempts - 1)
        }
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
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pc != nil else { return }
            switch newState {
            case .connected, .completed:
                self.disconnectGraceWork?.cancel()
                self.disconnectGraceWork = nil
                self.capture?.pushLatestFrameNow()
            case .disconnected:
                if self.disconnectGraceWork == nil {
                    let work = DispatchWorkItem { [weak self] in
                        self?.stopActiveSession("对端网络连接超时")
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
            guard dataChannel.label == "framedesk.v1" else { return }
            self.dc = dataChannel
            dataChannel.delegate = self
            self.lastPing = CACurrentMediaTime()
            self.capture?.pushLatestFrameNow()
        }
    }

    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        if dataChannel.readyState == .closing || dataChannel.readyState == .closed {
            stopActiveSession("对端已断开")
        }
    }

    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard buffer.data.count <= 8192,
              let msg = try? JSONSerialization.jsonObject(with: buffer.data) as? [String: Any],
              let type = msg["type"] as? String else { return }
        DispatchQueue.main.async {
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
            case "bye":
                self.stopActiveSession("主控端已断开")
            default:
                if self.inputActive {
                    if self.headlessTestMode {
                        self.onTestInput?(msg)
                    } else {
                        self.injector.apply(msg)
                    }
                }
            }
        }
    }
}
