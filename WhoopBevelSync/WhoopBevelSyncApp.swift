import SwiftUI

@main
struct WhoopBevelSyncApp: App {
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
                        coordinator.health.refreshAuthStatus()
                        Task {
                            await coordinator.flushLiveToHealth()
                            let lastFull = coordinator.health.lastFullWriteAt
                            if lastFull == nil || Date().timeIntervalSince(lastFull!) > 15 * 60 {
                                await coordinator.rescoreAndSyncFull(days: 3)
                            }
                        }
                    case .background:
                        coordinator.scheduleBackgroundTasks()
                        Task { await coordinator.flushLiveToHealth() }
                    default:
                        break
                    }
                }
        }
    }
}
