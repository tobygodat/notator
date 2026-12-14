import SwiftUI

@main
public struct NotatorApplication: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var store = NotatorStore()

    public init() {}

    public var body: some Scene {
        WindowGroup {
            RootWorkspaceView(store: store)
                .onChange(of: scenePhase) { _, newPhase in
                    if newPhase == .background { store.agentShare?.pause() }
                    if newPhase == .active { store.agentShare?.resume() }
                    if newPhase == .background && store.isBenchmarkRunning { store.cancelBenchmark() }
                    if newPhase != .active {
                        store.saveWorkspacePreferences()
                        store.flushPendingPageSave(force: true)
                    }
                }
        }
    }
}
