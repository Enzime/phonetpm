import Foundation
import LocalAuthentication

/// A request from a host that needs the user's decision on screen.
final class PendingRequest: Identifiable, @unchecked Sendable {
    let id: UInt64
    let peerId: String
    /// Sanitized paired host name, or the sanitized name the peer claims while pairing.
    let hostName: String
    let request: Request
    let keyId: String?
    /// Sanitized label of the requested key; nil for pairing.
    let keyLabel: String?
    /// The host as shown to the user: name plus short peer id.
    let host: String
    let action: String
    /// Sanitized free text the requester attached, if any.
    let description: String?

    private let lock = NSLock()
    private var result: Response?
    /// The context of the biometric prompt running for this request, if any.
    private var context: LAContext?
    private let done = DispatchSemaphore(value: 0)

    /// Nil for requests that never need the user (ListKeys, PushEndpoint).
    init?(id: UInt64, peerId: String, hostName: String, request: Request, keyLabel: String?) {
        self.id = id
        self.peerId = peerId
        self.hostName = hostName
        self.request = request
        self.keyLabel = keyLabel
        host = hostLabel(hostName, peerId)
        let raw: String?
        switch request {
        case .pair:
            action = "Pairing"
            keyId = nil
            raw = nil
        case let .sign(keyId, _, description):
            action = "SSH signature"
            self.keyId = keyId
            raw = description
        case let .ecdh(keyId, _, description):
            action = "age decrypt"
            self.keyId = keyId
            raw = description
        case .listKeys, .pushEndpoint:
            return nil
        }
        let clean = raw.map { sanitizeText($0, maxChars: maxDescriptionChars) }
        description = (clean?.isEmpty ?? true) ? nil : clean
    }

    var isPair: Bool {
        if case .pair = request { return true }
        return false
    }

    /// True once answered (by the user, a timeout, a host removal or the node stopping).
    var decided: Bool { lock.withLock { result != nil } }

    var response: Response? { lock.withLock { result } }

    /// The first answer wins; later ones are ignored and return false. An
    /// answer from elsewhere (timeout, host removed, node stopped) also
    /// cancels a biometric prompt still up for this request, as Android does.
    @discardableResult
    func complete(_ response: Response) -> Bool {
        complete(response, failure: response) {}
    }

    /// Like `complete`, but first runs `commit`, with nothing else able to
    /// answer in between. If `commit` throws, answers with `failure` instead.
    @discardableResult
    func complete(_ response: Response, failure: Response, after commit: () throws -> Void) -> Bool {
        let (first, ctx): (Bool, LAContext?) = lock.withLock {
            guard result == nil else { return (false, nil) }
            do {
                try commit()
                result = response
            } catch {
                result = failure
            }
            defer { context = nil }
            return (true, context)
        }
        ctx?.invalidate()
        if first { done.signal() }
        return first
    }

    /// Ties the context of a biometric prompt to this request, so that
    /// `complete` can cancel it. Returns false (and cancels the context) if
    /// the request was already answered.
    func attach(_ ctx: LAContext) -> Bool {
        let open: Bool = lock.withLock {
            guard result == nil else { return false }
            context = ctx
            return true
        }
        if !open { ctx.invalidate() }
        return open
    }

    /// Blocks until answered; false on timeout.
    fileprivate func wait(seconds: Double) -> Bool {
        done.wait(timeout: .now() + seconds) == .success
    }
}

/// Bridges the Rust handler threads (which must block until the user decides)
/// and the approval sheet (which shows `queue` head-first). A request that is
/// not decided within `timeout` resolves to `.denied`.
final class RequestBroker: ObservableObject, @unchecked Sendable {
    static let timeout: Double = 60

    private let keys: KeyStore
    private let history: RequestHistory
    private let window: PairingWindow
    private let notifier: Notifier

