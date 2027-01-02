import Foundation
import Security

/// The phone's stable iroh identity, kept in the Keychain (this device only).
final class Identity: @unchecked Sendable {
    static let account = "iroh-secret-key"

    let secretKey: Data
    let endpointId: String

    init() throws {
        if let stored = try Keychain.read(Self.account) {
            secretKey = stored
        } else {
            let fresh = generateSecretKey()
            try Keychain.write(Self.account, fresh)
            secretKey = fresh
        }
        endpointId = try endpointIdFor(secretKey: secretKey)
    }
}

struct PairedHost: Codable, Identifiable, Equatable {
    let peerId: String
    var hostName: String
    let pairedAt: Date
    var id: String { peerId }
}

/// Hosts allowed to talk to us, keyed by their authenticated iroh endpoint
/// id. Read from Rust worker threads (`acceptsPeer`), so guarded by a lock;
/// `all` is the main-thread copy for the UI. Kept in the Keychain so the
/// allow-list is neither backed up nor moved to another device.
final class PairedHosts: ObservableObject, @unchecked Sendable {
    static let account = "hosts"

    private let lock = NSLock()
    private var hosts: [PairedHost] = []
    /// False until the Keychain has been read; see `KeyStore.loaded`.
    private var loaded = false
    @Published private(set) var all: [PairedHost] = []

    init() {
        lock.withLock { _ = try? loadLocked() }
    }

    /// Reads the stored hosts if that has not worked yet. Caller holds `lock`.
    private func loadLocked() throws {
        guard !loaded else { return }
        hosts = try Keychain.load([PairedHost].self, Self.account) ?? []
        loaded = true
        let snapshot = hosts
        DispatchQueue.main.async { self.all = snapshot }
    }

    func find(_ peerId: String) -> PairedHost? {
        lock.withLock {
            _ = try? loadLocked()
            return hosts.first { $0.peerId == peerId }
        }
    }

    func isPaired(_ peerId: String) -> Bool { find(peerId) != nil }

    func add(peerId: String, hostName: String) throws {
        try update { hosts in
            hosts.removeAll { $0.peerId == peerId }
            hosts.append(PairedHost(peerId: peerId, hostName: hostName, pairedAt: Date()))
        }
    }

    /// Local, display-only name change; the host is not told.
    func rename(peerId: String, hostName: String) throws {
        try update { hosts in
            for i in hosts.indices where hosts[i].peerId == peerId { hosts[i].hostName = hostName }
        }
    }

    func remove(peerId: String) throws {
        try update { $0.removeAll { $0.peerId == peerId } }
    }

    private func update(_ change: (inout [PairedHost]) -> Void) throws {
        let snapshot: [PairedHost] = try lock.withLock {
            try loadLocked()
            var next = hosts
            change(&next)
            try Keychain.write(Self.account, JSONEncoder().encode(next))
            hosts = next
            return next
        }
        DispatchQueue.main.async { self.all = snapshot }
    }
}

/// Monotonic seconds, counting while the phone sleeps (unlike `systemUptime`),
/// and unaffected by the user changing the clock.
func monotonicSeconds() -> Double {
    Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1e9
}

/// The window the user opens in the Hosts tab to pair a new host. Pair
/// requests outside it are denied without any UI (see `RequestBroker.submit`).
/// A peer whose Pair was refused (denied or timed out) is not shown again
/// until the window is reopened, and `maxRefusals` refusals close it.
/// In memory only: it never survives the process.
final class PairingWindow: ObservableObject, @unchecked Sendable {
    static let duration: Double = 2 * 60
    private static let maxRefusals = 3

    private let lock = NSLock()
    private var closes: Double?
    private var refused = Set<String>()
    private var refusals = 0
    /// Main-thread copy of the close time, for the countdown.
    @Published private(set) var closesAt: Double?

    /// Set by `AppModel`: denies a pairing request still waiting for the user.
    var onClose: (() -> Void)?

    func open() {
        let at = lock.withLock { () -> Double in
            refused.removeAll()
            refusals = 0
            closes = monotonicSeconds() + Self.duration
            return closes!
        }
        publish(at)
    }

    var isOpen: Bool { remaining > 0 }

    var remaining: Double {
        lock.withLock { closes.map { max($0 - monotonicSeconds(), 0) } ?? 0 }
    }

    /// The open window a Pair from `peerId` may be shown in, as its close
    /// time; nil if the window is closed or this peer was already refused in it.
    func admit(_ peerId: String) -> Double? {
        lock.withLock {
            guard let c = closes, c > monotonicSeconds(), !refused.contains(peerId) else { return nil }
            return c
        }
    }

    /// Records that a Pair from `peerId`, admitted into `window` (see
    /// `admit`), was denied or timed out. Ignored once that window is over;
    /// closes it after `maxRefusals` refusals.
    func refuse(_ peerId: String, window: Double) {
        let tooMany: Bool = lock.withLock {
            guard closes == window else { return false }
            refused.insert(peerId)
            refusals += 1
            return refusals >= Self.maxRefusals
        }
        if tooMany { close() }
    }

    /// Closes the window early and denies a pairing request still waiting for the user.
    func close() {
        lock.withLock {
            closes = nil
            refused.removeAll()
            refusals = 0
        }
        publish(nil)
        // Outside `lock`: the broker holds its own lock while calling `admit`.
        onClose?()
    }

    private func publish(_ at: Double?) {
        DispatchQueue.main.async { self.closesAt = at }
    }
}

enum Outcome: String, Codable {
    case approved, denied, timedOut, failed

