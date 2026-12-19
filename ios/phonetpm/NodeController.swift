import Foundation
import LocalAuthentication
import Network
import UIKit
import UserNotifications

/// Local notification for a request that arrives while the app is in the
/// background (during the short grace period after the user left it). It
/// says only "phonetpm request", also on the lock screen; the details are on
/// the approval sheet after opening the app.
final class Notifier: @unchecked Sendable {
    private static let id = "request"
    private let lock = NSLock()
    private var foreground = false

    var isForeground: Bool {
        get { lock.withLock { foreground } }
        set { lock.withLock { foreground = newValue } }
    }

    func authorize() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func requestArrived(isPair: Bool) {
        // Pairing happens while the user is at the phone with the app open.
        guard !isForeground, !isPair else { return }
        let content = UNMutableNotificationContent()
        content.title = "phonetpm request"
        content.sound = .default
        let req = UNNotificationRequest(identifier: Self.id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    func clear() {
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: [Self.id])
        center.removePendingNotificationRequests(withIdentifiers: [Self.id])
    }
}

/// Counts handler calls in flight, so the node is not stopped under them.
final class Activity: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var busy: Bool { lock.withLock { count > 0 } }

    func run<T>(_ body: () -> T) -> T {
        lock.withLock { count += 1 }
        defer { lock.withLock { count -= 1 } }
        return body()
    }

    func runAsync<T>(_ body: () async throws -> T) async rethrows -> T {
        lock.withLock { count += 1 }
        defer { lock.withLock { count -= 1 } }
        return try await body()
    }
}

/// Invoked by the Rust node on a worker thread. Enforces pairing and key
/// existence here; anything needing the user goes through `RequestBroker`.
final class NodeHandler: Handler, @unchecked Sendable {
    private let app: AppModel

    init(app: AppModel) { self.app = app }

    /// Cheap admission check right after the handshake; unpaired peers are dropped outside the window.
    func acceptsPeer(peerId: String) -> Bool {
        app.hosts.isPaired(peerId) || app.window.isOpen
    }

    func handle(peerId: String, request: Request) -> Response {
        guard let host = app.hosts.find(peerId) else {
            // Denied without any UI unless the user opened the pairing window.
            // A pending pairing counts as activity, so the background grace
            // period does not end under it.
            if case let .pair(hostName) = request {
                return app.activity.run {
                    app.broker.submit(
                        peerId: peerId, hostName: sanitizeText(hostName, maxChars: maxNameChars), request: request
                    )
                }
            }
            return .denied
        }
        return app.activity.run { dispatch(host, request) }
    }

    private func dispatch(_ host: PairedHost, _ request: Request) -> Response {
        switch request {
        case .pair: return .paired(pushEndpoint: app.push.endpoint)
        case .listKeys: return .keys(keys: app.keys.keyInfos())
        case .pushEndpoint: return .pushEndpoint(endpoint: app.push.endpoint)
        case let .sign(keyId, _, _): return gated(host, keyId, .ssh, request)
        case let .ecdh(keyId, peer, _):
            if app.keys.find(keyId) != nil, KeyStore.peerKey(peer) == nil {
                return .error(message: "peer key is not an uncompressed P-256 point on the curve")
            }
            return gated(host, keyId, .age, request)
        }
    }

    /// The Secure Enclave would happily sign with an age key or run ECDH
    /// with an SSH key (unlike Android's Keystore, which binds a key to its
    /// purpose), so the kind is checked here, before any UI.
    private func gated(_ host: PairedHost, _ keyId: String, _ kind: KeyMeta.Kind, _ request: Request) -> Response {
        guard let meta = app.keys.find(keyId) else { return .unknownKey }
        guard meta.kind == kind else {
            return .error(message: kind == .ssh ? "key is not an SSH key" : "key is not an age key")
        }
        let response = app.broker.submit(
            peerId: host.peerId, hostName: sanitizeText(host.hostName, maxChars: maxNameChars), request: request
        )
        // The user may have removed the host while deciding; it gets nothing then.
        return app.hosts.isPaired(host.peerId) ? response : .denied
    }
}

/// Runs the iroh node while the app is in the foreground, plus a short grace
/// period (a background task) after leaving it to finish requests in flight.
/// All methods are called on the main thread.
final class NodeController: ObservableObject {
    enum State: Equatable {
        case stopped, starting, running, failed(String)
    }

    /// How long the node outlives the app going to the background.
    private static let grace: Double = 25

    @Published private(set) var state: State = .stopped

    private let app: AppModel
    private var node: Node?
    private var wantRunning = false
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var stopTimer: Timer?
    private let monitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "dev.phonetpm.path")

    init(app: AppModel) {
        self.app = app
        // Wi-Fi <-> cellular: let iroh re-probe its paths.
        monitor.pathUpdateHandler = { [weak self] _ in
            DispatchQueue.main.async {
                guard let node = self?.node else { return }
                DispatchQueue.global(qos: .utility).async { node.networkChanged() }
            }
        }
        monitor.start(queue: monitorQueue)
    }

    func start() {
        cancelStop()
        wantRunning = true
        guard node == nil, state != .starting else { return }
        guard let identity = app.identity else {
            state = .failed(app.identityError ?? "no identity")
            return
        }
        state = .starting
        let handler = NodeHandler(app: app)
        // Node.start blocks until the endpoint is bound.
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try Node.start(secretKey: identity.secretKey, handler: handler) }
            DispatchQueue.main.async { self.started(result) }
        }
    }

    private func started(_ result: Result<Node, Error>) {
        switch result {
        case let .success(n):
            node = n
            state = .running
            // Stopped while it was starting.
            if !wantRunning { stopNow() }
        case let .failure(e):
            state = .failed("\(e)")
        }
    }

    /// The app went to the background: keep serving for `grace` seconds (longer
    /// while a request is in flight, until iOS ends the background task).
    func enterBackground() {
        guard node != nil || state == .starting else { return }
        if backgroundTask == .invalid {
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "phonetpm requests") {
                self.stopNow()
            }
        }
        scheduleStop(after: Self.grace)
    }

    private func scheduleStop(after seconds: Double) {
        stopTimer?.invalidate()
        stopTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            guard let self else { return }
            if self.app.activity.busy {
                self.scheduleStop(after: 2)
            } else {
                self.stopNow()
            }
        }
    }

    private func cancelStop() {
        stopTimer?.invalidate()
        stopTimer = nil
        endBackgroundTask()
    }

    func stopNow() {
        stopTimer?.invalidate()
        stopTimer = nil
        wantRunning = false
        // No answer could reach a host once the endpoint is gone. These are
        // recorded as failed, not as the user's refusal.
        app.broker.abandonAll()
        if let n = node {
            node = nil
            state = .stopped
            DispatchQueue.global(qos: .utility).async { n.stop() }
        }
        endBackgroundTask()
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}
