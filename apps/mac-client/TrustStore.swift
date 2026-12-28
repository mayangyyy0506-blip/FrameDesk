import Foundation
import CryptoKit
import Security
import Network
import Darwin

struct TrustedDevice: Codable, Identifiable, Equatable {
    var id: String { pubKey }
    let pubKey: String
    var deviceID: String
    var name: String
    var endpoint: String
    var mutual: Bool
    var trustedAt: Date
    var lastConnected: Date
}

private struct TrustStateFile: Codable {
    var version: Int
    var deviceName: String
    var privateKeyHex: String
    var devices: [TrustedDevice]
}

// Persistent Ed25519 device identity and trusted peer directory stored under
// ~/Library/Application Support/FrameDesk/trust.json (0600, owner-only).
// Never trusts a peer by IP address alone; all verification uses Ed25519 keys.
final class TrustStore: ObservableObject {
    @Published private(set) var devices: [TrustedDevice] = []
    let deviceName: String
    let publicKeyHex: String
    let deviceID: String

    private let privateKey: Curve25519.Signing.PrivateKey
    private let fileURL: URL
    private var tlsKeychain: SecKeychain?
    private var tlsKeychainPath: String?
    var stateDirectory: URL { fileURL.deletingLastPathComponent() }

    deinit {
        tlsKeychain = nil
        if let p = tlsKeychainPath { try? FileManager.default.removeItem(atPath: p) }
    }

    init(directory: URL? = nil) {
        let dir: URL
        if let directory {
            dir = directory
        } else if let env = ProcessInfo.processInfo.environment["FRAMEDESK_STATE_DIR"], !env.isEmpty {
            dir = URL(fileURLWithPath: env, isDirectory: true)
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser
            dir = support.appendingPathComponent("LuXian", isDirectory: true)
            let legacy = support.appendingPathComponent("FrameDesk", isDirectory: true)
            let newTrust = dir.appendingPathComponent("trust.json")
            let oldTrust = legacy.appendingPathComponent("trust.json")
            if !FileManager.default.fileExists(atPath: newTrust.path),
               FileManager.default.fileExists(atPath: oldTrust.path) {
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try? FileManager.default.copyItem(at: oldTrust, to: newTrust)
                let oldP12 = legacy.appendingPathComponent("host-tls.p12")
                let newP12 = dir.appendingPathComponent("host-tls.p12")
                if FileManager.default.fileExists(atPath: oldP12.path) {
                    try? FileManager.default.copyItem(at: oldP12, to: newP12)
                }
            }
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        self.fileURL = dir.appendingPathComponent("trust.json")

        let defaultName = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackName = (defaultName?.isEmpty == false ? defaultName! : "Mac")

        if let data = try? Data(contentsOf: fileURL),
           let state = try? JSONDecoder.iso8601.decode(TrustStateFile.self, from: data),
           let rawPriv = Self.hexDecode(state.privateKeyHex),
           let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: rawPriv) {
            self.privateKey = key
            self.deviceName = state.deviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? fallbackName : state.deviceName
            self.publicKeyHex = Self.hexEncode(key.publicKey.rawRepresentation)
            self.deviceID = Self.fingerprint(self.publicKeyHex)
            self.devices = state.devices
                .filter { Self.hexDecode($0.pubKey)?.count == 32 }
                .sorted { $0.lastConnected > $1.lastConnected }
        } else {
            let key = Curve25519.Signing.PrivateKey()
            self.privateKey = key
            self.deviceName = fallbackName
            self.publicKeyHex = Self.hexEncode(key.publicKey.rawRepresentation)
            self.deviceID = Self.fingerprint(self.publicKeyHex)
            self.devices = []
            self.save()
        }
    }

    func device(pubKey: String) -> TrustedDevice? {
        let key = pubKey.lowercased()
        return devices.first { $0.pubKey == key }
    }

    func trust(pubKey: String, name: String, endpoint: String, mutual: Bool) {
        let key = pubKey.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.hexDecode(key)?.count == 32 else { return }
        let now = Date()
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = cleanName.isEmpty ? "Windows 工作站" : cleanName
        if let idx = devices.firstIndex(where: { $0.pubKey == key }) {
            devices[idx].name = label
            devices[idx].endpoint = endpoint
            devices[idx].mutual = devices[idx].mutual || mutual
            devices[idx].lastConnected = now
        } else {
            devices.insert(TrustedDevice(
                pubKey: key,
                deviceID: Self.fingerprint(key),
                name: label,
                endpoint: endpoint,
                mutual: mutual,
                trustedAt: now,
                lastConnected: now
            ), at: 0)
        }
        devices.sort { $0.lastConnected > $1.lastConnected }
        save()
    }

