import Foundation
import os

/// Abstraction over `NSUbiquitousKeyValueStore` for deterministic unit testing.
@MainActor
public protocol KeyValueSyncBacking: AnyObject {
    func data(forKey key: String) -> Data?
    func string(forKey key: String) -> String?
    func set(_ data: Data?, forKey key: String)
    func set(_ string: String?, forKey key: String)
    @discardableResult func synchronize() -> Bool
}

@MainActor
public final class UbiquitousKVBacking: KeyValueSyncBacking {
    private let store: NSUbiquitousKeyValueStore

    public init(store: NSUbiquitousKeyValueStore = .default) {
        self.store = store
    }

    public func data(forKey key: String) -> Data? { store.data(forKey: key) }
    public func string(forKey key: String) -> String? { store.string(forKey: key) }
    public func set(_ data: Data?, forKey key: String) { store.set(data, forKey: key) }
    public func set(_ string: String?, forKey key: String) { store.set(string, forKey: key) }
    @discardableResult public func synchronize() -> Bool { store.synchronize() }
}

private final class KVObserverBox: @unchecked Sendable {
    var token: NSObjectProtocol?
    deinit {
        if let token {
            NotificationCenter.default.removeObserver(token)
        }
    }
}

/// Mirrors `ToolSettings` and `DockEdge` across the user's Apple devices via `NSUbiquitousKeyValueStore`.
/// Per-notebook scroll/zoom positions stay device-local in `UserDefaults`.
@MainActor
public final class PreferencesSyncController {
    private static let logger = Logger(subsystem: "com.tobygodat.notator", category: "PreferencesSync")
    public static let toolsKey = "notator.tools.v1"
    public static let dockKey = "notator.dockEdge"

    private let backing: any KeyValueSyncBacking
    private let observerBox = KVObserverBox()
    public var onRemoteUpdate: ((ToolSettings?, DockEdge?) -> Void)?

    public init(
        backing: (any KeyValueSyncBacking)? = nil,
        observeSystemNotifications: Bool = true
    ) {
        self.backing = backing ?? UbiquitousKVBacking()
        if observeSystemNotifications && ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            observerBox.token = NotificationCenter.default.addObserver(
                forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                object: NSUbiquitousKeyValueStore.default,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.pullRemotePreferences()
                }
            }
            _ = self.backing.synchronize()
        }
    }

    public func pushToolSettings(_ settings: ToolSettings) {
        guard let data = try? PropertyListEncoder().encode(settings) else { return }
        backing.set(data, forKey: Self.toolsKey)
        _ = backing.synchronize()
    }

    public func pushDockEdge(_ edge: DockEdge) {
        backing.set(edge.rawValue, forKey: Self.dockKey)
        _ = backing.synchronize()
    }

    public func pullRemotePreferences() {
        let remoteTools: ToolSettings? = if let data = backing.data(forKey: Self.toolsKey) {
            try? PropertyListDecoder().decode(ToolSettings.self, from: data)
        } else {
            nil
        }
        let remoteDock: DockEdge? = if let raw = backing.string(forKey: Self.dockKey) {
            DockEdge(rawValue: raw)
        } else {
            nil
        }
        guard remoteTools != nil || remoteDock != nil else { return }
        Self.logger.debug("Applying remote iCloud KV preferences")
        onRemoteUpdate?(remoteTools, remoteDock)
    }
}
