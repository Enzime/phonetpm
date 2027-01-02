import Combine
import SwiftUI
import UIKit

// MARK: - Tabs

struct ContentView: View {
    let app: AppModel
    @ObservedObject var approvals: Approvals
    @ObservedObject var broker: RequestBroker

    var body: some View {
        TabView(selection: $approvals.tab) {
            HomeView(app: app, node: app.node, push: app.push)
                .tabItem { Label("Home", systemImage: "house") }
                .tag(Approvals.Tab.home)
            KeysView(app: app, keys: app.keys)
                .tabItem { Label("Keys", systemImage: "key") }
                .tag(Approvals.Tab.keys)
            HostsView(app: app, hosts: app.hosts, window: app.window)
                .tabItem { Label("Hosts", systemImage: "desktopcomputer") }
                .tag(Approvals.Tab.hosts)
            RequestsView(app: app, inWindow: false)
                .tabItem { Label("Requests", systemImage: "checkmark.shield") }
                .badge(broker.queue.count)
                .tag(Approvals.Tab.requests)
        }
    }
}

// MARK: - Requests

/// Decides which request is on the approval screen. That screen belongs to the
/// Requests tab. While a sheet or an alert covers the tabs, it gets a window of
/// its own above them instead: the request would expire unseen otherwise, and
/// what the user was typing stays as it is below. Main thread only.
final class Approvals: ObservableObject {
    enum Tab {
        case home, keys, hosts, requests
    }

    @Published var tab = Tab.home
    /// The request on screen. One that ends without the user's answer stays
    /// there to say so.
    @Published private(set) var current: PendingRequest?
    /// Hides the requests while the app is in the app switcher or leaving.
    @Published private(set) var covered = false
    /// The approval screen's own window, if it has one.
    @Published private var window: UIWindow?

    private let app: AppModel
    private var queued: AnyCancellable?
    private var phase = ScenePhase.active
    private var waiting: [PendingRequest] = []
    /// Requests that do not open by themselves any more.
    private var seen = Set<UInt64>()
    /// Still needed while its screen slides away.
    private var last: PendingRequest?

    init(app: AppModel) {
        self.app = app
        queued = app.broker.$queue
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.update($0) }
    }

    private func update(_ queue: [PendingRequest]) {
        waiting = queue
        if let current, current.over == nil, !queue.contains(where: { $0 === current }) {
            // The user has answered it.
            close()
        }
        if current == nil || current?.over != nil, let next = queue.first(where: { !seen.contains($0.id) }) {
            show(next)
        }
        seen.formIntersection(queue.map(\.id))
    }

    private func show(_ p: PendingRequest) {
        seen.insert(p.id)
        current = p
        guard window == nil else { return }
        if sheetIsUp { openWindow() } else { tab = .requests }
    }

    private func close() {
        last = current
        current = nil
        guard let w = window else { return }
        w.isHidden = true
        window = nil
        // Hand the keyboard back to the app's own window.
        mainWindow?.makeKey()
    }

    /// The approval screen as the page on top of the list. Going back only
    /// closes it: the request keeps waiting, and no other one opens in its place.
    func path(inWindow: Bool) -> Binding<[UInt64]> {
        Binding {
            guard inWindow == (self.window != nil), let current = self.current else { return [] }
            return [current.id]
        } set: { path in
            guard inWindow == (self.window != nil) else { return }
            if let id = path.last {
                if let p = self.waiting.first(where: { $0.id == id }) { self.show(p) }
            } else {
                self.seen.formUnion(self.waiting.map(\.id))
                self.close()
            }
        }
    }

    func request(_ id: UInt64) -> PendingRequest? {
        [current, last].compactMap { $0 }.first { $0.id == id }
    }

    /// For a tapped notification.
    func showList() {
        if !sheetIsUp { tab = .requests }
    }

    func setPhase(_ phase: ScenePhase) {
        self.phase = phase
        updateCover()
    }

    /// The app may have gone to the app switcher behind a Face ID prompt. Not at
    /// once, as iOS calls the app active again only a little later.
    func promptClosed() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.updateCover() }
    }

    private func updateCover() {
        // Inactive is also what a Face ID prompt over the app causes; the
        // request stays visible behind the app's own prompts.
        let now = phase == .background || (phase == .inactive && !app.authenticating.busy)
        if covered != now { covered = now }
    }

    /// Whether something else hides the approval screen, which has no window of
    /// its own.
    var isUnderSheet: Bool { window == nil && sheetIsUp }

    private var scene: UIWindowScene? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState != .unattached }
    }

    private var mainWindow: UIWindow? {
        scene?.windows.first { $0.windowLevel == .normal && !$0.isHidden }
    }

    private var sheetIsUp: Bool {
        func presents(_ vc: UIViewController) -> Bool {
            if let sheet = vc.presentedViewController, !sheet.isBeingDismissed { return true }
            return vc.children.contains(where: presents)
        }
        return mainWindow?.rootViewController.map(presents) ?? false
    }

    private func openWindow() {
        guard let scene else { return }
        let w = UIWindow(windowScene: scene)
        w.windowLevel = .alert + 1
        window = w
        w.rootViewController = UIHostingController(rootView: RequestsView(app: app, inWindow: true))
        w.makeKeyAndVisible()
    }
}

