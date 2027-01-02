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
    /// Only for people. Everything else about a key never changes.
    fileprivate(set) var label: String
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
        case noLabel
        case labelTaken
        var description: String {
            switch self {
            case .noSecureEnclave: return "this device has no Secure Enclave"
            case let .accessControl(e): return "access control: \(e)"
            case .badPeerKey: return "peer key is not an uncompressed P-256 point on the curve"
            case .noLabel: return "a key needs a name"
            case .labelTaken: return "another key of this type has that name"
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

    /// The label as it would be stored. Throws if it is empty or belongs to
    /// another key of `kind` than `id`. Caller holds `lock`.
    private func checkedLabel(_ raw: String, _ kind: KeyMeta.Kind, except id: String? = nil) throws -> String {
        let label = sanitizeText(raw, maxChars: maxNameChars)
        guard !label.isEmpty else { throw Failure.noLabel }
        guard !keys.contains(where: {
            $0.kind == kind && $0.id != id && sanitizeText($0.label, maxChars: maxNameChars) == label
        }) else { throw Failure.labelTaken }
        return label
    }

    /// Why a new key cannot have this label, if so.
    func problem(label: String, kind: KeyMeta.Kind) -> Failure? {
        do {
            _ = try lock.withLock { try checkedLabel(label, kind) }
            return nil
        } catch {
            return error as? Failure
        }
    }

    /// On this phone only; hosts see it when they next list the keys.
    func rename(_ id: String, label: String) throws {
        try update { keys in
            guard let i = keys.firstIndex(where: { $0.id == id }) else { return }
            keys[i].label = try checkedLabel(label, keys[i].kind, except: id)
        }
    }

    /// Blocking; Secure Enclave key generation can take a moment.
    func create(label: String, kind: KeyMeta.Kind) throws -> KeyMeta {
        if let problem = problem(label: label, kind: kind) { throw problem }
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
        var meta = KeyMeta(
            id: Self.newId(), label: label, kind: kind,
            createdAt: Date(), publicKey: publicKey, blob: blob
        )
        try update { keys in
            meta.label = try checkedLabel(label, kind)
            keys.append(meta)
        }
        return meta
    }

    /// Forgetting the wrapped blob is deleting the key: nothing else can unwrap it.
    func delete(_ id: String) throws {
        try update { $0.removeAll { $0.id == id } }
    }

    /// Nothing changes, here or in the Keychain, if `change` or writing fails.
    private func update(_ change: (inout [KeyMeta]) throws -> Void) throws {
        let snapshot: [KeyMeta] = try lock.withLock {
            try loadLocked()
            var next = keys
            try change(&next)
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
        // Only the approval screen's own button denies.
        ctx.localizedCancelTitle = "Cancel"
        return ctx
    }

    /// Face ID / Touch ID for one use of a key; throws on cancel, failure or
    /// lockout. `sign`/`ecdh` then use `ctx` without asking again.
    /// Blocks while the prompt is up; never call on the main thread.
    static func authorize(_ ctx: LAContext, kind: KeyMeta.Kind, reason: String) throws {
        let access = try accessControl()
        let done = DispatchSemaphore(value: 0)
        var failure: Error?
        ctx.evaluateAccessControl(
            access, operation: kind == .ssh ? .useKeySign : .useKeyKeyExchange, localizedReason: reason
        ) { success, error in
            if !success { failure = error ?? LAError(.authenticationFailed) }
            done.signal()
        }
        done.wait()
        if let failure { throw failure }
    }

    /// Why a Face ID / Touch ID prompt failed, for the user; nil if there is
    /// nothing to explain: the user cancelled it, or the request was answered
    /// elsewhere (see `PendingRequest.complete`).
    static func explain(_ error: Error) -> String? {
        guard let error = error as? LAError else { return "\(error)" }
        switch error.code {
        case .userCancel, .appCancel, .invalidContext:
            return nil
        case .authenticationFailed:
            return "Face ID or Touch ID did not recognise you."
        case .biometryLockout:
            return "Face ID or Touch ID is locked after too many failed attempts. Lock the phone and unlock it with the passcode first."
        case .biometryNotAvailable:
            return "Face ID or Touch ID is not available. Check in Settings that phonetpm may use it."
        case .biometryNotEnrolled, .passcodeNotSet:
            return "Face ID or Touch ID is not set up on this phone."
        case .systemCancel:
            return "iOS closed the Face ID or Touch ID prompt, for example because the phone was locked."
        default:
            return "\(error.localizedDescription) (\(error.errorCode))"
        }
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

    /// The public key as `phonetpm keys` prints it: an `authorized_keys` line, or
    /// an age recipient.
    static func publicKeyText(_ meta: KeyMeta) -> String {
        let point = Data(meta.publicKey.suffix(65))
        switch meta.kind {
        case .ssh:
            let type = "ecdsa-sha2-nistp256"
            var blob = Data()
            for part in [Data(type.utf8), Data("nistp256".utf8), point] {
                withUnsafeBytes(of: UInt32(part.count).bigEndian) { blob.append(contentsOf: $0) }
                blob.append(part)
            }
            return "\(type) \(blob.base64EncodedString()) \(sanitizeText(meta.label, maxChars: maxNameChars))"
        case .age:
            // Compressed: 0x02 or 0x03 for the parity of Y, then X.
            let compressed = Data([2 + point[point.endIndex - 1] % 2]) + point.dropFirst().prefix(32)
            return bech32("age1phone", compressed)
        }
    }

    private static func newId() -> String {
        var bytes = [UInt8](repeating: 0, count: 8)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
