import CloudKit
import CryptoKit
import Foundation
import Observation
import os

private final class SyncEngineDelegateAdapter: NSObject, CKSyncEngineDelegate, @unchecked Sendable {
    weak var owner: CloudKitSyncCoordinator?
    let generation: UInt64

    init(owner: CloudKitSyncCoordinator, generation: UInt64) {
        self.owner = owner
        self.generation = generation
    }

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        let gen = generation
        await MainActor.run { [weak self] in
            self?.owner?.handleSyncEvent(event, syncEngine: syncEngine, generation: gen)
        }
    }

    func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext,
        syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard let owner else { return nil }
        return await owner.buildNextRecordZoneChangeBatch(
            context: context,
            syncEngine: syncEngine,
            generation: generation
        )
    }
}

private final class AccountObserverBox: @unchecked Sendable {
    var token: NSObjectProtocol?
    deinit {
        if let token {
            NotificationCenter.default.removeObserver(token)
        }
    }
}

/// Manages CloudKit Private Database synchronization via iOS 17+ `CKSyncEngine`.
///
/// - Zero idle tax: no polling timers; pushes debounce 1.5s after local edits and pulls arrive
///   on foreground or via `CKSyncEngine`'s automatic silent database subscription.
/// - Crash-safe & active-stroke safe: incoming remote batches and downloaded PDFs are durably
///   staged to disk before change-token persistence; batches received mid-stroke wait until lift.
/// - Account-isolated & swap-safe: library ownership is pinned to an iCloud account fingerprint,
///   and a monotonic `syncGeneration` invalidates stale delegate callbacks across account changes
///   or backup restores.
@MainActor
@Observable
public final class CloudKitSyncCoordinator {
    private static let logger = Logger(subsystem: "com.tobygodat.notator", category: "CloudKitSync")
    public static let containerIdentifier = "iCloud.com.tobygodat.notator"
    private static let stateKey = "ck_sync_engine_state_v1"
    private static let accountFingerprintKey = "icloud_account_fingerprint_v1"

    public private(set) var status: CloudSyncStatus = .disabled

    @ObservationIgnored private weak var libraryCoordinator: NotatorLibraryCoordinator?
    @ObservationIgnored private weak var primaryBridge: NotatorBridge?
    @ObservationIgnored private var attachedDatabaseURL: URL?
    @ObservationIgnored private let pdfStore: PDFDocumentStore
    @ObservationIgnored private var syncEngine: CKSyncEngine?
    @ObservationIgnored private var delegateAdapter: SyncEngineDelegateAdapter?
    @ObservationIgnored private let accountObserverBox = AccountObserverBox()
    @ObservationIgnored private var pushDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var inflightMetaByRecordName: [String: (recordType: String, revision: UInt64, blobHash: String?, tempURLs: [URL])] = [:]
    @ObservationIgnored private var activePDFDownloads: Set<String> = []
    @ObservationIgnored private var container: CKContainer?
    @ObservationIgnored private var syncGeneration: UInt64 = 0
    @ObservationIgnored private var deferredStateSerialization: Data?
    @ObservationIgnored private var hasStagedApplyError: Bool = false
    @ObservationIgnored private var hasUnrecoverableStagingError: Bool = false
    @ObservationIgnored private var failedDecodeRecordIDs: Set<String> = []
    @ObservationIgnored private var hasStagedBatchesHint: Bool = false
    @ObservationIgnored private var fallbackStagingDirectory: URL?
    @ObservationIgnored internal var accountFingerprintProvider: (() -> String?)?

    private struct StagedPDFFile: Codable {
        let assetId: String
        let fileName: String
    }

    private struct StagedBatchManifest: Codable {
        let id: String
        let createdAt: TimeInterval
        let changes: [RemoteSyncChangeDTO]
        let blobFileNames: [String]
        let pdfFiles: [StagedPDFFile]
    }

    private let canAccessRemoteBatches: Bool

    public convenience init(pdfStore: PDFDocumentStore = .shared) {
        self.init(pdfStore: pdfStore, replayTestBatches: true)
    }

    init(pdfStore: PDFDocumentStore = .shared, replayTestBatches: Bool) {
        self.pdfStore = pdfStore
        canAccessRemoteBatches = Self.systemSyncEnabled || (Self.isTesting && replayTestBatches)
    }