/// The requests waiting for the user, then those that are over.
struct RequestsView: View {
    let app: AppModel
    /// See `Approvals`.
    let inWindow: Bool
    @ObservedObject private var approvals: Approvals
    @ObservedObject private var broker: RequestBroker
    @ObservedObject private var history: RequestHistory
    @ObservedObject private var node: NodeController
    @ObservedObject private var search: RequestSearch

    init(app: AppModel, inWindow: Bool) {
        self.app = app
        self.inWindow = inWindow
        approvals = app.approvals
        broker = app.broker
        history = app.history
        node = app.node
        search = app.search
    }

    var body: some View {
        NavigationStack(path: approvals.path(inWindow: inWindow)) {
            List {
                Section("Waiting") {
                    if broker.queue.isEmpty { nothingWaiting }
                    ForEach(broker.queue) { p in
                        NavigationLink(value: p.id) { WaitingRow(pending: p) }
                    }
                }
                Section("History") {
                    if history.all.isEmpty {
                        Text("No requests yet.").foregroundStyle(.secondary)
                    }
                    ForEach(history.all) { HistoryRow(entry: $0) }
                }
            }
            .navigationTitle("Requests")
            .toolbar {
                if !history.all.isEmpty {
                    Button("Clear history") { history.clear() }
                }
            }
            .navigationDestination(for: UInt64.self) { id in
                // Looked up by id, so the screen never turns into another request's.
                if let p = approvals.request(id) {
                    ApprovalView(app: app, approvals: approvals, pending: p).id(id)
                }
            }
        }
        .overlay {
            if approvals.covered {
                ZStack {
                    Color(.systemBackground).ignoresSafeArea()
                    Image(systemName: "lock.shield").font(.largeTitle).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var nothingWaiting: some View {
        if case let .failed(error) = node.state {
            Text("Hosts cannot reach phonetpm: \(error)").foregroundStyle(.red)
        } else if search.looking {
            HStack(spacing: 8) {
                ProgressView()
                Text("Looking for requests…")
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text("No request is waiting.")
                Text("If you came from a notification, its request has expired. Start the login or decryption again.")
                    .font(.footnote)
            }
            .foregroundStyle(.secondary)
        }
    }
}

private struct WaitingRow: View {
    @ObservedObject var pending: PendingRequest

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(pending.action).font(.headline)
            Text(pending.keyLabel.map { "Key \($0) · \(pending.host)" } ?? pending.host)
            if let d = pending.description { Text("Description from host: \(d)") }
            if pending.disconnected {
                Text("Connection lost, waiting for the host").font(.caption)
            } else {
                TimelineView(.periodic(from: .now, by: 1)) { now in
                    let left = max(Int(pending.hostGivesUp.timeIntervalSince(now.date)), 0)
                    Text(String(format: "Up to %ld:%02ld left", left / 60, left % 60)).font(.caption)
                }
            }
        }
    }
}

private struct HistoryRow: View {
    let entry: HistoryEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(entry.action)
                Spacer()
                Text(entry.outcome.label).foregroundStyle(color)
            }
            .font(.headline)
            let host = hostLabel(entry.hostName, entry.peerId)
            let key = sanitizeText(entry.keyLabel, maxChars: maxNameChars)
            Text(key.isEmpty ? host : "Key \(key) · \(host)")
            if let d = entry.description {
                Text("Description from host: \(sanitizeText(d, maxChars: maxDescriptionChars))")
            }
            if let r = entry.reason { Text(r) }
            Text(entry.at.formatted(date: .abbreviated, time: .standard)).font(.caption)
        }
    }

    private var color: Color {
        switch entry.outcome {
        case .approved: return .green
        case .timedOut: return .orange
        case .denied, .failed: return .red
        }
    }
}

