import SwiftUI

@main
struct PhonetpmApp: App {
    @Environment(\.scenePhase) private var scenePhase
    private let app = AppModel.shared
    /// The app was not just covered by, say, Control Center.
    @State private var opened = true

    var body: some Scene {
        WindowGroup {
            if let error = app.setupError {
                Text("phonetpm could not set itself up and will not start: \(error)\n\nFree some storage if the phone is full, then close phonetpm in the app switcher and open it again.")
                    .padding(24)
            } else {
                ContentView(app: app, approvals: app.approvals, broker: app.broker)
                    // phonetpm://wake from the ntfy notification: the host
                    // keeps retrying the connection while the node starts.
                    .onOpenURL { _ in
                        app.node.start()
                        app.search.begin()
                        app.approvals.showList()
                    }
                    .onAppear {
                        app.notifier.authorize()
                        // On a cold launch the first scene phase change may
                        // come before this view exists.
                        app.node.start()
                    }
            }
        }
        .onChange(of: scenePhase) { phase in
            app.approvals.setPhase(phase)
            switch phase {
            case .active:
                app.notifier.isForeground = true
                app.notifier.clear()
                app.node.start()
                if opened { app.search.begin() }
                opened = false
            case .background:
                opened = true
                app.notifier.isForeground = false
                app.node.enterBackground()
            default:
                // .inactive: Face ID sheets, Control Center, the app switcher.
                // Keep serving; the Face ID prompt may be what made it inactive.
                break
            }
        }
    }
}