    func touch(pubKey: String, name: String, endpoint: String) {
        let key = pubKey.lowercased()
        guard let idx = devices.firstIndex(where: { $0.pubKey == key }) else { return }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanName.isEmpty { devices[idx].name = cleanName }
        if !endpoint.isEmpty { devices[idx].endpoint = endpoint }
        devices[idx].lastConnected = Date()
        devices.sort { $0.lastConnected > $1.lastConnected }
        save()
    }

    func updateEndpoint(pubKey: String, endpoint: String) {
        let key = pubKey.lowercased()
        guard let idx = devices.firstIndex(where: { $0.pubKey == key }) else { return }
        devices[idx].endpoint = endpoint
        save()
    }

    func revoke(pubKey: String) {
        let key = pubKey.lowercased()
        let before = devices.count
        devices.removeAll { $0.pubKey == key }
        if devices.count != before { save() }
    }

    func signHostChallenge(nonce: String, certHash: String) -> String {
        let payload = "framedesk-host-v2|\(nonce.lowercased())|\(certHash.lowercased())"
        guard let sig = try? privateKey.signature(for: Data(payload.utf8)) else { return "" }
        return Self.hexEncode(sig)
    }

    func signClientPair(nonce: String, certHash: String, sdpFingerprint: String) -> String {
        let payload = "framedesk-client-v2|\(nonce.lowercased())|\(certHash.lowercased())|\(sdpFingerprint.uppercased())"
        guard let sig = try? privateKey.signature(for: Data(payload.utf8)) else { return "" }
        return Self.hexEncode(sig)
    }

