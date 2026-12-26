import Foundation
import CryptoKit
import Security

enum PairError: String, LocalizedError {
    case address = "请输入 Windows 端显示的局域网 IPv4 地址"
    case code = "配对码应为 20 位或 64 位十六进制字符"
    case mismatch = "配对码与主机不符，请重新核对邀请"
    case denied = "工作站未批准本次连接，或邀请已过期"
    case busy = "这个邀请已被使用，请重新生成"
    case negotiate = "工作站无法协商当前画面设置"
    case offline = "未能连接工作站，请检查同一局域网、防火墙及邀请有效期"
    case incompatible = "无法识别被控端的响应"
    var errorDescription: String? { rawValue }
}

struct Invitation {
    let host: String
    let port: Int
    let pin: String
    init(address: String, code: String) throws {
        let parts = address.components(separatedBy: "#")
        let endpoint = parts[0].trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: ":")
        let fields = endpoint[0].components(separatedBy: ".")
        let numbers = fields.compactMap(UInt8.init)
        guard parts.count <= 2, endpoint.count <= 2, numbers.count == 4,
              numbers.map({ String($0) }) == fields,
              let port = Int(endpoint.count == 2 ? endpoint[1] : "47988"),
              (1024...65535).contains(port) else { throw PairError.address }
        var allowed = numbers[0] == 10 || numbers[0] == 192 && numbers[1] == 168 ||
            numbers[0] == 172 && (16...31).contains(numbers[1])
        #if TESTING
        allowed = allowed || endpoint[0] == "127.0.0.1"
        #endif
        guard allowed else { throw PairError.address }
        let key = (parts.count == 2 ? parts[1] : code).filter { !$0.isWhitespace && $0 != "-" }.lowercased()
        guard [20,64].contains(key.utf8.count), key.allSatisfy({ "0123456789abcdef".contains($0) }) else {
            throw PairError.code
        }
        self.host = endpoint[0]
        self.port = port
        self.pin = key
    }
    var endpoint: String { port == 47988 ? host : "\(host):\(port)" }
    var url: URL { URL(string: "https://\(host):\(port)/pair")! }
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

struct Request: Encodable {
    let Version = 1
    let SDP: String
    let Quality: Quality
    let Audio: Bool
}

struct Answer: Decodable {
    let SDP: String
    let Input: Bool
    let Audio: Bool
}

// Ephemeral TLS server identity, independently verified against the invitation.
// Do not persist trust exceptions, cookies, addresses or session descriptions.
final class Pairing: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let invite: Invitation
    private var session: URLSession?
    private var onFinish: ((Result<Answer,PairError>)->Void)?
    private var verified = false
    private var response = Data()
    init(_ invite: Invitation) { self.invite = invite }
    func post(_ request: Request, completion: @escaping (Result<Answer,PairError>)->Void) {
        onFinish = completion
        let config = URLSessionConfiguration.ephemeral
        config.tlsMinimumSupportedProtocolVersion = .TLSv13
        config.timeoutIntervalForRequest = 58
        config.timeoutIntervalForResource = 62
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.connectionProxyDictionary = [:]
        let s = URLSession(configuration: config, delegate: self, delegateQueue: .main)
        session = s
        var req = URLRequest(url: invite.url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONEncoder().encode(request)
        s.dataTask(with: req).resume()
    }
    func cancel() {
        onFinish = nil
        session?.invalidateAndCancel()
        session = nil
    }
    private func finish(_ result: Result<Answer,PairError>) {
        let callback = onFinish
        cancel()
        callback?(result)
    }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition,URLCredential?)->Void) {
        let space = challenge.protectionSpace
        guard space.host == invite.host, space.port == invite.port,
              space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = space.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            completionHandler(.cancelAuthenticationChallenge,nil)
            finish(.failure(.mismatch))
            return
        }
        let hash = SHA256.hash(data: SecCertificateCopyData(leaf) as Data).map{ String(format:"%02x",$0) }.joined()
        guard hash.hasPrefix(invite.pin) else {
            completionHandler(.cancelAuthenticationChallenge,nil)
            finish(.failure(.mismatch))
            return
        }
        verified = true
        completionHandler(.useCredential,URLCredential(trust: trust))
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
        guard verified, error == nil, let http = task.response as? HTTPURLResponse else { finish(.failure(.offline)); return }
        switch http.statusCode {
        case 200:
            guard let answer = try? JSONDecoder().decode(Answer.self,from: response) else {
                finish(.failure(.incompatible)); return
            }
            finish(.success(answer))
        case 403: finish(.failure(.denied))
        case 409: finish(.failure(.busy))
        case 422: finish(.failure(.negotiate))
        default: finish(.failure(.incompatible))
        }
    }
}
