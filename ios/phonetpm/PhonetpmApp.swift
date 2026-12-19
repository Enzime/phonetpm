import SwiftUI

@main
struct PhonetpmApp: App {
    @Environment(\.scenePhase) private var scenePhase
    private let app = AppModel.shared

    var body: some Scene {
        WindowGroup {
            ContentView(app: app)
                // phonetpm://wake from the ntfy notification: the host keeps
                // retrying the connection while the node starts.
                .onOpenURL { _ in app.node.start() }
                .onAppear {
                    app.notifier.authorize()
                    // On a cold launch the first scene phase change may come
                    // before this view exists.
                    app.node.start()
                    app.approvals.refresh()
                }
        }
        .onChange(of: scenePhase) { phase in
            app.approvals.setPhase(phase)
            switch phase {
            case .active:
                app.notifier.isForeground = true
                app.notifier.clear()
                app.node.start()
                app.approvals.refresh()
            case .background:
                app.notifier.isForeground = false
                app.node.enterBackground()
            default:
                // .inactive: Face ID sheets, Control Center, the app switcher.
                // Keep serving; the approval sheet may be what made it inactive.
                break
            }
        }
    }
}