    /// Guards admission to `items` against `denyWhere` sweeps.
    private let lock = NSLock()
    private var items: [PendingRequest] = []
    private var seq: UInt64 = 0
    /// Main-thread copy for the UI.
    @Published private(set) var queue: [PendingRequest] = []

    init(keys: KeyStore, history: RequestHistory, window: PairingWindow, notifier: Notifier) {
        self.keys = keys
        self.history = history
        self.window = window
        self.notifier = notifier
    }

    /// Blocks the calling (Rust worker) thread until the user answers or the
    /// request times out. A Pair is denied at once, without any UI, unless the
    /// pairing window is open, no other Pair is waiting and this peer was not
    /// refused in the window before.
    func submit(peerId: String, hostName: String, request: Request) -> Response {
        let keyLabel: String?
        switch request {
        case let .sign(keyId, _, _), let .ecdh(keyId, _, _):
            keyLabel = sanitizeText(keys.find(keyId)?.label ?? keyId, maxChars: maxNameChars)
        default:
            keyLabel = nil
        }
        let admitted: (PendingRequest, Double?)? = lock.withLock {
            seq += 1
            guard let pending = PendingRequest(
                id: seq, peerId: peerId, hostName: hostName, request: request, keyLabel: keyLabel
            ) else { return nil }
            var w: Double?
            if pending.isPair {
                guard let open = window.admit(peerId), !items.contains(where: { $0.isPair }) else {
                    return nil
                }
                w = open
            }
            items.append(pending)
            return (pending, w)
        }
        guard let entry = admitted else { return .denied }
        let (pending, pairWindow) = entry
        publish()
        notifier.requestArrived(isPair: pending.isPair)

        var timedOut = false
        if !pending.wait(seconds: Self.timeout) {
            timedOut = pending.complete(.denied)
        }
        let response = pending.response ?? .denied
        let empty: Bool = lock.withLock {
            items.removeAll { $0 === pending }
            return items.isEmpty
        }
        publish()
        if empty { notifier.clear() }

        // A peer the user refused (or let time out) may not take the pairing
        // slot again in this window. A pairing abandoned because the node
        // stopped does not count.
        if let w = pairWindow, case .denied = response {
            window.refuse(peerId, window: w)
        }
        record(pending, timedOut ? .timedOut : Self.outcome(of: response))
        return response
    }

    private static func outcome(of response: Response) -> Outcome {
        switch response {
        case .paired, .signature, .sharedSecret: return .approved
        case .denied: return .denied
        default: return .failed
        }
    }

    private func record(_ p: PendingRequest, _ outcome: Outcome) {
        history.record(HistoryEntry(
            at: Date(), hostName: p.hostName, peerId: p.peerId, action: p.action,
            keyLabel: p.keyLabel ?? "", description: p.description, outcome: outcome
        ))
    }

    /// Denies every queued or in-flight request from `peerId`, e.g. after the host was removed.
    func denyFrom(_ peerId: String) { denyWhere { $0.peerId == peerId } }

    /// Denies a pairing request still waiting for the user.
    func denyPairing() { denyWhere { $0.isPair } }

    /// Answers everything with an error when the node stops and no answer
    /// could reach the host anyway; history records these as failed.
    func abandonAll() {
        let waiting = lock.withLock { items }
        for p in waiting { p.complete(.error(message: "phonetpm stopped before the request was answered")) }
    }

    private func denyWhere(_ predicate: (PendingRequest) -> Bool) {
        let matching = lock.withLock { items.filter(predicate) }
        // Outside `lock`: completing may cancel a biometric prompt.
        for p in matching { p.complete(.denied) }
    }

    /// Updates the UI's copy. The main thread reads `items` itself, so a
    /// late update never overwrites a newer one with an older snapshot.
    private func publish() {
        DispatchQueue.main.async {
            let current = self.lock.withLock { self.items }
            if current.map(\.id) != self.queue.map(\.id) { self.queue = current }
        }
    }
}