    var label: String {
        switch self {
        case .approved: return "Approved"
        case .denied: return "Denied"
        case .timedOut: return "Expired"
        case .failed: return "Failed"
        }
    }
}

struct HistoryEntry: Codable, Identifiable, Equatable {
    var id = UUID()
    let at: Date
    let hostName: String
    let peerId: String
    /// "Pairing", "SSH signature" or "age decrypt".
    let action: String
    /// Empty for pairing.
    let keyLabel: String
    let description: String?
    let outcome: Outcome
    /// Why the request failed, if there is more to say than `outcome`.
    let reason: String?
}

/// Decided pairing, signing and decryption requests, newest first, capped at
/// `max`. Stored in a file that is excluded from backups and encrypted while
/// the phone is locked.
final class RequestHistory: ObservableObject, @unchecked Sendable {
    private static let max = 100

    private let lock = NSLock()
    private var entries: [HistoryEntry]
    private let url: URL
    @Published private(set) var all: [HistoryEntry]

    init() {
        let dir = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )) ?? FileManager.default.temporaryDirectory
        url = dir.appendingPathComponent("history.json")
        let loaded = (try? Data(contentsOf: url))
            .flatMap { try? JSONDecoder().decode([HistoryEntry].self, from: $0) } ?? []
        entries = loaded
        all = loaded
    }

    func record(_ entry: HistoryEntry) {
        update { entries in
            entries.insert(entry, at: 0)
            if entries.count > Self.max { entries.removeLast(entries.count - Self.max) }
        }
    }

    func clear() {
        update { $0.removeAll() }
    }

    private func update(_ change: (inout [HistoryEntry]) -> Void) {
        let snapshot: [HistoryEntry] = lock.withLock {
            change(&entries)
            save(entries)
            return entries
        }
        DispatchQueue.main.async { self.all = snapshot }
    }

    private func save(_ entries: [HistoryEntry]) {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        // Written while the phone may be locked (a request that came in
        // during the background grace period), hence "until first unlock".
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var u = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? u.setResourceValues(values)
    }
}

/// Where hosts wake this phone: an ntfy topic the user subscribes to in the
/// ntfy app. Kept in the Keychain (this device only, never in a backup): on a
/// public server the topic is what lets someone send wake notifications, and
/// the server URL may carry ntfy's `?auth=` credentials.
final class PushSettings: ObservableObject, @unchecked Sendable {
    static let account = "push"
    static let defaultServer = "https://ntfy.sh"

    private struct Stored: Codable, Equatable {
        var server: String
        var topic: String
    }

    private let lock = NSLock()
    private var stored = Stored(server: PushSettings.defaultServer, topic: "")
    /// False until the Keychain has been read; until then there is no
    /// endpoint and nothing is written, so the topic is never replaced.
    private var loaded = false
    /// Main-thread copies for the UI.
    @Published private(set) var server = PushSettings.defaultServer
    @Published private(set) var topic = ""

    init() {
        lock.withLock { _ = try? loadLocked() }
    }

    /// Reads the settings if that has not worked yet, creating them on first
    /// use. Caller holds `lock`.
    private func loadLocked() throws {
        guard !loaded else { return }
        let found = try Keychain.load(Stored.self, Self.account)
        var s = found ?? Stored(server: Self.defaultServer, topic: Self.newTopic())
        if Self.compose(server: s.server, topic: s.topic) == nil { s.server = Self.defaultServer }
        if s != found { try save(s) }
        stored = s
        loaded = true
        publish(s)
    }

    /// Takes a new server if it is an https URL; returns false (and keeps the
    /// old one) otherwise. Called when the user submits the field, so a host
    /// never picks up a half-typed URL.
    @discardableResult
    func setServer(_ raw: String) -> Bool {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        guard Self.compose(server: s, topic: topic) != nil else { return false }
        return update { $0.server = s }
    }

    /// Unguessable: on a public ntfy server the topic name is the password.
    func regenerateTopic() {
        update { $0.topic = Self.newTopic() }
    }

    /// `<server>/<topic>#tap` as reported to hosts. The fragment, which never
    /// reaches the server, tells a host that someone has to tap the
    /// notification first, so it waits longer. Safe from any thread.
    var endpoint: String? {
        let s: Stored? = lock.withLock { (try? loadLocked()) != nil ? stored : nil }
        return s.flatMap { Self.compose(server: $0.server, topic: $0.topic) }
    }

    @discardableResult
    private func update(_ change: (inout Stored) -> Void) -> Bool {
        let next: Stored? = lock.withLock {
            guard (try? loadLocked()) != nil else { return nil }
            var n = stored
            change(&n)
            guard (try? save(n)) != nil else { return nil }
            stored = n
            return n
        }
        guard let n = next else { return false }
        publish(n)
        return true
    }

    private func publish(_ s: Stored) {
        DispatchQueue.main.async {
            self.server = s.server
            self.topic = s.topic
        }
    }

    private func save(_ s: Stored) throws {
        try Keychain.write(Self.account, JSONEncoder().encode(s))
    }

    private static func compose(server: String, topic: String) -> String? {
        guard let url = URL(string: server), url.scheme == "https", url.host != nil,
              var parts = URLComponents(string: server)
        else { return nil }
        // A query (e.g. ntfy's ?auth=...) must stay after the topic.
        parts.path = parts.path + "/" + topic
        parts.fragment = "tap"
        return parts.string
    }

    private static func newTopic() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return "phonetpm-" + bytes.map { String(format: "%02x", $0) }.joined()
    }
}