// MARK: - Home

struct HomeView: View {
    let app: AppModel
    @ObservedObject var node: NodeController
    @ObservedObject var push: PushSettings
    /// What the user is typing; applied on submit, and only if valid.
    @State private var serverDraft: String?
    @State private var serverInvalid = false

    private var endpointId: String { app.identity?.endpointId ?? "" }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Node", value: statusText)
                } footer: {
                    Text("The node runs while phonetpm is open. Hosts wake it with an ntfy push: tap the notification to open phonetpm, then approve.")
                }

                Section("Endpoint id") {
                    Text(endpointId)
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                    Button("Copy") { UIPasteboard.general.string = endpointId }
                }

                Section {
                    Text("phonetpm pair \(endpointId)")
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                } header: {
                    Text("Pairing")
                } footer: {
                    Text("Tap Pair new host in the Hosts tab, then run this on the host.")
                }

                Section {
                    TextField("Server", text: Binding(
                        get: { serverDraft ?? push.server },
                        set: { serverDraft = $0 }
                    ))
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .onSubmit {
                        guard let draft = serverDraft else { return }
                        serverInvalid = !push.setServer(draft)
                        if !serverInvalid { serverDraft = nil }
                    }
                    LabeledContent("Topic") {
                        Text(push.topic)
                            .font(.system(.footnote, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    Button("Copy topic") { UIPasteboard.general.string = push.topic }
                    Button("New topic", role: .destructive) { push.regenerateTopic() }
                    if serverInvalid {
                        Text("The server must be an https URL. Hosts still use \(push.server).")
                            .foregroundStyle(.red)
                    }
                } header: {
                    Text("Wake-up via ntfy")
                } footer: {
                    Text("In the ntfy app, subscribe to this topic on this server. Hosts learn the topic when they pair or next connect; after changing it, open phonetpm while each host connects once. On a public server the topic name is the password, so keep it secret.")
                }
            }
            .navigationTitle("phonetpm")
        }
    }

    private var statusText: String {
        switch node.state {
        case .stopped: return "Stopped"
        case .starting: return "Starting…"
        case .running: return "Listening"
        case let .failed(e): return "Error: \(e)"
        }
    }
}

// MARK: - Keys

struct KeysView: View {
    let app: AppModel
    @ObservedObject var keys: KeyStore
    @State private var showCreate = false
    @State private var toDelete: KeyMeta?
    @State private var toRename: KeyMeta?
    @State private var newLabel = ""
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                if keys.all.isEmpty {
                    Text("No keys yet. Tap + to create one.").foregroundStyle(.secondary)
                }
                ForEach(keys.all) { key in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(sanitizeText(key.label, maxChars: maxNameChars)).font(.headline)
                            Spacer()
                            Text(key.kind == .ssh ? "SSH" : "age")
                                .font(.caption)
                                .padding(.horizontal, 6)
                                .background(Capsule().stroke(.secondary))
                        }
                        Text(key.fingerprint)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .contextMenu {
                        Button {
                            newLabel = sanitizeText(key.label, maxChars: maxNameChars)
                            toRename = key
                        } label: { Label("Rename", systemImage: "pencil") }
                        Button {
                            UIPasteboard.general.string = KeyStore.publicKeyText(key)
                        } label: { Label("Copy public key", systemImage: "doc.on.doc") }
                        Button(role: .destructive) { toDelete = key } label: { Label("Delete", systemImage: "trash") }
                    }
                    .swipeActions {
                        Button("Delete", role: .destructive) { toDelete = key }
                    }
                }
            }
            .navigationTitle("Keys")
            .toolbar {
                Button { showCreate = true } label: { Image(systemName: "plus") }
            }
            .sheet(isPresented: $showCreate) {
                CreateKeyView(keys: keys) { label, kind in
                    showCreate = false
                    DispatchQueue.global(qos: .userInitiated).async {
                        do {
                            _ = try app.keys.create(label: label, kind: kind)
                        } catch {
                            DispatchQueue.main.async { self.error = "Create failed: \(error)" }
                        }
                    }
                }
            }
            .confirmationDialog(
                "Delete key?",
                isPresented: Binding(get: { toDelete != nil }, set: { if !$0 { toDelete = nil } }),
                titleVisibility: .visible,
                presenting: toDelete
            ) { key in
                Button("Delete", role: .destructive) {
                    do { try app.keys.delete(key.id) } catch { self.error = "Delete failed: \(error)" }
                }
            } message: { key in
                Text("\(sanitizeText(key.label, maxChars: maxNameChars)) will be removed from this phone. Hosts using it will lose access.")
            }
            .alert(
                "Rename key",
                isPresented: Binding(get: { toRename != nil }, set: { if !$0 { toRename = nil } }),
                presenting: toRename
            ) { key in
                TextField("Name", text: $newLabel)
                Button("Rename") {
                    do { try keys.rename(key.id, label: newLabel) } catch { self.error = "Rename failed: \(error)" }
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Only the name changes. Hosts see it when they next connect.")
            }
            .alert(
                error ?? "",
                isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })
            ) {
                Button("OK", role: .cancel) {}
            }
        }
    }
}

