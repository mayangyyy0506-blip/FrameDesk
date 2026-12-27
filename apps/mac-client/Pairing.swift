import Foundation
import CryptoKit
import Security

enum PairError: String, LocalizedError {
    case address = "请输入工作站显示的局域网 IPv4 地址"
    case code = "配对码应为 20 位或 64 位十六进制字符"
    case mismatch = "配对码与主机不符，请重新核对邀请"
    case identityMismatch = "设备身份验证失败，连接已拦截"
    case untrusted = "对方已取消对本机的信任，请重新输入控制码配对"
    case inviteClosed = "对方未开启配对控制码，请先在工作站点击“生成配对控制码”"
    case denied = "工作站未批准本次连接，或邀请已过期"
    case busy = "工作站当前已有活跃连接，请稍后重试"
    case negotiate = "工作站无法协商当前画面设置"
    case offline = "未能连接工作站，请检查同一局域网、防火墙或地址是否变更"
    case incompatible = "无法识别被控端的响应"
    var errorDescription: String? { rawValue }
}

struct EndpointAddress {
    let host: String
    let port: Int
    var endpoint: String { port == 47988 ? host : "\(host):\(port)" }

    init(_ raw: String) throws {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.components(separatedBy: ":")
        let fields = parts[0].components(separatedBy: ".")
        let numbers = fields.compactMap(UInt8.init)
        guard parts.count <= 2, numbers.count == 4,
              numbers.map({ String($0) }) == fields,
              let port = Int(parts.count == 2 ? parts[1] : "47988"),
              (1024...65535).contains(port) else { throw PairError.address }
        var allowed = numbers[0] == 10 || numbers[0] == 192 && numbers[1] == 168 ||
            numbers[0] == 172 && (16...31).contains(numbers[1])
        #if TESTING
        allowed = allowed || parts[0] == "127.0.0.1"
        #endif
        guard allowed else { throw PairError.address }
        self.host = parts[0]
        self.port = port
    }
}

struct Invitation {
    let host: String
    let port: Int
    let pin: String
    init(address: String, code: String) throws {
        let parts = address.components(separatedBy: "#")
        guard parts.count <= 2 else { throw PairError.address }
        let ep = try EndpointAddress(parts[0])
        let key = (parts.count == 2 ? parts[1] : code).filter { !$0.isWhitespace && $0 != "-" }.lowercased()
        guard [20, 64].contains(key.utf8.count), key.allSatisfy({ "0123456789abcdef".contains($0) }) else {
            throw PairError.code
        }
        self.host = ep.host
        self.port = ep.port
        self.pin = key
    }
    var endpoint: String { port == 47988 ? host : "\(host):\(port)" }
    var url: URL { URL(string: "https://\(host):\(port)/pair")! }
}

enum ConnectTarget {
    case invite(Invitation, requestTrust: Bool)
    case trusted(TrustedDevice, EndpointAddress)

    var host: String {
        switch self {
        case .invite(let i, _): return i.host
        case .trusted(_, let ep): return ep.host
        }
    }
    var port: Int {
        switch self {
        case .invite(let i, _): return i.port
        case .trusted(_, let ep): return ep.port
        }
    }
    var endpoint: String {
        switch self {
        case .invite(let i, _): return i.endpoint
        case .trusted(_, let ep): return ep.endpoint
        }
    }
    var displayName: String {
        switch self {
        case .invite(let i, _): return i.endpoint
        case .trusted(let d, _): return d.name
        }
    }
    var isTrusted: Bool {
        if case .trusted = self { return true }
        return false
    }
    var requestTrust: Bool {
        switch self {
        case .invite(_, let trust): return trust
        case .trusted: return true
        }
    }
    func url(_ path: String) -> URL { URL(string: "https://\(host):\(port)\(path)")! }
}

struct Quality: Codable, Equatable {
    var Width = 1920
    var Height = 1080
    var FPS = 60
    var Kbps = 20000
    var valid: Bool {
        (320...16384).contains(Width) && (180...16384).contains(Height)
            && Width * Height <= 67108864 && (1...240).contains(FPS) && (250...500000).contains(Kbps)
    }
    var summary: String { "\(Width) × \(Height)   ·   \(FPS) fps   ·   \(String(format:"%g", Double(Kbps)/1000)) Mbps" }
}

private struct ChallengeReply: Decodable {
    let Nonce: String
    let DeviceID: String
    let DeviceName: String
    let DevicePub: String
    let Sig: String
}

private struct ErrorReply: Decodable {
    let error: String
}

struct PairRequest: Encodable {
    let Version = 2
    let Mode: String
    let Nonce: String
    let SDP: String
    let Quality: Quality
    let Audio: Bool
    let DeviceName: String
    let DevicePub: String
    let Signature: String
    let Trust: Bool
    let ScreenWidth: Int
    let ScreenHeight: Int
    let Privacy: Bool
}

struct Answer: Decodable {
    let SDP: String
    let Input: Bool
    let Audio: Bool
    let Trusted: Bool
    let DeviceID: String
    let DeviceName: String
    let DevicePub: String
    let ExactAspect: Bool?
    let CoalescedDisplays: Int?
    let HasVirtualDisplay: Bool?
    let PrivacyActive: Bool?
    let PrivacyNote: String?
}