    static func verifyHostChallenge(pubHex: String, nonce: String, certHash: String, sigHex: String) -> Bool {
        guard let pubData = hexDecode(pubHex), pubData.count == 32,
              let sigData = hexDecode(sigHex), sigData.count == 64,
              let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: pubData) else {
            return false
        }
        let payload = "framedesk-host-v2|\(nonce.lowercased())|\(certHash.lowercased())"
        return pub.isValidSignature(sigData, for: Data(payload.utf8))
    }

    static func verifyClientPair(pubHex: String, nonce: String, certHash: String, sdpFingerprint: String, sigHex: String) -> Bool {
        guard let pubData = hexDecode(pubHex), pubData.count == 32,
              let sigData = hexDecode(sigHex), sigData.count == 64,
              let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: pubData) else {
            return false
        }
        let payload = "framedesk-client-v2|\(nonce.lowercased())|\(certHash.lowercased())|\(sdpFingerprint.uppercased())"
        return pub.isValidSignature(sigData, for: Data(payload.utf8))
    }

    func loadOrCreateTLSIdentity() -> (secIdentity: sec_identity_t, certHash: String)? {
        let dir = fileURL.deletingLastPathComponent()
        let p12URL = dir.appendingPathComponent("host-tls.p12")
        let pass = "framedesk"
        if !FileManager.default.fileExists(atPath: p12URL.path) {
            let keyURL = dir.appendingPathComponent("host-tls-key.tmp")
            let certURL = dir.appendingPathComponent("host-tls-cert.tmp")
            defer {
                try? FileManager.default.removeItem(at: keyURL)
                try? FileManager.default.removeItem(at: certURL)
            }
            let req = Process()
            req.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            req.arguments = ["req", "-x509", "-newkey", "rsa:2048",
                             "-keyout", keyURL.path, "-out", certURL.path,
                             "-days", "3650", "-nodes", "-subj", "/CN=FrameDesk Device"]
            req.standardOutput = Pipe(); req.standardError = Pipe()
            try? req.run(); req.waitUntilExit()
            guard req.terminationStatus == 0 else { return nil }
            let pkcs = Process()
            pkcs.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            pkcs.arguments = ["pkcs12", "-export", "-out", p12URL.path,
                              "-inkey", keyURL.path, "-in", certURL.path,
                              "-passout", "pass:\(pass)"]
            pkcs.standardOutput = Pipe(); pkcs.standardError = Pipe()
            try? pkcs.run(); pkcs.waitUntilExit()
            guard pkcs.terminationStatus == 0 else { return nil }
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: p12URL.path)
        }
        guard let data = try? Data(contentsOf: p12URL) else { return nil }
        // Import into a process-private ephemeral keychain with open process ACL so macOS
        // login.keychain-db NEVER blocks TLS handshakes after rebuilds or re-signing!
        if let old = tlsKeychainPath {
            tlsKeychain = nil
            try? FileManager.default.removeItem(atPath: old)
            tlsKeychainPath = nil
        }
        let tmpKCPath = NSTemporaryDirectory() + "luxian-tls-\(getpid())-\(UUID().uuidString.prefix(8)).keychain-db"
        try? FileManager.default.removeItem(atPath: tmpKCPath)
        var kc: SecKeychain?
        let kcPass = "lx-\(UUID().uuidString)"
        var secId: SecIdentity?
        if SecKeychainCreate(tmpKCPath, UInt32(kcPass.utf8.count), kcPass, false, nil, &kc) == errSecSuccess,
           let kc {
            var access: SecAccess?
            _ = SecAccessCreate("LuXianTLS" as CFString, nil, &access)
            var kp = SecItemImportExportKeyParameters(
                version: UInt32(SEC_KEY_IMPORT_EXPORT_PARAMS_VERSION),
                flags: [],
                passphrase: Unmanaged.passUnretained(pass as CFString),
                alertTitle: nil,
                alertPrompt: nil,
                accessRef: access != nil ? Unmanaged.passUnretained(access!) : nil,
                keyUsage: nil,
                keyAttributes: nil
            )
            var fmt = SecExternalFormat.formatPKCS12
            var itemType = SecExternalItemType.itemTypeAggregate
            var outItems: CFArray?
            if SecItemImport(data as CFData, "host-tls.p12" as CFString, &fmt, &itemType, [], &kp, kc, &outItems) == errSecSuccess,
               let arr = outItems as? [Any],
               let first = arr.first,
               CFGetTypeID(first as CFTypeRef) == SecIdentityGetTypeID() {
                secId = (first as! SecIdentity)
                self.tlsKeychain = kc
                self.tlsKeychainPath = tmpKCPath
            } else {
                try? FileManager.default.removeItem(atPath: tmpKCPath)
            }
        }
        if secId == nil {
            var items: CFArray?
            let status = SecPKCS12Import(data as CFData, [kSecImportExportPassphrase as String: pass] as CFDictionary, &items)
            guard status == errSecSuccess,
                  let arr = items as? [[String: Any]],
                  let rawId = arr.first?[kSecImportItemIdentity as String] else {
                return nil
            }
            secId = (rawId as! SecIdentity)
        }
        guard let finalId = secId else { return nil }
        var certRef: SecCertificate?
        guard SecIdentityCopyCertificate(finalId, &certRef) == errSecSuccess,
              let cert = certRef,
              let nwId = sec_identity_create(finalId) else {
            return nil
        }
        let hash = SHA256.hash(data: SecCertificateCopyData(cert) as Data).map { String(format: "%02x", $0) }.joined()
        return (nwId, hash)
    }

    static func localIPv4Addresses() -> [String] {
        var result: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return result }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let flags = Int32(cur.pointee.ifa_flags)
            if (flags & IFF_UP) != 0 && (flags & IFF_LOOPBACK) == 0 && (flags & IFF_POINTOPOINT) == 0,
               let addr = cur.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: host)
                    let parts = ip.split(separator: ".").compactMap { UInt8($0) }
                    if parts.count == 4 && (parts[0] == 10 || (parts[0] == 192 && parts[1] == 168) || (parts[0] == 172 && (16...31).contains(parts[1]))) {
                        if !result.contains(ip) { result.append(ip) }
                    }
                }
            }
            ptr = cur.pointee.ifa_next
        }
        return result
    }

    static func fingerprint(_ pubHex: String) -> String {
        guard let pubData = hexDecode(pubHex), pubData.count == 32 else { return "" }
        let hash = SHA256.hash(data: pubData).prefix(8).map { String(format: "%02X", $0) }.joined()
        return stride(from: 0, to: 16, by: 4).map { String(hash.dropFirst($0).prefix(4)) }.joined(separator: " ")
    }

    static func hexEncode<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func hexDecode(_ hex: String) -> Data? {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count % 2 == 0 else { return nil }
        var out = Data(capacity: clean.count / 2)
        var index = clean.startIndex
        while index < clean.endIndex {
            let next = clean.index(index, offsetBy: 2)
            guard let byte = UInt8(clean[index..<next], radix: 16) else { return nil }
            out.append(byte)
            index = next
        }
        return out
    }

    private func save() {
        let state = TrustStateFile(
            version: 1,
            deviceName: deviceName,
            privateKeyHex: Self.hexEncode(privateKey.rawRepresentation),
            devices: devices
        )
        guard let data = try? JSONEncoder.iso8601.encode(state) else { return }
        let tmp = fileURL.appendingPathExtension("tmp")
        do {
            try data.write(to: tmp, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: tmp)
            } else {
                try FileManager.default.moveItem(at: tmp, to: fileURL)
            }
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
        }
    }
}

private extension JSONEncoder {
    static var iso8601: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }
}

private extension JSONDecoder {
    static var iso8601: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
