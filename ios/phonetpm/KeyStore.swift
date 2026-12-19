import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// A key as the app keeps it. `blob` is CryptoKit's Secure Enclave
/// `dataRepresentation`: the private key wrapped by this phone's Secure
/// Enclave, useless anywhere else. The public key is kept alongside so that
/// listing keys never needs the Secure Enclave (or a prompt).
struct KeyMeta: Codable, Identifiable, Equatable {
    enum Kind: String, Codable {
        case ssh, age
    }

    let id: String
    let label: String
    let kind: Kind
    let createdAt: Date
    /// SPKI DER of the P-256 public key.
    let publicKey: Data
    let blob: Data

    var fingerprint: String { KeyStore.fingerprint(publicKey) }

    var ffiKind: KeyKind {
        switch kind {
        case .ssh: return .ssh
        case .age: return .age
        }
    }
}

/// Biometric-bound P-256 keys in the Secure Enclave. Unlike Android (where
/// age keys use a 10 s post-auth window), every signature and every ECDH asks
/// for Face ID / Touch ID: CryptoKit's key agreement takes an authentication
/// context per operation.
final class KeyStore: ObservableObject, @unchecked Sendable {
    enum Failure: Error, CustomStringConvertible {
        case noSecureEnclave
        case accessControl(String)
        case badPeerKey
        var description: String {
            switch self {
            case .noSecureEnclave: return "this device has no Secure Enclave"
            case let .accessControl(e): return "access control: \(e)"
            case .badPeerKey: return "peer key is not an uncompressed P-256 point on the curve"
            }
        }
    }

    static let account = "keys"

    private let lock = NSLock()
    private var keys: [KeyMeta] = []
    /// False until the Keychain has been read; until then nothing is written,
    /// as that would replace the stored keys and lose them for good.
    private var loaded = false
    /// Main-thread copy for the UI.
    @Published private(set) var all: [KeyMeta] = []

    init() {
        lock.withLock { _ = try? loadLocked() }
    }

    /// Reads the stored keys if that has not worked yet. Caller holds `lock`.
    private func loadLocked() throws {
        guard !loaded else { return }
        keys = try Keychain.load([KeyMeta].self, Self.account) ?? []
        loaded = true
        let snapshot = keys
        DispatchQueue.main.async { self.all = snapshot }
    }

    func find(_ id: String) -> KeyMeta? {
        lock.withLock {
            _ = try? loadLocked()
            return keys.first { $0.id == id }
        }
    }

    func keyInfos() -> [KeyInfo] {
        lock.withLock {
            _ = try? loadLocked()
            return keys.map { KeyInfo(id: $0.id, label: $0.label, kind: $0.ffiKind, publicKey: $0.publicKey) }
        }
    }

    /// Blocking; Secure Enclave key generation can take a moment.
    func create(label: String, kind: KeyMeta.Kind) throws -> KeyMeta {
        guard SecureEnclave.isAvailable else { throw Failure.noSecureEnclave }
        let access = try Self.accessControl()
        let publicKey: Data
        let blob: Data
        switch kind {
        case .ssh:
            let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access)
            publicKey = key.publicKey.derRepresentation
            blob = key.dataRepresentation
        case .age:
            let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access)
            publicKey = key.publicKey.derRepresentation
            blob = key.dataRepresentation
        }
        let meta = KeyMeta(
            id: Self.newId(), label: label, kind: kind,
            createdAt: Date(), publicKey: publicKey, blob: blob
        )
        try update { $0.append(meta) }
        return meta
    }

    /// Forgetting the wrapped blob is deleting the key: nothing else can unwrap it.
    func delete(_ id: String) throws {
        try update { $0.removeAll { $0.id == id } }
    }

    private func update(_ change: (inout [KeyMeta]) -> Void) throws {
        let snapshot: [KeyMeta] = try lock.withLock {
            try loadLocked()
            var next = keys
            change(&next)
            try Keychain.write(Self.account, JSONEncoder().encode(next))
            keys = next
            return next
        }
        DispatchQueue.main.async { self.all = snapshot }
    }

    /// The access control every key is created with. `.biometryCurrentSet`:
    /// enrolling another finger or face invalidates the key, as
    /// setInvalidatedByBiometricEnrollment on Android; there is no passcode
    /// fallback, as BIOMETRIC_STRONG on Android.
    static func accessControl() throws -> SecAccessControl {
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(
            nil,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            [.privateKeyUsage, .biometryCurrentSet],
            &error
        ) else {
            throw Failure.accessControl(error.map { "\($0.takeRetainedValue())" } ?? "unknown")
        }
        return access
    }

    /// A fresh context per operation, so no earlier Face ID match is reused.
    static func context() -> LAContext {
        let ctx = LAContext()
        ctx.touchIDAuthenticationAllowableReuseDuration = 0
        ctx.localizedCancelTitle = "Deny"
        return ctx
    }

    /// Face ID / Touch ID for one use of a key; false (Denied) on cancel,
    /// failure or lockout. `sign`/`ecdh` then use `ctx` without asking again.
    /// Blocks while the prompt is up; never call on the main thread.
    static func authorize(_ ctx: LAContext, kind: KeyMeta.Kind, reason: String) -> Bool {
        guard let access = try? accessControl() else { return false }
        let done = DispatchSemaphore(value: 0)
        var ok = false
        ctx.evaluateAccessControl(
            access, operation: kind == .ssh ? .useKeySign : .useKeyKeyExchange, localizedReason: reason
        ) { success, _ in
            ok = success
            done.signal()
        }
        done.wait()
        return ok
    }

    /// ECDSA over SHA-256 of `data`, ASN.1 DER. Never call on the main thread.
    func sign(_ meta: KeyMeta, data: Data, context: LAContext) throws -> Data {
        let key = try SecureEnclave.P256.Signing.PrivateKey(
            dataRepresentation: meta.blob, authenticationContext: context
        )
        return try key.signature(for: data).derRepresentation
    }

    /// The 32-byte x-coordinate of the shared point, as on Android. Never call
    /// on the main thread.
    func ecdh(_ meta: KeyMeta, peerSpki: Data, context: LAContext) throws -> Data {
        guard let peer = Self.peerKey(peerSpki) else { throw Failure.badPeerKey }
        let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(
            dataRepresentation: meta.blob, authenticationContext: context
        )
        let secret = try key.sharedSecretFromKeyAgreement(with: peer)
        return secret.withUnsafeBytes { Data($0) }
    }

    /// DER of a named-curve P-256 SPKI up to and including the uncompressed-point tag 0x04.
    private static let p256SpkiPrefix = Data([
        0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01,
        0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00, 0x04,
    ])

    /// The peer key if `spki` is exactly `prefix || X || Y`; CryptoKit then
    /// rejects points that are not on the curve, so no invalid-curve point
    /// reaches the Secure Enclave's ECDH.
    static func peerKey(_ spki: Data) -> P256.KeyAgreement.PublicKey? {
        let n = p256SpkiPrefix.count
        guard spki.count == n + 64, spki.prefix(n) == p256SpkiPrefix else { return nil }
        // x963 is 0x04 || X || Y: the prefix's last byte onwards.
        return try? P256.KeyAgreement.PublicKey(x963Representation: Data(spki.suffix(65)))
    }

    /// OpenSSH-style `SHA256:<base64 without padding>` fingerprint of SPKI DER.
    static func fingerprint(_ spki: Data) -> String {
        let digest = Data(SHA256.hash(data: spki)).base64EncodedString()
        return "SHA256:" + digest.trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }

    private static func newId() -> String {
        var bytes = [UInt8](repeating: 0, count: 8)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