    public func attach(
        bridge: NotatorBridge,
        libraryCoordinator: NotatorLibraryCoordinator,
        autoStart: Bool = true
    ) {
        self.primaryBridge = bridge
        self.attachedDatabaseURL = bridge.databaseURL
        self.libraryCoordinator = libraryCoordinator
        // A locally signed build cannot verify the owner of another build's staged changes.
        guard canAccessRemoteBatches else {
            status = .disabled
            return
        }
        self.hasStagedBatchesHint = !listStagedBatchDirectories().isEmpty

        if !Self.systemSyncEnabled {
            status = .disabled
            // In non-CloudKit / test environments, replay staged batches only if ownership matches.
            if accountFingerprintProvider == nil || verifyAccountOwnership(for: bridge) {
                flushBufferedRemoteChangesIfIdle()
            }
            return
        }

        guard autoStart else {
            if accountFingerprintProvider == nil || verifyAccountOwnership(for: bridge) {
                flushBufferedRemoteChangesIfIdle()
            }
            return
        }

        if accountObserverBox.token == nil {
            accountObserverBox.token = NotificationCenter.default.addObserver(
                forName: .NSUbiquityIdentityDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.evaluateAccountAndStartIfEntitled()
                }
            }
        }
        // Account ownership is verified inside `evaluateAccountAndStartIfEntitled()` BEFORE
        // `startEngineIfNeeded()` replays any staged batches from `SyncStaging/`.
        evaluateAccountAndStartIfEntitled()
    }

    /// Fails over `primaryBridge` to another surviving window on `databaseURL` when the
    /// previously attached primary window closes or deallocates.
    func rebindPrimaryBridgeIfNeeded(for databaseURL: URL) {
        guard let attachedDatabaseURL,
              attachedDatabaseURL.standardizedFileURL.path == databaseURL.standardizedFileURL.path else {
            return
        }
        if primaryBridge == nil || primaryBridge?.isReady == false {
            primaryBridge = libraryCoordinator?.firstReadyBridge(for: databaseURL)
        }
    }

    /// Returns the active primary bridge, automatically failing over to a surviving sibling window
    /// if the first window was closed or deallocated.
    private func activePrimaryBridge() -> NotatorBridge? {
        if let bridge = primaryBridge, bridge.isReady {
            return bridge
        }
        if let dbURL = attachedDatabaseURL,
           let replacement = libraryCoordinator?.firstReadyBridge(for: dbURL) {
            primaryBridge = replacement
            return replacement
        }
        return nil
    }

    /// Suspends the running `CKSyncEngine` and advances `syncGeneration` so any in-flight
    /// CloudKit callbacks, sends, or PDF downloads are discarded (used for backup swap & sign-out).
    public func suspendAndInvalidate() {
        syncGeneration &+= 1
        pushDebounceTask?.cancel()
        pushDebounceTask = nil
        syncEngine = nil
        delegateAdapter = nil
        container = nil
        for (_, meta) in inflightMetaByRecordName {
            cleanupTempAssetFiles(meta.tempURLs)
        }
        inflightMetaByRecordName.removeAll()
        activePDFDownloads.removeAll()
        deferredStateSerialization = nil
        hasStagedApplyError = false
        hasUnrecoverableStagingError = false
        failedDecodeRecordIDs.removeAll()
    }

    /// Restarts sync under a fresh generation after a coordinated library backup swap.
    public func restartAfterDatabaseSwap(
        bridge: NotatorBridge,
        libraryCoordinator: NotatorLibraryCoordinator
    ) {
        suspendAndInvalidate()
        self.primaryBridge = bridge
        self.attachedDatabaseURL = bridge.databaseURL
        self.libraryCoordinator = libraryCoordinator
        // Discard any pre-restore staged batches that belonged to the replaced DB.
        clearStagingDirectory()
        guard Self.systemSyncEnabled else {
            status = .disabled
            return
        }
        evaluateAccountAndStartIfEntitled()
    }

    /// Explicit user-confirmed resolution when a different iCloud account signs into a device
    /// that already contains a library owned by another iCloud account.
    ///
    /// When `keepLocalNotesForNewAccount` is `false`, Account A's SQLite files, WAL/SHM sidecars,
    /// scratch directories, PDFs, and staging files are physically deleted from disk so ZERO bytes
    /// of Account A's content remain in SQLite or future backups before Account B claims the library.
    @discardableResult
    public func resolveAccountMismatch(keepLocalNotesForNewAccount: Bool) -> Bool {
        guard let bridge = activePrimaryBridge() else { return false }
        let dbURL = bridge.databaseURL
        let stagingDir = stagingRootDirectory()
        suspendAndInvalidate()

        if !keepLocalNotesForNewAccount {
            let fm = FileManager.default
            let dbDir = dbURL.deletingLastPathComponent()
            let wipeDiskFiles: () throws -> Void = {
                // Delete auxiliary Account A directories FIRST and the main SQLite DB (which holds
                // Account A's `icloud_account_fingerprint_v1`) LAST so any partial failure leaves
                // Account A's ownership guard intact across foregrounding and app relaunch.
                let pathsToDelete: [URL] = [
                    stagingDir,
                    dbDir.appendingPathComponent("Backups", isDirectory: true),
                    LibraryBackupManager.restoreJournalDirectory(for: dbURL),
                    dbURL.appendingPathExtension("scratch"),
                    self.pdfStore.storageDirectory,
                    URL(fileURLWithPath: dbURL.path + "-wal"),
                    URL(fileURLWithPath: dbURL.path + "-shm"),
                    dbURL,
                ]
                for url in pathsToDelete where fm.fileExists(atPath: url.path) {
                    try fm.removeItem(at: url)
                }
            }

            if let coordinator = libraryCoordinator, !coordinator.stores(for: dbURL).isEmpty {
                do {
                    // Do NOT restart CloudKit inside performCoordinatedDatabaseSwap: if wipe fails,
                    // CloudKit must stay suspended in .accountMismatch/.error rather than syncing partial data.
                    try coordinator.performCoordinatedDatabaseSwap(
                        for: dbURL,
                        restartCloudSync: false,
                        swapFiles: wipeDiskFiles
                    )
                } catch {
                    status = .error("Failed wiping previous account library: \(error.localizedDescription)")
                    Self.logger.error("Account wipe failed: \(error.localizedDescription, privacy: .public)")
                    return false
                }
            } else {
                bridge.close()
                pdfStore.purgeCache()
                do {
                    try wipeDiskFiles()
                } catch {
                    _ = bridge.reopen()
                    status = .error("Failed wiping previous account library: \(error.localizedDescription)")
                    Self.logger.error("Account wipe failed: \(error.localizedDescription, privacy: .public)")
                    return false
                }
                guard bridge.reopen(), bridge.isReady else {
                    status = .error("Failed reopening fresh database after account wipe")
                    return false
                }
            }

            hasStagedBatchesHint = false
            guard let freshBridge = activePrimaryBridge() else { return false }
            let defaultsKey = ownerDefaultsKey(for: dbURL)
            if let fingerprint = resolveCurrentAccountFingerprint() {
                guard freshBridge.syncSetState(key: Self.accountFingerprintKey, data: Data(fingerprint.utf8)) else {
                    status = .error("Failed persisting new account ownership")
                    return false
                }
                UserDefaults.standard.set(fingerprint, forKey: defaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: defaultsKey)
            }
            evaluateAccountAndStartIfEntitled()
            return true
        }

        // keepLocalNotesForNewAccount == true: require staging cleanup + metadata reset to succeed BEFORE stamping Account B.
        if FileManager.default.fileExists(atPath: stagingDir.path) {
            do {
                try FileManager.default.removeItem(at: stagingDir)
                hasStagedBatchesHint = false
            } catch {
                status = .error("Failed clearing staging directory for account migration: \(error.localizedDescription)")
                return false
            }
        }
        guard bridge.syncResetCloudMetadata(markAllDirty: true) else {
            status = .error("Failed resetting CloudKit metadata for account migration")
            return false
        }
        let defaultsKey = ownerDefaultsKey(for: dbURL)
        if let fingerprint = resolveCurrentAccountFingerprint() {
            guard bridge.syncSetState(key: Self.accountFingerprintKey, data: Data(fingerprint.utf8)) else {
                status = .error("Failed persisting new account ownership")
                return false
            }
            UserDefaults.standard.set(fingerprint, forKey: defaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: defaultsKey)
        }
        evaluateAccountAndStartIfEntitled()
        return true
    }

    private static let isTesting = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    static var systemSyncEnabled: Bool {
        #if NOTATOR_LOCAL_ONLY
        false
        #else
        !isTesting && !ProcessInfo.processInfo.arguments.contains("--disable-cloudkit")
        #endif
    }

    private func resolveCurrentAccountFingerprint() -> String? {
        if let provider = accountFingerprintProvider {
            return provider()
        }
        guard let token = FileManager.default.ubiquityIdentityToken else {
            return nil
        }
        guard let archived = try? NSKeyedArchiver.archivedData(
            withRootObject: token,
            requiringSecureCoding: true
        ) else {
            return nil
        }
        let digest = SHA256.hash(data: archived)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func ownerDefaultsKey(for databaseURL: URL) -> String {
        let digest = SHA256.hash(data: Data(databaseURL.standardizedFileURL.path.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "notator.icloudOwner.\(hex)"
    }

    /// Verifies that the active iCloud account matches the persisted owner of `bridge`.
    /// Checks both SQLite `sync_state` and a `UserDefaults` companion record so a failed
    /// SQLite fingerprint write still prevents another account from claiming the library on restart.
    /// Returns `false` and transitions to `.accountMismatch` if a different account is signed in.
    @discardableResult
    internal func verifyAccountOwnership(for bridge: NotatorBridge) -> Bool {
        guard let currentFingerprint = resolveCurrentAccountFingerprint() else {
            status = .signedOut
            return false
        }
        let defaultsKey = ownerDefaultsKey(for: bridge.databaseURL)
        let dbStoredFingerprint: String? = if let storedData = bridge.syncGetState(key: Self.accountFingerprintKey),
                                              let str = String(data: storedData, encoding: .utf8),
                                              !str.isEmpty {
            str
        } else {
            nil
        }
        let defaultsStoredFingerprint = UserDefaults.standard.string(forKey: defaultsKey)
            .flatMap { $0.isEmpty ? nil : $0 }

        if let existingOwner = dbStoredFingerprint ?? defaultsStoredFingerprint {
            if existingOwner != currentFingerprint {
                suspendAndInvalidate()
                status = .accountMismatch
                Self.logger.warning("iCloud account mismatch detected; pausing sync to protect account isolation")
                return false
            }
            if dbStoredFingerprint == nil {
                guard bridge.syncSetState(key: Self.accountFingerprintKey, data: Data(currentFingerprint.utf8)) else {
                    suspendAndInvalidate()
                    status = .error("Failed persisting iCloud account ownership")
                    Self.logger.error("Failed persisting iCloud account ownership fingerprint; refusing to start sync")
                    return false
                }
            }
            if defaultsStoredFingerprint != currentFingerprint {
                UserDefaults.standard.set(currentFingerprint, forKey: defaultsKey)
            }
            return true
        }

        // Persist ownership in UserDefaults BEFORE SQLite so even if SQLite rejects the write,
        // a different account cannot silently claim this library after restart.
        UserDefaults.standard.set(currentFingerprint, forKey: defaultsKey)
        guard bridge.syncSetState(key: Self.accountFingerprintKey, data: Data(currentFingerprint.utf8)) else {
            suspendAndInvalidate()
            status = .error("Failed persisting iCloud account ownership")
            Self.logger.error("Failed persisting iCloud account ownership fingerprint; refusing to start sync")
            return false
        }
        return true
    }

    private func evaluateAccountAndStartIfEntitled() {
        guard Self.systemSyncEnabled else {
            status = .disabled
            return
        }
        guard let bridge = activePrimaryBridge() else { return }
        // `ubiquityIdentityToken` returns nil cleanly (without throwing) when signed out of iCloud
        // or when running an unsigned/ad-hoc build lacking iCloud entitlements.
        guard resolveCurrentAccountFingerprint() != nil else {
            suspendAndInvalidate()
            status = .signedOut
            return
        }
        guard verifyAccountOwnership(for: bridge) else {
            return
        }
        startEngineIfNeeded()
    }

    private func startEngineIfNeeded() {
        guard syncEngine == nil, let bridge = activePrimaryBridge() else { return }
        // Replay any leftover staged remote batches before accepting new CloudKit state.
        flushBufferedRemoteChangesIfIdle()

        syncGeneration &+= 1
        let gen = syncGeneration
        let ckContainer = CKContainer(identifier: Self.containerIdentifier)
        self.container = ckContainer
        let database = ckContainer.privateCloudDatabase

        let savedState: CKSyncEngine.State.Serialization? = if let data = bridge.syncGetState(key: Self.stateKey) {
            try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: data)
        } else {
            nil
        }

        let adapter = SyncEngineDelegateAdapter(owner: self, generation: gen)
        self.delegateAdapter = adapter
        let config = CKSyncEngine.Configuration(
            database: database,
            stateSerialization: savedState,
            delegate: adapter
        )
        let engine = CKSyncEngine(config)
        self.syncEngine = engine
        self.status = .idle

        // Ensure the custom zone exists and enqueue any locally dirty records.
        engine.state.add(pendingDatabaseChanges: [
            .saveZone(CKRecordZone(zoneID: CloudKitRecordCodec.zoneID)),
        ])
        enqueuePendingLocalChangesNow()
    }

    /// Schedules a debounced push after local edits (coalesces rapid writing at 1.5s).
    public func notifyLocalChanges() {
        guard syncEngine != nil else { return }
        pushDebounceTask?.cancel()
        pushDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1_500))
            guard !Task.isCancelled else { return }
            self?.enqueuePendingLocalChangesNow()
        }
    }

    /// Immediately queues all locally dirty rows into `CKSyncEngine.state` (used on startup and backgrounding).
    public func enqueuePendingLocalChangesNow() {
        pushDebounceTask?.cancel()
        pushDebounceTask = nil
        guard let engine = syncEngine, let bridge = activePrimaryBridge() else { return }

        let pending = bridge.syncPendingChanges(limit: 200)
        guard !pending.isEmpty else { return }

        var zoneChanges: [CKSyncEngine.PendingRecordZoneChange] = []
        zoneChanges.reserveCapacity(pending.count)
        for item in pending {
            let recordID = CKRecord.ID(recordName: item.recordId, zoneID: CloudKitRecordCodec.zoneID)
            if item.isDeleted {
                zoneChanges.append(.deleteRecord(recordID))
            } else {
                zoneChanges.append(.saveRecord(recordID))
            }
        }
        engine.state.add(pendingRecordZoneChanges: zoneChanges)
    }

    /// Triggers an on-demand pull when the app returns to foreground.
    public func fetchChangesOnForeground() {
        guard let engine = syncEngine else {
            evaluateAccountAndStartIfEntitled()
            return
        }
        let gen = syncGeneration
        Task {
            do {
                try await engine.fetchChanges()
            } catch {
                await MainActor.run {
                    guard self.syncGeneration == gen else { return }
                    self.recordCloudError(error)
                }
            }
        }
    }

    /// Applies any durably staged remote CloudKit batches once all windows are idle.
    public func flushBufferedRemoteChangesIfIdle() {
        guard canAccessRemoteBatches else { return }
        guard status != .accountMismatch else { return }
        guard !hasActiveStrokeInAnyWindow() else { return }
        guard let bridge = activePrimaryBridge() else { return }
        if Self.systemSyncEnabled || accountFingerprintProvider != nil {
            guard verifyAccountOwnership(for: bridge) else { return }
        }

        let stagedDirs = listStagedBatchDirectories()
        hasStagedBatchesHint = !stagedDirs.isEmpty
        guard !stagedDirs.isEmpty else {
            persistDeferredStateSerializationIfReady()
            return
        }

        // Flush dirty local pages AND any open Scratch Paper in all windows before applying
        // remote changes so Zero-Loss Conflict Copy & edit-wins-over-delete see the latest ink.
        // Abort applying remote changes if flushing or mirroring fails so unmirrored ink is never lost.
        if let coordinator = libraryCoordinator {
            for store in coordinator.stores(for: bridge.databaseURL) {
                store.flushPendingPageSave(force: false)
                if store.lastSaveError != nil {
                    hasStagedApplyError = true
                    return
                }
                if let scratch = store.scratchPaper, scratch.hasUnmirroredLocalScratchEdits {
                    scratch.flushPendingPageSave(force: true)
                    if scratch.lastSaveError != nil || !store.mirrorOpenScratchPaperToMainDB() {
                        hasStagedApplyError = true
                        return
                    }
                }
            }
        }

        for dir in stagedDirs {
            guard !hasActiveStrokeInAnyWindow() else { return }
            do {
                let (changes, blobs, pdfFiles) = try loadStagedBatch(from: dir)
                let applied = applyRemoteBatchNow(changes: changes, blobs: blobs, pdfFiles: pdfFiles)
                guard applied else {
                    hasStagedApplyError = true
                    return
                }
                try? FileManager.default.removeItem(at: dir)
            } catch {
                hasStagedApplyError = true
                status = .error("Failed to replay staged sync batch: \(error.localizedDescription)")
                Self.logger.error("Failed loading staged remote batch \(dir.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return
            }
        }

        hasStagedBatchesHint = false
        hasStagedApplyError = false
        persistDeferredStateSerializationIfReady()
    }

    /// Ensures a cloud-only imported PDF asset is downloaded to `PDFDocumentStore` on demand.
    public func ensurePDFAssetAvailable(assetId: String) {
        guard !pdfStore.hasLocalAsset(assetId: assetId),
              !activePDFDownloads.contains(assetId),
              let container
        else { return }

        let gen = syncGeneration
        activePDFDownloads.insert(assetId)
        let recordID = CKRecord.ID(recordName: assetId, zoneID: CloudKitRecordCodec.zoneID)
        let db = container.privateCloudDatabase

        Task {
            defer {
                Task { @MainActor in
                    self.activePDFDownloads.remove(assetId)
                }
            }
            do {
                let record = try await db.record(for: recordID)
                guard let asset = record["fileAsset"] as? CKAsset,
                      let fileURL = asset.fileURL
                else { return }
                await MainActor.run {
                    guard self.syncGeneration == gen else { return }
                    do {
                        try self.pdfStore.storeDownloadedAsset(assetId: assetId, from: fileURL)
                        _ = self.activePrimaryBridge()?.setPDFAssetLocalState(assetId: assetId, localState: 2)
                        self.notifyStoresOfDownloadedPDF(assetId: assetId)
                    } catch {
                        Self.logger.error("Failed storing downloaded PDF \(assetId, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    }
                }
            } catch {
                Self.logger.error("On-demand PDF download failed for \(assetId, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Durably stages an incoming remote batch to disk and applies it immediately if no stroke is active.
    public func receiveRemoteBatch(
        changes: [RemoteSyncChangeDTO],
        blobs: [Data],
        pdfFiles: [(assetId: String, fileURL: URL)] = []
    ) {
        guard !changes.isEmpty else { return }
        do {
            try stageRemoteBatchToDisk(changes: changes, blobs: blobs, pdfFiles: pdfFiles)
        } catch {
            // An un-staged batch has no durable copy on disk, so latch an unrecoverable staging
            // error that later unrelated batches cannot clear (prevents advancing CloudKit tokens).
            hasUnrecoverableStagingError = true
            status = .error("Failed staging sync changes: \(error.localizedDescription)")
            Self.logger.error("Failed staging remote sync batch: \(error.localizedDescription, privacy: .public)")
            return
        }

        if hasActiveStrokeInAnyWindow() {
            return
        }
        flushBufferedRemoteChangesIfIdle()
    }

    public var hasBufferedRemoteChanges: Bool {
        hasStagedBatchesHint && status != .accountMismatch
    }

    // MARK: - Durable Remote Batch Staging

    private func stagingRootDirectory() -> URL {
        if let dbURL = attachedDatabaseURL ?? primaryBridge?.databaseURL, dbURL.path != ":memory:" {
            return dbURL
                .deletingLastPathComponent()
                .appendingPathComponent("SyncStaging", isDirectory: true)
        }
        if let existing = fallbackStagingDirectory {
            return existing
        }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("notator-sync-staging-\(UUID().uuidString)", isDirectory: true)
        fallbackStagingDirectory = dir
        return dir
    }

    private func clearStagingDirectory() {
        let root = stagingRootDirectory()
        try? FileManager.default.removeItem(at: root)
        hasStagedBatchesHint = false
    }

    private func listStagedBatchDirectories() -> [URL] {
        let root = stagingRootDirectory()
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return items
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("manifest.json").path) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func stageRemoteBatchToDisk(
        changes: [RemoteSyncChangeDTO],
        blobs: [Data],
        pdfFiles: [(assetId: String, fileURL: URL)]
    ) throws {
        let fm = FileManager.default
        let root = stagingRootDirectory()
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        let timestampMs = Int64(Date().timeIntervalSince1970 * 1000)
        let batchId = String(format: "%020lld_%@", timestampMs, UUID().uuidString)
        let tmpDir = root.appendingPathComponent(".\(batchId).tmp", isDirectory: true)
        let finalDir = root.appendingPathComponent(batchId, isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        do {
            var blobFileNames: [String] = []
            blobFileNames.reserveCapacity(blobs.count)
            for (idx, blob) in blobs.enumerated() {
                let fileName = "blob_\(idx).bin"
                try blob.write(to: tmpDir.appendingPathComponent(fileName), options: .atomic)
                blobFileNames.append(fileName)
            }

            var stagedPDFs: [StagedPDFFile] = []
            stagedPDFs.reserveCapacity(pdfFiles.count)
            for (idx, item) in pdfFiles.enumerated() {
                let fileName = "pdf_\(idx).pdf"
                try fm.copyItem(at: item.fileURL, to: tmpDir.appendingPathComponent(fileName))
                stagedPDFs.append(StagedPDFFile(assetId: item.assetId, fileName: fileName))
            }

            let manifest = StagedBatchManifest(
                id: batchId,
                createdAt: Date().timeIntervalSince1970,
                changes: changes,
                blobFileNames: blobFileNames,
                pdfFiles: stagedPDFs
            )
            let manifestData = try JSONEncoder().encode(manifest)
            try manifestData.write(to: tmpDir.appendingPathComponent("manifest.json"), options: .atomic)
            try fm.moveItem(at: tmpDir, to: finalDir)
            hasStagedBatchesHint = true
        } catch {
            try? fm.removeItem(at: tmpDir)
            throw error
        }
    }

    private func loadStagedBatch(
        from dir: URL
    ) throws -> (changes: [RemoteSyncChangeDTO], blobs: [Data], pdfFiles: [(assetId: String, fileURL: URL)]) {
        let manifestData = try Data(contentsOf: dir.appendingPathComponent("manifest.json"))
        let manifest = try JSONDecoder().decode(StagedBatchManifest.self, from: manifestData)

        var blobs: [Data] = []
        blobs.reserveCapacity(manifest.blobFileNames.count)
        for fileName in manifest.blobFileNames {
            blobs.append(try Data(contentsOf: dir.appendingPathComponent(fileName)))
        }

        let pdfFiles = manifest.pdfFiles.map { ($0.assetId, dir.appendingPathComponent($0.fileName)) }
        return (manifest.changes, blobs, pdfFiles)
    }

    private func persistDeferredStateSerializationIfReady() {
        guard !hasBufferedRemoteChanges,
              !hasStagedApplyError,
              !hasUnrecoverableStagingError,
              failedDecodeRecordIDs.isEmpty,
              let data = deferredStateSerialization,
              let bridge = activePrimaryBridge() else {
            return
        }
        if bridge.syncSetState(key: Self.stateKey, data: data) {
            deferredStateSerialization = nil
        }
    }

    // MARK: - CKSyncEngine Event Handling

    fileprivate func handleSyncEvent(
        _ event: CKSyncEngine.Event,
        syncEngine: CKSyncEngine,
        generation: UInt64
    ) {
        guard generation == syncGeneration else { return }

        switch event {
        case .stateUpdate(let update):
            if let data = try? JSONEncoder().encode(update.stateSerialization) {
                if hasBufferedRemoteChanges || hasStagedApplyError || hasUnrecoverableStagingError || !failedDecodeRecordIDs.isEmpty {
                    deferredStateSerialization = data
                } else {
                    _ = activePrimaryBridge()?.syncSetState(key: Self.stateKey, data: data)
                    deferredStateSerialization = nil
                }
            }

        case .accountChange(let change):
            handleAccountChange(change, syncEngine: syncEngine)

        case .fetchedDatabaseChanges(let fetched):
            for deletion in fetched.deletions where deletion.zoneID == CloudKitRecordCodec.zoneID {
                _ = activePrimaryBridge()?.syncResetCloudMetadata(markAllDirty: false)
                clearStagingDirectory()
                deferredStateSerialization = nil
                hasStagedApplyError = false
                hasUnrecoverableStagingError = false
                failedDecodeRecordIDs.removeAll()
                status = .idle
            }

        case .fetchedRecordZoneChanges(let fetched):
            handleFetchedZoneChanges(fetched)

        case .sentRecordZoneChanges(let sent):
            handleSentZoneChanges(sent, syncEngine: syncEngine)

        case .willFetchChanges:
            status = .syncing

        case .willSendChanges:
            status = .syncing

        case .didFetchChanges, .didSendChanges:
            if case .syncing = status {
                status = .synced(Date())
            }

        default:
            break
        }
    }

    private func handleAccountChange(
        _ change: CKSyncEngine.Event.AccountChange,
        syncEngine: CKSyncEngine
    ) {
        switch change.changeType {
        case .signIn:
            guard let bridge = activePrimaryBridge() else { return }
            guard verifyAccountOwnership(for: bridge) else { return }
            status = .idle
            syncEngine.state.add(pendingDatabaseChanges: [
                .saveZone(CKRecordZone(zoneID: CloudKitRecordCodec.zoneID)),
            ])
            enqueuePendingLocalChangesNow()

        case .signOut:
            // Keep all local notes intact and editable offline, and retain ownership fingerprint
            // so signing into a different account later is caught as `.accountMismatch`.
            suspendAndInvalidate()
            status = .signedOut

        case .switchAccounts:
            // Never silently upload Account A's notes into Account B; pause until explicitly resolved.
            suspendAndInvalidate()
            status = .accountMismatch

        @unknown default:
            break
        }
    }

    private func handleFetchedZoneChanges(_ fetched: CKSyncEngine.Event.FetchedRecordZoneChanges) {
        var changes: [RemoteSyncChangeDTO] = []
        var blobs: [Data] = []
        var pdfFiles: [(assetId: String, fileURL: URL)] = []

        for mod in fetched.modifications {
            let recordName = mod.record.recordID.recordName
            do {
                guard let decoded = try CloudKitRecordCodec.decodeCKRecord(mod.record) else { continue }
                failedDecodeRecordIDs.remove(recordName)
                let blobIdx: Int? = if let b = decoded.blob {
                    appendBlob(b, to: &blobs)
                } else {
                    nil
                }
                let sfIdx = appendBlob(decoded.systemFields, to: &blobs)
                changes.append(
                    RemoteSyncChangeDTO(
                        recordType: decoded.change.recordType,
                        recordId: decoded.change.recordId,
                        isDeleted: false,
                        payloadJson: decoded.change.payloadJson,
                        blobIndex: blobIdx,
                        systemFieldsIndex: sfIdx
                    )
                )
                if let fileURL = decoded.pdfAssetFileURL {
                    pdfFiles.append((decoded.change.recordId, fileURL))
                }
            } catch {
                // Reject advancing change tokens until this exact record decodes or is deleted cleanly.
                failedDecodeRecordIDs.insert(recordName)
                status = .error("Failed decoding synced record \(recordName)")
                Self.logger.error("Failed decoding fetched CKRecord \(recordName, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }

        for del in fetched.deletions {
            failedDecodeRecordIDs.remove(del.recordID.recordName)
            changes.append(
                RemoteSyncChangeDTO(
                    recordType: del.recordType,
                    recordId: del.recordID.recordName,
                    isDeleted: true
                )
            )
        }

        guard !changes.isEmpty else { return }
        receiveRemoteBatch(changes: changes, blobs: blobs, pdfFiles: pdfFiles)
    }

    private func handleSentZoneChanges(
        _ sent: CKSyncEngine.Event.SentRecordZoneChanges,
        syncEngine: CKSyncEngine
    ) {
        guard let bridge = activePrimaryBridge() else { return }

        for saved in sent.savedRecords {
            let rid = saved.recordID.recordName
            let meta = inflightMetaByRecordName.removeValue(forKey: rid)
            cleanupTempAssetFiles(meta?.tempURLs ?? [])
            let sf = CloudKitRecordCodec.encodeSystemFields(of: saved)
            _ = bridge.syncMarkPushed(
                recordType: saved.recordType,
                recordId: rid,
                pushedLocalRevision: meta?.revision ?? 1,
                pushedBlobHash: meta?.blobHash,
                systemFields: sf
            )
        }

        for deletedID in sent.deletedRecordIDs {
            let rid = deletedID.recordName
            let meta = inflightMetaByRecordName.removeValue(forKey: rid)
            cleanupTempAssetFiles(meta?.tempURLs ?? [])
            if let rtype = meta?.recordType {
                _ = bridge.syncMarkPushed(
                    recordType: rtype,
                    recordId: rid,
                    pushedLocalRevision: meta?.revision ?? 1,
                    pushedBlobHash: nil,
                    systemFields: nil
                )
            }
        }

        var retryChanges: [CKSyncEngine.PendingRecordZoneChange] = []
        var serverConflictRecords: [CKRecord] = []
        var shouldPauseReenqueue = false

        for failed in sent.failedRecordSaves {
            let rid = failed.record.recordID.recordName
            let meta = inflightMetaByRecordName.removeValue(forKey: rid)
            cleanupTempAssetFiles(meta?.tempURLs ?? [])

            switch failed.error.code {
            case .serverRecordChanged:
                if let serverRecord = failed.error.serverRecord {
                    serverConflictRecords.append(serverRecord)
                }
            case .unknownItem:
                // Record was deleted remotely; clear system fields and retry upload cleanly.
                _ = bridge.syncMarkPushed(
                    recordType: failed.record.recordType,
                    recordId: rid,
                    pushedLocalRevision: 0, // keeps sync_dirty = 1 because real revision >= 1
                    pushedBlobHash: nil,
                    systemFields: nil
                )
                retryChanges.append(.saveRecord(failed.record.recordID))
            case .zoneNotFound:
                syncEngine.state.add(pendingDatabaseChanges: [
                    .saveZone(CKRecordZone(zoneID: CloudKitRecordCodec.zoneID)),
                ])
                retryChanges.append(.saveRecord(failed.record.recordID))
            case .quotaExceeded:
                status = .quotaExceeded
                shouldPauseReenqueue = true
            case .networkUnavailable, .networkFailure:
                status = .offline
                shouldPauseReenqueue = true
            case .requestRateLimited, .serviceUnavailable, .zoneBusy:
                recordCloudError(failed.error)
                shouldPauseReenqueue = true
            default:
                recordCloudError(failed.error)
                shouldPauseReenqueue = true
            }
        }

        for (recordID, ckError) in sent.failedRecordDeletes {
            let rid = recordID.recordName
            let meta = inflightMetaByRecordName.removeValue(forKey: rid)
            cleanupTempAssetFiles(meta?.tempURLs ?? [])

            switch ckError.code {
            case .unknownItem, .zoneNotFound:
                // Already absent on the server: mark the local tombstone pushed cleanly.
                if let rtype = meta?.recordType {
                    _ = bridge.syncMarkPushed(
                        recordType: rtype,
                        recordId: rid,
                        pushedLocalRevision: meta?.revision ?? 1,
                        pushedBlobHash: nil,
                        systemFields: nil
                    )
                }
            case .quotaExceeded:
                status = .quotaExceeded
                shouldPauseReenqueue = true
            case .networkUnavailable, .networkFailure:
                status = .offline
                shouldPauseReenqueue = true
            case .requestRateLimited, .serviceUnavailable, .zoneBusy:
                recordCloudError(ckError)
                shouldPauseReenqueue = true
            default:
                recordCloudError(ckError)
                shouldPauseReenqueue = true
            }
        }

        if !serverConflictRecords.isEmpty {
            var changes: [RemoteSyncChangeDTO] = []
            var blobs: [Data] = []
            var pdfFiles: [(assetId: String, fileURL: URL)] = []
            for serverRecord in serverConflictRecords {
                do {
                    if let decoded = try CloudKitRecordCodec.decodeCKRecord(serverRecord) {
                        let blobIdx: Int? = if let b = decoded.blob {
                            appendBlob(b, to: &blobs)
                        } else {
                            nil
                        }
                        let sfIdx = appendBlob(decoded.systemFields, to: &blobs)
                        changes.append(
                            RemoteSyncChangeDTO(
                                recordType: decoded.change.recordType,
                                recordId: decoded.change.recordId,
                                isDeleted: false,
                                payloadJson: decoded.change.payloadJson,
                                blobIndex: blobIdx,
                                systemFieldsIndex: sfIdx
                            )
                        )
                        if let fileURL = decoded.pdfAssetFileURL {
                            pdfFiles.append((decoded.change.recordId, fileURL))
                        }
                    }
                } catch {
                    Self.logger.error("Failed decoding conflict serverRecord \(serverRecord.recordID.recordName, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }
            if !changes.isEmpty {
                receiveRemoteBatch(changes: changes, blobs: blobs, pdfFiles: pdfFiles)
            }
        }

        if !retryChanges.isEmpty {
            syncEngine.state.add(pendingRecordZoneChanges: retryChanges)
        }
        // Only re-scan for additional local edits when not backing off on quota/network/rate errors.
        if !shouldPauseReenqueue {
            enqueuePendingLocalChangesNow()
        }
    }

    fileprivate func buildNextRecordZoneChangeBatch(
        context: CKSyncEngine.SendChangesContext,
        syncEngine: CKSyncEngine,
        generation: UInt64
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard generation == syncGeneration, let bridge = activePrimaryBridge() else { return nil }

        let scope = context.options.scope
        let engineScopedChanges = syncEngine.state.pendingRecordZoneChanges.filter { scope.contains($0) }
        let scopedRecordNames = Set(engineScopedChanges.map { change -> String in
            switch change {
            case .saveRecord(let id), .deleteRecord(let id):
                return id.recordName
            @unknown default:
                return ""
            }
        })

        // Escalate the outbox scan window if out-of-scope earlier rows (e.g. >500 folders)
        // would otherwise mask later in-scope rows such as pages.
        var filtered: [CKSyncEngine.PendingRecordZoneChange] = []
        var prebuiltRecords: [CKRecord.ID: CKRecord] = [:]

        for queryLimit: UInt32 in [500, 2_000, 10_000, 100_000] {
            let pending = bridge.syncPendingChanges(limit: queryLimit)
            guard !pending.isEmpty else { return nil }

            filtered.removeAll(keepingCapacity: true)
            prebuiltRecords.removeAll(keepingCapacity: true)

            for item in pending {
                guard filtered.count < 100 else { break }
                let recordID = CKRecord.ID(recordName: item.recordId, zoneID: CloudKitRecordCodec.zoneID)
                let change: CKSyncEngine.PendingRecordZoneChange = item.isDeleted
                    ? .deleteRecord(recordID)
                    : .saveRecord(recordID)
                guard scope.contains(change) else { continue }
                if !scopedRecordNames.isEmpty && !scopedRecordNames.contains(item.recordId) {
                    continue
                }

                if item.isDeleted {
                    inflightMetaByRecordName[item.recordId] = (item.recordType, item.localRevision, nil, [])
                    filtered.append(change)
                    continue
                }

                let blob = item.hasBlob
                    ? bridge.syncReadRecordBlob(recordType: item.recordType, recordId: item.recordId)
                    : nil
                let sysFields = item.hasSystemFields
                    ? bridge.syncReadSystemFields(recordType: item.recordType, recordId: item.recordId)
                    : nil
                let pdfURL: URL? = (item.recordType == "PDFAsset")
                    ? pdfStore.assetURL(for: item.recordId)
                    : nil

                do {
                    let encoded = try CloudKitRecordCodec.encodeCKRecord(
                        from: item,
                        blob: blob,
                        systemFields: sysFields,
                        pdfFileURL: pdfURL
                    )
                    inflightMetaByRecordName[item.recordId] = (
                        item.recordType,
                        item.localRevision,
                        item.blobHash,
                        encoded.tempAssetURLs
                    )
                    prebuiltRecords[recordID] = encoded.record
                    filtered.append(change)
                } catch {
                    Self.logger.error("Failed encoding CKRecord \(item.recordId, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }

            if !filtered.isEmpty || pending.count < Int(queryLimit) {
                break
            }
        }

        guard !filtered.isEmpty else { return nil }
        let snapshot = prebuiltRecords
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: filtered) { recordID in
            snapshot[recordID]
        }
    }

    // MARK: - Internal Helpers

    @discardableResult
    private func applyRemoteBatchNow(
        changes: [RemoteSyncChangeDTO],
        blobs: [Data],
        pdfFiles: [(assetId: String, fileURL: URL)]
    ) -> Bool {
        guard let bridge = activePrimaryBridge() else { return false }

        // 1. Install downloaded PDF files first; fail batch cleanly so staging retries on disk error.
        var installedPDFAssetIds: [String] = []
        for (assetId, fileURL) in pdfFiles {
            do {
                try pdfStore.storeDownloadedAsset(assetId: assetId, from: fileURL)
                installedPDFAssetIds.append(assetId)
            } catch {
                status = .error("Failed installing downloaded PDF \(assetId): \(error.localizedDescription)")
                Self.logger.error("Failed storing staged PDF \(assetId, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return false
            }
        }

        // 2. Apply SQLite metadata and stroke records atomically.
        guard let summary = bridge.syncApplyRemoteBatch(changes: changes, blobs: blobs) else {
            let err = bridge.lastError() ?? "SQLite sync apply failed"
            status = .error(err)
            Self.logger.error("syncApplyRemoteBatch failed: \(err, privacy: .public)")
            return false
        }

        // 3. Now that `pdf_assets` rows exist in SQLite, mark every installed PDF as locally available (2).
        for assetId in installedPDFAssetIds {
            _ = bridge.setPDFAssetLocalState(assetId: assetId, localState: 2)
        }

        let windows = libraryCoordinator?.stores(for: bridge.databaseURL) ?? []

        // Sync any incoming ScratchSheet upserts or deletions down into isolated scratch files & open stores.
        if !summary.affectedScratchNotebookIds.isEmpty {
            for nbId in summary.affectedScratchNotebookIds {
                if let scratchBlob = bridge.readScratchSheetBlob(notebookId: nbId) {
                    guard applyRemoteScratchBlobToLocalFile(notebookId: nbId, blob: scratchBlob, mainDBURL: bridge.databaseURL) else {
                        status = .error("Failed updating local Scratch Paper database")
                        return false
                    }
                    for store in windows {
                        store.handleRemoteScratchUpdate(notebookId: nbId, deleted: false)
                    }
                } else {
                    for store in windows {
                        store.handleRemoteScratchUpdate(notebookId: nbId, deleted: true)
                    }
                    deleteLocalScratchDirectory(notebookId: nbId, mainDBURL: bridge.databaseURL)
                }
            }
        }

        // Refresh all registered windows cleanly.
        for store in windows {
            store.applyRemoteSyncSummary(summary)
        }

        // If conflict copies, resurrected edits, or canonicalized tag cleanups queued dirty rows, push them.
        if !summary.conflictCopyPageIds.isEmpty || !bridge.syncPendingChanges(limit: 1).isEmpty {
            notifyLocalChanges()
        }
        return true
    }

    private func scratchDirectoryURL(notebookId: String, mainDBURL: URL) -> URL {
        let key = Data(notebookId.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
        return mainDBURL
            .appendingPathExtension("scratch")
            .appendingPathComponent(key, isDirectory: true)
    }

    private func deleteLocalScratchDirectory(notebookId: String, mainDBURL: URL) {
        let dir = scratchDirectoryURL(notebookId: notebookId, mainDBURL: mainDBURL)
        if FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    @discardableResult
    private func applyRemoteScratchBlobToLocalFile(notebookId: String, blob: Data, mainDBURL: URL) -> Bool {
        let scratchDB = scratchDirectoryURL(notebookId: notebookId, mainDBURL: mainDBURL)
            .appendingPathComponent("paper.sqlite")
        let tempBridge = NotatorBridge(databaseURL: scratchDB)
        defer { tempBridge.close() }
        guard tempBridge.isReady else { return false }
        let targetPageId: String?
        if let existing = tempBridge.listNotebooks().first {
            targetPageId = existing.firstPageId
        } else if let nbId = tempBridge.createNotebook(title: "Scratch Paper", folderId: nil, surface: .warmAlabaster, template: .dotted, widthPt: 396, heightPt: 612) {
            targetPageId = tempBridge.getNotebookDetail(id: nbId)?.firstPageId
        } else {
            targetPageId = nil
        }
        guard let targetPageId,
              let nb = tempBridge.listNotebooks().first else { return false }
        // The isolated scratch DB is purely a local working copy of `scratch_sheets` in the main DB.
        // Mark its rows clean before writing so remote updates/clears replace it directly without
        // invoking document-page conflict copies or resurrecting cleared ink.
        guard tempBridge.syncResetCloudMetadata(markAllDirty: false) else { return false }
        let blobHash = SHA256.hash(data: blob).map { String(format: "%02x", $0) }.joined()
        let payload = CloudKitRecordCodec.PagePayload(
            notebookId: nb.id,
            orderRank: "00001000",
            surface: UInt32(nb.firstPageSurfaceRaw),
            template: UInt32(nb.firstPageTemplateRaw),
            widthPt: 396,
            heightPt: 612,
            rightMarginPt: 0,
            pdfAssetId: nil,
            pdfPageIndex: nil,
            updatedAt: Int64(Date().timeIntervalSince1970),
            updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
            strokesHash: blobHash
        )
        guard let jsonData = try? JSONEncoder().encode(payload),
              let jsonStr = String(data: jsonData, encoding: .utf8),
              tempBridge.syncApplyRemoteBatch(
                  changes: [
                      RemoteSyncChangeDTO(
                          recordType: "Page",
                          recordId: targetPageId,
                          isDeleted: false,
                          payloadJson: jsonStr,
                          blobIndex: 0,
                          systemFieldsIndex: nil
                      ),
                  ],
                  blobs: [blob]
              ) != nil,
              tempBridge.checkpointStorage() else {
            return false
        }
        return true
    }

    private func hasActiveStrokeInAnyWindow() -> Bool {
        guard let dbURL = attachedDatabaseURL ?? primaryBridge?.databaseURL,
              let coordinator = libraryCoordinator else { return false }
        return coordinator.stores(for: dbURL).contains {
            $0.isMainCanvasStrokeActive || $0.isWritingStripStrokeActive || ($0.scratchPaper?.isMainCanvasStrokeActive == true)
        }
    }

    private func notifyStoresOfDownloadedPDF(assetId: String) {
        guard let dbURL = attachedDatabaseURL ?? primaryBridge?.databaseURL,
              let coordinator = libraryCoordinator else { return }
        for store in coordinator.stores(for: dbURL) {
            store.handlePDFAssetDownloaded(assetId: assetId)
        }
    }

    private func appendBlob(_ data: Data, to blobs: inout [Data]) -> Int {
        let idx = blobs.count
        blobs.append(data)
        return idx
    }

    private func cleanupTempAssetFiles(_ urls: [URL]) {
        for url in urls {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func recordCloudError(_ error: Error) {
        if let ckError = error as? CKError {
            switch ckError.code {
            case .notAuthenticated:
                status = .signedOut
            case .quotaExceeded:
                status = .quotaExceeded
            case .networkUnavailable, .networkFailure:
                status = .offline
            default:
                status = .error(ckError.localizedDescription)
            }
        } else {
            status = .error(error.localizedDescription)
        }
        Self.logger.error("CloudKit sync error: \(error.localizedDescription, privacy: .public)")
    }
}
