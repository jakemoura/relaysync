import SwiftUI

@main
struct RelaySyncApp: App {
    @StateObject private var coordinator: SyncCoordinator
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let coord = SyncCoordinator()
        coord.registerBackgroundTasks()
        _coordinator = StateObject(wrappedValue: coord)
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(coordinator)
                .preferredColorScheme(.dark)
                .onOpenURL { url in
                    coordinator.handleIncomingURL(url)
                }
                .onChange(of: scenePhase) { _, newPhase in
                    switch newPhase {
                    case .active:
                        coordinator.ble.recordAppState(active: true)
                        Task { await coordinator.resumeSync() }
                    case .background:
                        coordinator.ble.recordAppState(active: false)
                        coordinator.scheduleBackgroundTasks()
                        Task { await coordinator.flushLiveToHealth() }
                    default:
                        break
                    }
                }
        }
    }
}