// Performs the two-step TLS 1.3 handshake:
// 1. POST /challenge -> binds actual TLS leaf cert SHA-256 to host's Ed25519 identity.
//    - In invite mode, the leaf cert must ALSO match the user-entered pairing PIN.
//    - In trusted mode, the host's Ed25519 key must match the saved trusted device.
// 2. POST /pair -> sends client's Ed25519 signature over nonce, cert hash, and SDP DTLS fingerprint.
final class Pairing: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let target: ConnectTarget
    private let store: TrustStore
    private var session: URLSession?
    private var onFinish: ((Result<Answer, PairError>) -> Void)?
    private var sdp = ""
    private var sdpFingerprint = ""
    private var quality = Quality()
    private var audio = true
    private var screenWidth = 0
    private var screenHeight = 0
    private var privacy = true

    private var step = 0 // 1 = challenge, 2 = pair
    private var certHash = ""
    private var response = Data()
    private var attempt = 0
    private var retryWork: DispatchWorkItem?
    private var cancelled = false

    init(target: ConnectTarget, store: TrustStore) {
        self.target = target
        self.store = store
    }

    func connect(sdp: String, sdpFingerprint: String, quality: Quality, audio: Bool,
                 screenWidth: Int = 0, screenHeight: Int = 0, privacy: Bool = true,
                 completion: @escaping (Result<Answer, PairError>) -> Void) {
        self.sdp = sdp
        self.sdpFingerprint = sdpFingerprint
        self.quality = quality
        self.audio = audio
        self.screenWidth = screenWidth
        self.screenHeight = screenHeight
        self.privacy = privacy
        self.onFinish = completion
        self.attempt = 0
        self.cancelled = false
        startAttempt()
    }

    private func startAttempt() {
        guard !cancelled else { return }
        session?.invalidateAndCancel()
        certHash = ""
        let config = URLSessionConfiguration.ephemeral
        config.tlsMinimumSupportedProtocolVersion = .TLSv13
        config.timeoutIntervalForRequest = 58
        config.timeoutIntervalForResource = 62
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.connectionProxyDictionary = [:]
        let s = URLSession(configuration: config, delegate: self, delegateQueue: .main)
        self.session = s
        sendChallenge()
    }

    private func sendChallenge() {
        guard let session else { return }
        step = 1
        response = Data()
        var req = URLRequest(url: target.url("/challenge"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("close", forHTTPHeaderField: "Connection")
        req.httpBody = Data("{}".utf8)
        session.dataTask(with: req).resume()
    }

    private func sendPair(nonce: String) {
        guard let session else { return }
        step = 2
        response = Data()
        let sig = store.signClientPair(nonce: nonce, certHash: certHash, sdpFingerprint: sdpFingerprint)
        let payload = PairRequest(
            Mode: target.isTrusted ? "trusted" : "invite",
            Nonce: nonce,
            SDP: sdp,
            Quality: quality,
            Audio: audio,
            DeviceName: store.deviceName,
            DevicePub: store.publicKeyHex,
            Signature: sig,
            Trust: target.requestTrust,
            ScreenWidth: screenWidth,
            ScreenHeight: screenHeight,
            Privacy: privacy
        )
        var req = URLRequest(url: target.url("/pair"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("close", forHTTPHeaderField: "Connection")
        req.httpBody = try? JSONEncoder().encode(payload)
        session.dataTask(with: req).resume()
    }

    func cancel() {
        cancelled = true
        retryWork?.cancel()
        retryWork = nil
        onFinish = nil
        session?.invalidateAndCancel()
        session = nil
    }

    private func finish(_ result: Result<Answer, PairError>) {
        if case .failure(let err) = result, !cancelled, (err == .offline || err == .busy), attempt < 2 {
            attempt += 1
            let delay = Double(attempt) * 0.35
            session?.invalidateAndCancel()
            session = nil
            let work = DispatchWorkItem { [weak self] in
                self?.startAttempt()
            }
            retryWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            return
        }
        let callback = onFinish
        cancel()
        callback?(result)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.host == target.host, space.port == target.port,
              space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = space.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            finish(.failure(target.isTrusted ? .identityMismatch : .mismatch))
            return
        }
        let hash = SHA256.hash(data: SecCertificateCopyData(leaf) as Data).map { String(format: "%02x", $0) }.joined()
        if case .invite(let inv, _) = target {
            guard hash.hasPrefix(inv.pin) else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                finish(.failure(.mismatch))
                return
            }
        }
        if !certHash.isEmpty && certHash != hash {
            completionHandler(.cancelAuthenticationChallenge, nil)
            finish(.failure(.identityMismatch))
            return
        }
        certHash = hash
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard response.count + data.count <= 98304 else { finish(.failure(.incompatible)); return }
        response.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !certHash.isEmpty, error == nil, let http = task.response as? HTTPURLResponse else {
            finish(.failure(.offline))
            return
        }
        if step == 1 {
            guard http.statusCode == 200,
                  let reply = try? JSONDecoder().decode(ChallengeReply.self, from: response),
                  reply.Nonce.count == 64 else {
                finish(.failure(.incompatible))
                return
            }
            if case .trusted(let dev, _) = target {
                guard reply.DevicePub.lowercased() == dev.pubKey.lowercased() else {
                    finish(.failure(.identityMismatch))
                    return
                }
            }
            guard TrustStore.verifyHostChallenge(pubHex: reply.DevicePub, nonce: reply.Nonce, certHash: certHash, sigHex: reply.Sig) else {
                finish(.failure(.identityMismatch))
                return
            }
            sendPair(nonce: reply.Nonce)
            return
        }

        switch http.statusCode {
        case 200:
            guard let answer = try? JSONDecoder().decode(Answer.self, from: response) else {
                finish(.failure(.incompatible))
                return
            }
            finish(.success(answer))
        case 403:
            if let err = try? JSONDecoder().decode(ErrorReply.self, from: response) {
                switch err.error {
                case "untrusted": finish(.failure(.untrusted)); return
                case "invite_closed": finish(.failure(.inviteClosed)); return
                default: break
                }
            }
            finish(.failure(.denied))
        case 409: finish(.failure(.busy))
        case 422: finish(.failure(.negotiate))
        default: finish(.failure(.incompatible))
        }
    }
}
