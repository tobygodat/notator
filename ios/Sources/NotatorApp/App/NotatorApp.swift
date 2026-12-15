import SwiftUI

private struct NotatorWindowSceneView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State var store: NotatorStore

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

#if NOTATOR_PEN_PREVIEW
// Observe Pencil movement before view dispatch without consuming or modifying events.
@main
enum PreviewEntryPoint {
    @MainActor static func main() {
        _ = UIApplicationMain(
            CommandLine.argc, CommandLine.unsafeArgv,
            NSStringFromClass(PenPreviewApplication.self), NSStringFromClass(PreviewAppDelegate.self)
        )
    }
}

final class PenPreviewApplication: UIApplication {
    static weak var activeCanvas: MetalInkCanvasUIView?

    override func sendEvent(_ event: UIEvent) {
        guard event.type == .touches, let canvas = Self.activeCanvas else {
            super.sendEvent(event)
            return
        }
        canvas.previewPencilMovement()
        super.sendEvent(event)
    }
}

final class PreviewAppDelegate: UIResponder, UIApplicationDelegate {
    func application(
        _ application: UIApplication, configurationForConnecting session: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = PreviewSceneDelegate.self
        return configuration
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        // Saved SwiftUI sessions bypass configurationForConnecting. Their old
        // delegate needs an AppGraph for state restoration that UIKit no longer owns.
        NotificationCenter.default.addObserver(
            self, selector: #selector(connect), name: UIScene.willConnectNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(connect), name: UIScene.didActivateNotification, object: nil
        )
        return true
    }

    @objc private func connect(_ notification: Notification) {
        guard let scene = notification.object as? UIWindowScene,
              scene.session.role == .windowApplication, !(scene.delegate is PreviewSceneDelegate) else { return }
        let delegate = PreviewSceneDelegate()
        scene.delegate = delegate
        delegate.connect(to: scene)
    }
}

final class PreviewSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        connect(to: scene)
    }

    func connect(to scene: UIWindowScene) {
        guard window == nil else { return }
        window = makeWorkspaceWindow(in: scene)
    }
}

// A UIKit-hosted workspace has no SwiftUI WindowGroup to supply its scene phase.
// Scope transitions to the owning window so another active window cannot unmask a sample.
@MainActor
@Observable
final class WorkspaceScenePhase: NSObject {
    private(set) var phase: ScenePhase

    init(scene: UIScene, center: NotificationCenter = .default) {
        switch scene.activationState {
        case .foregroundActive: phase = .active
        case .background: phase = .background
        default: phase = .inactive
        }
        super.init()
        center.addObserver(self, selector: #selector(activate), name: UIScene.didActivateNotification, object: scene)
        center.addObserver(self, selector: #selector(deactivate), name: UIScene.willDeactivateNotification, object: scene)
        center.addObserver(self, selector: #selector(background), name: UIScene.didEnterBackgroundNotification, object: scene)
    }

    @objc private func activate() { phase = .active }
    @objc private func deactivate() { phase = .inactive }
    @objc private func background() { phase = .background }
}

struct HostedWorkspace: View {
    let lifecycle: WorkspaceScenePhase
    let store: NotatorStore

    var body: some View {
        NotatorWindowSceneView(store: store)
            .environment(\.scenePhase, lifecycle.phase)
    }
}

@MainActor
private func makeWorkspaceWindow(in scene: UIWindowScene) -> UIWindow {
    let window = UIWindow(windowScene: scene)
    let view = HostedWorkspace(lifecycle: WorkspaceScenePhase(scene: scene), store: NotatorStore())
    window.rootViewController = UIHostingController(rootView: view)
    window.makeKeyAndVisible()
    return window
}
#else
@main
public struct NotatorApplication: App {
    public init() {}

    public var body: some Scene {
        WindowGroup {
            NotatorWindowSceneView(store: NotatorStore())
        }
    }
}
#endif
