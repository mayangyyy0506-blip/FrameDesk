import Foundation
import CryptoKit
import Security
import LocalAuthentication

/// Separate from legacy shared ICE servers. Never include this record in a
/// challenge, an invite, defaults, logs, or the trusted device directory.
struct PrivateRelay: Codable {
    let username: String
    let credential: String
    var urls: String { "turns:global.relay.metered.ca:443?transport=tcp" }
    var server: [String: Any] {
        ["urls": [urls], "username": username, "credential": credential]
    }
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "local.luxian.app.private-relay.v1",
         kSecAttrAccount as String: "metered-turn"]
    }

    static func read() -> PrivateRelay? {
        var q = query
        q[kSecReturnData as String] = true
        let context = LAContext()
        context.interactionNotAllowed = true
        q[kSecUseAuthenticationContext as String] = context
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let raw = result as? Data else { return nil }
        return try? JSONDecoder().decode(Self.self, from: raw)
    }

    // Accept stdin only. The credential never appears in the process arguments.
    // Adding an existing item fails rather than overwriting a user's profile.
    static func install(_ data: Data) -> Bool {
        guard data.count <= 4096, let item = try? JSONDecoder().decode(Self.self, from: data),
              [item.username, item.credential].allSatisfy({ !$0.isEmpty && $0.utf8.count <= 512 &&
                  $0.rangeOfCharacter(from: .whitespacesAndNewlines) == nil }),
              let encoded = try? JSONEncoder().encode(item) else { return false }
        var q = query
        q[kSecAttrLabel as String] = "璐线 · 私密备用中继"
        q[kSecValueData as String] = encoded
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(q as CFDictionary, nil) == errSecSuccess, let saved = read() else { return false }
        return saved.username == item.username && saved.credential == item.credential
    }

    struct Request: Decodable {
        let DevicePub, Nonce, SessionID, Key, Signature: String

        func seal(_ profile: PrivateRelay, host: TrustStore) throws -> Data {
            let context = "luxian-relay-v1|\(host.publicKeyHex)|\(DevicePub)|\(Nonce)|\(SessionID)|\(Key)"
            let info = Data(context.utf8)
            guard Key.utf8.count == 130, Signature.utf8.count == 128,
                  let pub = TrustStore.hexDecode(DevicePub), let sig = TrustStore.hexDecode(Signature),
                  let raw = TrustStore.hexDecode(Key), let salt = TrustStore.hexDecode(Nonce),
                  try Curve25519.Signing.PublicKey(rawRepresentation: pub).isValidSignature(sig, for: info)
            else { throw CocoaError(.fileReadCorruptFile) }
            let client = try P256.KeyAgreement.PublicKey(x963Representation: raw)
            let ephemeral = P256.KeyAgreement.PrivateKey()
            let secret = try ephemeral.sharedSecretFromKeyAgreement(with: client)
            let key = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt, sharedInfo: info, outputByteCount: 32)
            let rawProfile = try JSONSerialization.data(withJSONObject: [
                "urls": profile.urls, "username": profile.username, "credential": profile.credential
            ])
            guard let box = try AES.GCM.seal(rawProfile, using: key, authenticating: info).combined
            else { throw CocoaError(.fileWriteUnknown) }
            let hostKey = TrustStore.hexEncode(ephemeral.publicKey.x963Representation)
            let encrypted = TrustStore.hexEncode(box)
            let signature = try host.signRelayReply(context: context, key: hostKey, box: encrypted)
            return try JSONSerialization.data(withJSONObject: ["Key":hostKey, "Box":encrypted, "Signature":signature])
        }
    }
}
