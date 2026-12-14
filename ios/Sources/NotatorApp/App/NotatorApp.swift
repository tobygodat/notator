import SwiftUI

private struct NotatorWindowSceneView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var store = NotatorStore()

    var body: some View {
        RootWorkspaceView(store: store)
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .background { store.agentShare?.pause() }
                if newPhase == .active { store.agentShare?.resume() }
                if newPhase == .background && store.isBenchmarkRunning { store.cancelBenchmark() }
                if newPhase == .active {
                    store.coordinator.cloudSync.fetchChangesOnForeground()
                } else if newPhase == .background {
                    store.handleSceneBackgrounding()
                } else if newPhase == .inactive {
                    store.saveWorkspacePreferences()
                    store.flushPendingPageSave(force: true)
                }
            }
    }
}

@main
public struct NotatorApplication: App {
    public init() {}

    public var body: some Scene {
        WindowGroup {
            NotatorWindowSceneView()
        }
    }
}