struct CreateKeyView: View {
    let keys: KeyStore
    let onCreate: (String, KeyMeta.Kind) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var label = ""
    @State private var kind: KeyMeta.Kind = .ssh

    var body: some View {
        NavigationStack {
            Form {
                TextField("Label", text: $label)
                Picker("Kind", selection: $kind) {
                    Text("SSH").tag(KeyMeta.Kind.ssh)
                    Text("age").tag(KeyMeta.Kind.age)
                }
                .pickerStyle(.segmented)
                if let problem, !clean.isEmpty {
                    Text("This name does not work: \(problem.description).").foregroundStyle(.red)
                }
            }
            .navigationTitle("New key")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") { onCreate(clean, kind) }.disabled(problem != nil)
                }
            }
        }
    }

    private var clean: String { sanitizeText(label, maxChars: maxNameChars) }
    private var problem: KeyStore.Failure? { keys.problem(label: label, kind: kind) }
}

// MARK: - Hosts

struct HostsView: View {
    let app: AppModel
    @ObservedObject var hosts: PairedHosts
    @ObservedObject var window: PairingWindow
    @State private var toRemove: PairedHost?
    @State private var toRename: PairedHost?
    @State private var newName = ""
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                Section { pairingSection }
                Section {
                    if hosts.all.isEmpty {
                        Text("No paired hosts.").foregroundStyle(.secondary)
                    }
                    ForEach(hosts.all) { host in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(sanitizeText(host.hostName, maxChars: maxNameChars)).font(.headline)
                            Text(host.peerId)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Text("Paired \(host.pairedAt.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption)
                        }
                        .swipeActions {
                            Button("Remove", role: .destructive) { toRemove = host }
                            Button("Rename") {
                                newName = sanitizeText(host.hostName, maxChars: maxNameChars)
                                toRename = host
                            }
                        }
                    }
                }
            }
            .navigationTitle("Hosts")
            .confirmationDialog(
                "Remove host?",
                isPresented: Binding(get: { toRemove != nil }, set: { if !$0 { toRemove = nil } }),
                titleVisibility: .visible,
                presenting: toRemove
            ) { host in
                Button("Remove", role: .destructive) {
                    do { try app.removeHost(host.peerId) } catch { self.error = "\(error)" }
                }
            } message: { host in
                Text("\(sanitizeText(host.hostName, maxChars: maxNameChars)) will need to pair again. Its pending requests are denied.")
            }
            // Display-only: the new name shows in prompts and history; the host keeps its own.
            .alert(
                "Rename host",
                isPresented: Binding(get: { toRename != nil }, set: { if !$0 { toRename = nil } }),
                presenting: toRename
            ) { host in
                TextField("Name", text: $newName)
                Button("Rename") {
                    let clean = sanitizeText(newName, maxChars: maxNameChars)
                    guard !clean.isEmpty else { return }
                    do { try app.hosts.rename(peerId: host.peerId, hostName: clean) } catch { self.error = "\(error)" }
                }
                Button("Cancel", role: .cancel) {}
            }
            .alert(
                error ?? "",
                isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })
            ) {
                Button("OK", role: .cancel) {}
            }
        }
    }

    /// "Pair new host" button, or the open pairing window with its countdown.
    @ViewBuilder
    private var pairingSection: some View {
        if window.closesAt != nil {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let left = Int(window.remaining.rounded(.up))
                if left > 0 {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(String(format: "Pairing open, %ld:%02ld left", left / 60, left % 60))
                            .font(.headline)
                        Text("On the new host, run:")
                        Text("phonetpm pair \(app.identity?.endpointId ?? "")")
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                        Button("Close") { window.close() }
                    }
                } else {
                    openButton
                }
            }
        } else {
            openButton
        }
    }

    private var openButton: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button("Pair new host") {
                window.open()
                app.node.start()
            }
            Text("Hosts can ask to pair only within 2 minutes after you tap this.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Approval

/// The only place to approve or deny a request. Pairing: Approve asks for Face ID
/// or the passcode. Signing and ECDH: an explicit Approve tap, then the
/// Secure Enclave's own Face ID / Touch ID prompt for that one operation.
struct ApprovalView: View {
    let app: AppModel
    @ObservedObject var approvals: Approvals
    @ObservedObject var pending: PendingRequest
    @ObservedObject private var hosts: PairedHosts
    @State private var working = false
    /// The buttons ignore taps until the request has been on screen for a
    /// moment, so a tap meant for what was there before does nothing.
    @State private var armed = false

    init(app: AppModel, approvals: Approvals, pending: PendingRequest) {
        self.app = app
        _approvals = ObservedObject(wrappedValue: approvals)
        _pending = ObservedObject(wrappedValue: pending)
        _hosts = ObservedObject(wrappedValue: app.hosts)
    }

    var body: some View {
        // The buttons sit mid-screen, away from where the tab bar was.
        VStack(spacing: 16) {
            Spacer()
            if pending.isPair { pairBody } else { cryptoBody }
            if let over = pending.over {
                Text("Not approved").font(.headline)
                Text(over)
            } else if working {
                ProgressView()
            } else {
                if pending.disconnected {
                    Text("The connection to the host was lost. Waiting for it to ask again…")
                        .foregroundStyle(.secondary)
                }
                if let problem = pending.problem {
                    Text(problem).foregroundStyle(.red)
                }
                HStack(spacing: 16) {
                    Button("Deny", role: .cancel) { pending.complete(.denied) }
                        .buttonStyle(.bordered)
                        .disabled(!armed)
                    Button("Approve") { approve() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!armed || pending.disconnected)
                }
                .controlSize(.large)
                .padding(.top, 16)
            }
            Spacer()
        }
        .padding(24)
        .multilineTextAlignment(.center)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        // Each time the request is shown, also when the privacy cover goes, and
        // after Face ID, so that a tap meant for its prompt does nothing.
        .task(id: approvals.covered || working) {
            armed = false
            guard !approvals.covered, !working else { return }
            // An alert may still come up over it, such as for a key that could
            // not be created. Then the second starts anew once that is gone.
            var shown = 0
            while (try? await Task.sleep(for: .milliseconds(100))) != nil {
                shown = approvals.isUnderSheet ? 0 : shown + 1
                if armed != (shown >= 10) { armed.toggle() }
            }
        }
    }

    private var pairBody: some View {
        VStack(spacing: 12) {
            Text("Pair new host?").font(.title2)
            Text(pending.hostName).font(.title).bold()
            if hosts.all.contains(where: { sanitizeText($0.hostName, maxChars: maxNameChars) == pending.hostName }) {
                Text("A paired host already has this name. Check the id.")
                    .foregroundStyle(.red)
            }
            Text("Host id").font(.caption)
            Text(pending.peerId)
                .font(.system(.footnote, design: .monospaced))
            Text("Approve only if this matches the \"this host:\" line that phonetpm pair printed.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var cryptoBody: some View {
        VStack(spacing: 12) {
            Text(pending.action).font(.title2)
            Text(pending.host)
            Text("Key").font(.caption)
            Text(pending.keyLabel ?? "").font(.title).bold()
            if let d = pending.description {
                Text("Description from host").font(.caption)
                Text(d)
            }
        }
    }

    private func approve() {
        guard armed, !working else { return }
        working = true
        pending.problem = nil
        if pending.isPair {
            Task { @MainActor in
                await app.approvePair(pending)
                working = false
                approvals.promptClosed()
            }
        } else {
            let p = pending
            DispatchQueue.global(qos: .userInitiated).async {
                app.approveCrypto(p)
                DispatchQueue.main.async {
                    working = false
                    approvals.promptClosed()
                }
            }
        }
    }
}
