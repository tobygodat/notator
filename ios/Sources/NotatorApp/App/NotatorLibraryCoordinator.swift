import Foundation
import os
#if canImport(UIKit)
import UIKit
#endif

/// App-wide `@MainActor` coordinator shared across iPadOS windows (`UIApplicationSupportsMultipleScenes`).
///
/// Serializes cross-window library refreshes, active-page reloads after sibling saves,
/// background-task protected WAL checkpointing, orphaned PDF garbage collection, and
/// coordinated close/reopen during atomic library backup restores.
@MainActor
public final class NotatorLibraryCoordinator {
    private static let logger = Logger(subsystem: "com.tobygodat.notator", category: "LibraryCoordinator")

    public static let shared = NotatorLibraryCoordinator(pdfStore: .shared)

    private struct WeakStore {
        weak var value: NotatorStore?
    }

    public let cloudSync: CloudKitSyncCoordinator
    private let pdfStore: PDFDocumentStore?
    private var storesByDatabasePath: [String: [WeakStore]] = [:]

    public init(pdfStore: PDFDocumentStore? = nil) {
        self.pdfStore = pdfStore
        self.cloudSync = CloudKitSyncCoordinator(pdfStore: pdfStore ?? .shared)
    }

    /// Registers a main (non-scratch) store so sibling windows sharing the same SQLite file stay coherent.
    public func register(_ store: NotatorStore) {
        guard !store.isScratchPaper else { return }
        let key = Self.databaseKey(for: store.bridge.databaseURL)
        var list = storesByDatabasePath[key, default: []].filter { $0.value != nil }
        let wasEmpty = list.isEmpty
        if !list.contains(where: { $0.value === store }) {
            list.append(WeakStore(value: store))
        }
        storesByDatabasePath[key] = list
        if wasEmpty {
            cloudSync.attach(bridge: store.bridge, libraryCoordinator: self)
        }
    }

    /// Removes a store from active tracking and fails over CloudKit's primary bridge to a
    /// surviving window if one exists.
    public func unregister(_ store: NotatorStore) {
        let dbURL = store.bridge.databaseURL
        let key = Self.databaseKey(for: dbURL)
        guard var list = storesByDatabasePath[key] else { return }
        list.removeAll { $0.value == nil || $0.value === store }
        if list.isEmpty {
            storesByDatabasePath.removeValue(forKey: key)
        } else {
            storesByDatabasePath[key] = list
        }
        cloudSync.rebindPrimaryBridgeIfNeeded(for: dbURL)
    }

    /// Returns the first live, ready bridge registered for `databaseURL` (used for primary-window failover).
    func firstReadyBridge(for databaseURL: URL) -> NotatorBridge? {
        stores(for: databaseURL).first(where: { $0.bridge.isReady })?.bridge
    }

    /// Returns all currently live stores attached to `databaseURL`.
    func stores(for databaseURL: URL) -> [NotatorStore] {
        let key = Self.databaseKey(for: databaseURL)
        let active = storesByDatabasePath[key, default: []].compactMap(\.value)
        if active.isEmpty {
            storesByDatabasePath.removeValue(forKey: key)
        } else {
            storesByDatabasePath[key] = active.map(WeakStore.init)
        }
        return active
    }

    /// Notifies sibling windows sharing the same database that library metadata changed.
    public func notifyLibraryDidChange(from source: NotatorStore) {
        for sibling in stores(for: source.bridge.databaseURL) where sibling !== source {
            sibling.handleSiblingLibraryChange()
        }
        cloudSync.notifyLocalChanges()
    }

    /// Notifies sibling windows sharing the same database that `pageId` was saved to SQLite.
    public func notifyPageDidSave(pageId: String, from source: NotatorStore) {
        for sibling in stores(for: source.bridge.databaseURL) where sibling !== source {
            sibling.handleSiblingPageSave(pageId: pageId)
        }
        cloudSync.notifyLocalChanges()
    }

