import Foundation
import Security

/// Generic-password items in the app's Keychain, readable after the first
/// unlock (the node may start from a notification tap before the user opens
/// any UI) and never synced or restored to another device: the iroh identity,
/// paired hosts and Secure Enclave key blobs belong to this phone only.
enum Keychain {
    static let service = "dev.phonetpm.app"

    enum Failure: Error, CustomStringConvertible {
        case status(OSStatus, String)
        var description: String {
            switch self {
            case let .status(code, op):
                let msg = SecCopyErrorMessageString(code, nil) as String? ?? "unknown"
                return "Keychain \(op) failed: \(msg) (\(code))"
            }
        }
    }

    private static func base(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
        ]
    }

    static func read(_ account: String) throws -> Data? {
        var query = base(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Failure.status(status, "read") }
        return item as? Data
    }

    /// The decoded item, or nil if there is none. Any other failure throws,
    /// so that a store never mistakes an unreadable Keychain (such as before
    /// the first unlock) for an empty one and overwrites it.
    static func load<T: Decodable>(_ type: T.Type, _ account: String) throws -> T? {
        try read(account).map { try JSONDecoder().decode(T.self, from: $0) }
    }

    static func write(_ account: String, _ data: Data) throws {
        let query = base(account)
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add.merge(attrs) { _, new in new }
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure.status(status, "write") }
    }

    static func delete(_ account: String) throws {
        let status = SecItemDelete(base(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw Failure.status(status, "delete")
        }
    }
}
