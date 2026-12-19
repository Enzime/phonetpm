import Combine
import SwiftUI
import UIKit

// MARK: - Tabs

struct ContentView: View {
    let app: AppModel

    var body: some View {
        TabView {
            HomeView(app: app, node: app.node, push: app.push)
                .tabItem { Label("Home", systemImage: "house") }
            KeysView(app: app, keys: app.keys)
                .tabItem { Label("Keys", systemImage: "key") }
            HostsView(app: app, hosts: app.hosts, window: app.window)
                .tabItem { Label("Hosts", systemImage: "desktopcomputer") }
            HistoryView(history: app.history)
                .tabItem { Label("History", systemImage: "clock") }
        }
    }
}

// MARK: - Approval window

/// Shows the approval screen in a window of its own above the app's, while
/// requests are queued. A sheet or full-screen cover would not appear while
/// another sheet (say, New key) is up, and the request would time out unseen.
/// Main thread only.
final class ApprovalWindow: ObservableObject {
    private let app: AppModel
    private var window: UIWindow?
    private var queued: AnyCancellable?
    /// Hides the request while the app is in the app switcher or leaving.
    @Published private(set) var covered = false

    init(app: AppModel) {
        self.app = app
        queued = app.broker.$queue
            .receive(on: DispatchQueue.main)
            .sink { [weak self] queue in self?.show(!queue.isEmpty) }
    }

    /// Called when the app becomes active: a request may have come in
    /// before there was a scene to show it in.
    func refresh() {
        show(!app.broker.queue.isEmpty)
    }

    func setPhase(_ phase: ScenePhase) {
        // Inactive is also what a Face ID prompt over the app causes; the
        // request stays visible behind the app's own prompts.
        covered = phase == .background || (phase == .inactive && !app.authenticating.busy)
    }

    private func show(_ visible: Bool) {
        if visible, window == nil {
            guard let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState != .unattached })
            else { return }
            let w = UIWindow(windowScene: scene)
            w.windowLevel = .alert + 1
            w.rootViewController = UIHostingController(rootView: ApprovalHost(app: app, approvals: self, broker: app.broker))
            w.makeKeyAndVisible()
            window = w
        } else if !visible, let w = window {
            w.isHidden = true
            // Hand the keyboard back to the app's own window.
            w.windowScene?.windows.first { $0 !== w && !$0.isHidden }?.makeKey()
            window = nil
        }
    }
}

/// The queue head, or a blank cover while the app is in the background.
private struct ApprovalHost: View {
    let app: AppModel
    @ObservedObject var approvals: ApprovalWindow
    @ObservedObject var broker: RequestBroker

    var body: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()
            if approvals.covered {
                Image(systemName: "lock.shield").font(.largeTitle).foregroundStyle(.secondary)
            } else if let head = broker.queue.first {
                // A new head gets a fresh view (and a fresh `working` flag).
                ApprovalView(app: app, pending: head).id(head.id)
            }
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
                CreateKeyView { label, kind in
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
                error ?? "",
                isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })
            ) {
                Button("OK", role: .cancel) {}
            }
        }
    }
}

struct CreateKeyView: View {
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
            }
            .navigationTitle("New key")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") { onCreate(clean, kind) }.disabled(clean.isEmpty)
                }
            }
        }
    }

    private var clean: String { sanitizeText(label, maxChars: maxNameChars) }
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

// MARK: - History

struct HistoryView: View {
    @ObservedObject var history: RequestHistory

    var body: some View {
        NavigationStack {
            List {
                if history.all.isEmpty {
                    Text("No requests yet.").foregroundStyle(.secondary)
                }
                ForEach(history.all) { e in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(e.action) — \(e.outcome.label)")
                            .font(.headline)
                            .foregroundStyle(e.outcome == .approved ? Color.primary : Color.red)
                        let host = hostLabel(e.hostName, e.peerId)
                        let key = sanitizeText(e.keyLabel, maxChars: maxNameChars)
                        Text(key.isEmpty ? host : "Key \(key) · \(host)")
                        if let d = e.description {
                            Text("Description from host: \(sanitizeText(d, maxChars: maxDescriptionChars))")
                        }
                        Text(e.at.formatted(date: .abbreviated, time: .standard)).font(.caption)
                    }
                }
            }
            .navigationTitle("History")
            .toolbar {
                if !history.all.isEmpty {
                    Button("Clear") { history.clear() }
                }
            }
        }
    }
}

// MARK: - Approval

/// Full-screen approval for the queue head. Pairing: Approve asks for Face ID
/// or the passcode. Signing and ECDH: an explicit Approve tap, then the
/// Secure Enclave's own Face ID / Touch ID prompt for that one operation.
struct ApprovalView: View {
    let app: AppModel
    let pending: PendingRequest
    @ObservedObject private var hosts: PairedHosts
    @State private var working = false
    /// Approve ignores taps until the request has been on screen for a
    /// moment, so a tap meant for the app underneath cannot approve it.
    @State private var armed = false

    init(app: AppModel, pending: PendingRequest) {
        self.app = app
        self.pending = pending
        _hosts = ObservedObject(wrappedValue: app.hosts)
    }

    var body: some View {
        // The buttons sit mid-screen, away from where the tab bar was.
        VStack(spacing: 16) {
            Spacer()
            if pending.isPair { pairBody } else { cryptoBody }
            if working {
                ProgressView()
            } else {
                HStack(spacing: 16) {
                    Button("Deny", role: .cancel) { pending.complete(.denied) }
                        .buttonStyle(.bordered)
                    Button("Approve") { approve() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!armed)
                }
                .controlSize(.large)
                .padding(.top, 16)
            }
            Spacer()
        }
        .padding(24)
        .multilineTextAlignment(.center)
        // Runs again for a new request and whenever the app comes back to the
        // foreground, since the view is rebuilt after the privacy cover.
        .task {
            try? await Task.sleep(for: .seconds(1))
            armed = true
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
        working = true
        if pending.isPair {
            Task { @MainActor in
                await app.approvePair(pending)
                working = false
            }
        } else {
            let p = pending
            DispatchQueue.global(qos: .userInitiated).async {
                app.approveCrypto(p)
                DispatchQueue.main.async { working = false }
            }
        }
    }
}