    /// Deletes any PDF files in `pdfStore` not referenced by any page in `bridge`
    /// and clears their local_state in `pdf_assets` so deleted files are never queued for upload.
    @discardableResult
    public func pruneOrphanedPDFs(using bridge: NotatorBridge) -> Int {
        guard let pdfStore, let referenced = bridge.referencedPDFAssetIDs() else {
            return 0
        }
        let removedIds = pdfStore.pruneUnreferencedAssetIDs(keeping: referenced)
        for assetId in removedIds {
            _ = bridge.setPDFAssetLocalState(assetId: assetId, localState: 0)
        }
        if !removedIds.isEmpty {
            Self.logger.info("Pruned \(removedIds.count, privacy: .public) orphaned PDF asset(s)")
        }
        return removedIds.count
    }

    /// Flushes all registered stores (and open scratch papers) for `databaseURL` and truncates
    /// the SQLite WAL under an iOS background task assertion so sudden suspension or backups
    /// observe a clean database file.
    @discardableResult
    public func flushAndCheckpointWithBackgroundTask(for databaseURL: URL) -> Bool {
        #if canImport(UIKit)
        var taskId: UIBackgroundTaskIdentifier = .invalid
        let application = UIApplication.shared
        taskId = application.beginBackgroundTask(withName: "NotatorDurableSave") {
            if taskId != .invalid {
                application.endBackgroundTask(taskId)
                taskId = .invalid
            }
        }
        defer {
            if taskId != .invalid {
                application.endBackgroundTask(taskId)
                taskId = .invalid
            }
        }
        #endif

        let activeStores = stores(for: databaseURL)
        guard !activeStores.isEmpty else { return true }

        var allSucceeded = true
        for store in activeStores {
            store.saveWorkspacePreferences()
            store.flushPendingPageSave(force: true)
            if store.lastSaveError != nil {
                allSucceeded = false
            }
            if let scratch = store.scratchPaper {
                scratch.saveWorkspacePreferences()
                scratch.flushPendingPageSave(force: true)
                if scratch.lastSaveError != nil || !store.mirrorOpenScratchPaperToMainDB() {
                    allSucceeded = false
                }
                if !scratch.bridge.checkpointStorage() {
                    allSucceeded = false
                }
            }
        }

        if let primary = activeStores.first {
            cloudSync.enqueuePendingLocalChangesNow()
            if !primary.bridge.checkpointStorage() {
                allSucceeded = false
                Self.logger.error("WAL checkpoint failed: \(primary.bridge.lastError() ?? "unknown", privacy: .public)")
            }
        }
        return allSucceeded
    }

    /// Performs an atomic library mutation (such as backup restore) by suspending CloudKit,
    /// flushing and closing every open engine on `databaseURL`, executing `swapFiles`, then
    /// verifying every store reopens cleanly before restarting CloudKit under a fresh generation.
    func performCoordinatedDatabaseSwap(
        for databaseURL: URL,
        restartCloudSync: Bool = true,
        swapFiles: () throws -> Void,
        rollbackFiles: (() -> Void)? = nil
    ) throws {
        let activeStores = stores(for: databaseURL)
        cloudSync.suspendAndInvalidate()
        for store in activeStores {
            store.prepareForDatabaseSwap()
        }
        pdfStore?.purgeCache()

        var swapError: Error?
        do {
            try swapFiles()
        } catch {
            swapError = error
        }

        var allReopened = true
        for store in activeStores {
            if !store.recoverAfterDatabaseSwap() {
                allReopened = false
            }
        }

        if swapError == nil && !allReopened {
            // Reopening the restored DB failed: close, roll back files, and recover the original DB.
            for store in activeStores {
                store.bridge.close()
            }
            rollbackFiles?()
            for store in activeStores {
                _ = store.recoverAfterDatabaseSwap()
            }
            if restartCloudSync, let primary = activeStores.first, primary.bridge.isReady {
                cloudSync.restartAfterDatabaseSwap(bridge: primary.bridge, libraryCoordinator: self)
            }
            throw LibraryBackupError.restoreReopenFailed
        }

        if restartCloudSync, let primary = activeStores.first, primary.bridge.isReady {
            cloudSync.restartAfterDatabaseSwap(bridge: primary.bridge, libraryCoordinator: self)
        }

        if let swapError {
            throw swapError
        }
    }

    private static func databaseKey(for url: URL) -> String {
        url.standardizedFileURL.path
    }
}
