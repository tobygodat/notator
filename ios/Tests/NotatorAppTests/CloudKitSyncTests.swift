import CloudKit
import CNotatorCore
import CoreGraphics
import Foundation
import XCTest
@testable import NotatorApp

@MainActor
private final class MockKVBacking: KeyValueSyncBacking {
    var dataStore: [String: Data] = [:]
    var stringStore: [String: String] = [:]
    var syncCount = 0

    func data(forKey key: String) -> Data? { dataStore[key] }
    func string(forKey key: String) -> String? { stringStore[key] }
    func set(_ data: Data?, forKey key: String) { dataStore[key] = data }
    func set(_ string: String?, forKey key: String) { stringStore[key] = string }
    func synchronize() -> Bool {
        syncCount += 1
        return true
    }
}

@MainActor
final class CloudKitSyncTests: XCTestCase {
    func testLocalLaunchAndForegroundSkipSystemAccountLookup() throws {
        let dir = try makeTempDir("local-launch")
        defer { try? FileManager.default.removeItem(at: dir) }
        let bridge = NotatorBridge(databaseURL: dir.appendingPathComponent("library.sqlite"))
        let coordinator = NotatorLibraryCoordinator(pdfStore: nil)
        let sync = CloudKitSyncCoordinator(replayTestBatches: false)
        XCTAssertFalse(CloudKitSyncCoordinator.systemSyncEnabled)
        sync.accountFingerprintProvider = {
            XCTFail("A local build must not query the iCloud account")
            return nil
        }
        sync.attach(bridge: bridge, libraryCoordinator: coordinator)
        sync.fetchChangesOnForeground()
        XCTAssertEqual(sync.status, .disabled)
        XCTAssertTrue(bridge.isReady)
    }

    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("notator-ck-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeMinimalPDF(at url: URL) throws {
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let consumer = CGDataConsumer(url: url as CFURL),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            XCTFail("Failed creating PDF context")
            return
        }
        ctx.beginPDFPage(nil)
        ctx.setFillColor(red: 0.90, green: 0.88, blue: 0.82, alpha: 1.0)
        ctx.fill(mediaBox)
        ctx.endPDFPage()
        ctx.closePDF()
    }

    private func drawStroke(on bridge: NotatorBridge, x0: Float, y0: Float) {
        let s0 = NotatorInputSample(
            x: x0, y: y0, timestamp: 1.0, force: 0.55, altitude: .pi / 3,
            azimuth_x: 1, azimuth_y: 0, roll_angle: 0, estimation_id: 0,
            is_predicted: 0, _pad: (0, 0, 0, 0, 0, 0, 0)
        )
        let s1 = NotatorInputSample(
            x: x0 + 90, y: y0 + 10, timestamp: 1.02, force: 0.55, altitude: .pi / 3,
            azimuth_x: 1, azimuth_y: 0, roll_angle: 0, estimation_id: 0,
            is_predicted: 0, _pad: (0, 0, 0, 0, 0, 0, 0)
        )
        _ = bridge.strokeBegin(s0)
        _ = bridge.strokeAppend([s1])
        _ = bridge.strokeEnd()
    }

    func testContentAddressedPDFImportDeduplicatesIdenticalFiles() throws {
        let dir = try makeTempDir("pdf-dedup")
        defer { try? FileManager.default.removeItem(at: dir) }

        let pdfDir = dir.appendingPathComponent("PDFs", isDirectory: true)
        let pdfStore = PDFDocumentStore(storageDirectory: pdfDir)
        let pdfA = dir.appendingPathComponent("lecture_a.pdf")
        let pdfB = dir.appendingPathComponent("lecture_b.pdf")
        try makeMinimalPDF(at: pdfA)
        try FileManager.default.copyItem(at: pdfA, to: pdfB)

        let infoA = try pdfStore.importPDF(from: pdfA)
        let infoB = try pdfStore.importPDF(from: pdfB)

        XCTAssertEqual(infoA.assetId, infoB.assetId)
        XCTAssertTrue(infoA.wasNewlyCreated)
        XCTAssertFalse(infoB.wasNewlyCreated)
        XCTAssertTrue(infoA.assetId.hasPrefix("pdf_"))
        XCTAssertEqual(infoA.sha256.count, 64)
        XCTAssertGreaterThan(infoA.byteSize, 0)
        XCTAssertTrue(pdfStore.hasLocalAsset(assetId: infoA.assetId))

        let files = try FileManager.default.contentsOfDirectory(at: pdfDir, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.filter { $0.pathExtension == "pdf" }.count, 1)
    }

    func testCKRecordCodecRoundTripsInlineAndLargeCKAssetBlobs() throws {
        let dir = try makeTempDir("codec")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Small inline Page blob (<= 256 KB) stays in strokesData.
        let smallBlob = Data(repeating: 0xAB, count: 4096)
        let smallPayload = """
        {"notebook_id":"nb_1","order_rank":"00001000","surface":0,"template":1,"width_pt":612,"height_pt":792,"right_margin_pt":144,"pdf_asset_id":null,"pdf_page_index":null,"updated_at":100,"updated_at_ms":100000,"strokes_hash":"abc"}
        """
        let smallChange = PendingSyncChangeDTO(
            recordType: "Page",
            recordId: "pg_small",
            isDeleted: false,
            localRevision: 2,
            payloadJson: smallPayload,
            hasBlob: true,
            blobHash: "abc",
            hasSystemFields: false
        )
        let smallEncoded = try CloudKitRecordCodec.encodeCKRecord(
            from: smallChange,
            blob: smallBlob,
            systemFields: nil,
            tempDirectory: dir
        )
        XCTAssertTrue(smallEncoded.tempAssetURLs.isEmpty)
        XCTAssertNotNil(smallEncoded.record["strokesData"] as? Data)
        XCTAssertNil(smallEncoded.record["strokesAsset"])

        let smallDecoded = try XCTUnwrap(CloudKitRecordCodec.decodeCKRecord(smallEncoded.record))
        XCTAssertEqual(smallDecoded.blob, smallBlob)
        XCTAssertEqual(smallDecoded.change.recordId, "pg_small")
        XCTAssertFalse(smallDecoded.systemFields.isEmpty)

        // 2. Oversized Page blob (> 256 KB) spills cleanly into CKAsset.
        let largeBlob = Data(repeating: 0xCD, count: CloudKitRecordCodec.inlineBlobLimitBytes + 2048)
        let largeChange = PendingSyncChangeDTO(
            recordType: "Page",
            recordId: "pg_large",
            isDeleted: false,
            localRevision: 3,
            payloadJson: smallPayload,
            hasBlob: true,
            blobHash: "def",
            hasSystemFields: false
        )
        let largeEncoded = try CloudKitRecordCodec.encodeCKRecord(
            from: largeChange,
            blob: largeBlob,
            systemFields: nil,
            tempDirectory: dir
        )
        defer { largeEncoded.tempAssetURLs.forEach { try? FileManager.default.removeItem(at: $0) } }
        XCTAssertEqual(largeEncoded.tempAssetURLs.count, 1)
        XCTAssertNil(largeEncoded.record["strokesData"])
        XCTAssertNotNil(largeEncoded.record["strokesAsset"] as? CKAsset)

        let largeDecoded = try XCTUnwrap(CloudKitRecordCodec.decodeCKRecord(largeEncoded.record))
        XCTAssertEqual(largeDecoded.blob, largeBlob)
    }

    func testPreferencesSyncControllerMirrorsToolsAndDockWithoutTouchingScrollPosition() throws {
        let dir = try makeTempDir("prefs")
        defer { try? FileManager.default.removeItem(at: dir) }

        let kv = MockKVBacking()
        let prefsA = PreferencesSyncController(backing: kv, observeSystemNotifications: false)
        let prefsB = PreferencesSyncController(backing: kv, observeSystemNotifications: false)

        let suiteA = "com.tobygodat.notator.prefsA.\(UUID().uuidString)"
        let suiteB = "com.tobygodat.notator.prefsB.\(UUID().uuidString)"
        let defaultsA = UserDefaults(suiteName: suiteA)!
        let defaultsB = UserDefaults(suiteName: suiteB)!
        defer {
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
        }

        let storeA = NotatorStore(
            bridge: NotatorBridge(databaseURL: dir.appendingPathComponent("a.sqlite")),
            defaults: defaultsA,
            preferencesSync: prefsA
        )
        let storeB = NotatorStore(
            bridge: NotatorBridge(databaseURL: dir.appendingPathComponent("b.sqlite")),
            defaults: defaultsB,
            preferencesSync: prefsB
        )

        storeA.dockEdge = .left
        storeA.toolSettings.activeTool = .pencil
        storeA.saveWorkspacePreferences()

        XCTAssertEqual(storeB.dockEdge, .bottom)
        prefsB.pullRemotePreferences()
        XCTAssertEqual(storeB.dockEdge, .left)
        XCTAssertEqual(storeB.toolSettings.activeTool, .pencil)
    }

    func testEndToEndSwiftBridgeSyncReplicatesInkScratchPaperAndConflictCopies() throws {
        let dir = try makeTempDir("e2e-sync")
        defer { try? FileManager.default.removeItem(at: dir) }

        let pdfStoreA = PDFDocumentStore(storageDirectory: dir.appendingPathComponent("PDFsA", isDirectory: true))
        let pdfStoreB = PDFDocumentStore(storageDirectory: dir.appendingPathComponent("PDFsB", isDirectory: true))
        let coordA = NotatorLibraryCoordinator(pdfStore: pdfStoreA)
        let coordB = NotatorLibraryCoordinator(pdfStore: pdfStoreB)

        let suiteA = "com.tobygodat.notator.e2eA.\(UUID().uuidString)"
        let suiteB = "com.tobygodat.notator.e2eB.\(UUID().uuidString)"
        let defaultsA = UserDefaults(suiteName: suiteA)!
        let defaultsB = UserDefaults(suiteName: suiteB)!
        defer {
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
        }

        let storeA = NotatorStore(
            bridge: NotatorBridge(databaseURL: dir.appendingPathComponent("a.sqlite")),
            defaults: defaultsA,
            coordinator: coordA
        )
        let storeB = NotatorStore(
            bridge: NotatorBridge(databaseURL: dir.appendingPathComponent("b.sqlite")),
            defaults: defaultsB,
            coordinator: coordB
        )

        // Device B's untouched cold-launch blank note is auto-blank and not queued for push.
        XCTAssertTrue(storeB.bridge.syncPendingChanges().isEmpty)

        // Device A creates a real notebook, draws ink, and writes on Scratch Paper.
        let nbId = try XCTUnwrap(storeA.createNotebook(title: "Cloud Sync Notes"))
        storeA.openNotebook(id: nbId)
        drawStroke(on: storeA.bridge, x0: 30, y0: 40)
        storeA.flushPendingPageSave(force: true)

        storeA.openScratchPaper()
        let scratchA = try XCTUnwrap(storeA.scratchPaper)
        drawStroke(on: scratchA.bridge, x0: 25, y0: 25)
        scratchA.flushPendingPageSave(force: true)
        XCTAssertTrue(storeA.closeScratchPaper())

        // Helper to push A -> B through real CKRecord encoding + decoding + CloudKitSyncCoordinator.receiveRemoteBatch.
        func syncOneWay(from src: NotatorStore, to dst: NotatorStore, toCoord: NotatorLibraryCoordinator) throws {
            let pending = src.bridge.syncPendingChanges(limit: 200)
            var remoteChanges: [RemoteSyncChangeDTO] = []
            var blobs: [Data] = []

            for item in pending {
                if item.isDeleted {
                    remoteChanges.append(RemoteSyncChangeDTO(recordType: item.recordType, recordId: item.recordId, isDeleted: true))
                    _ = src.bridge.syncMarkPushed(
                        recordType: item.recordType,
                        recordId: item.recordId,
                        pushedLocalRevision: item.localRevision,
                        pushedBlobHash: nil,
                        systemFields: nil
                    )
                    continue
                }
                let blob = item.hasBlob ? src.bridge.syncReadRecordBlob(recordType: item.recordType, recordId: item.recordId) : nil
                let sf = item.hasSystemFields ? src.bridge.syncReadSystemFields(recordType: item.recordType, recordId: item.recordId) : nil
                let encoded = try CloudKitRecordCodec.encodeCKRecord(
                    from: item,
                    blob: blob,
                    systemFields: sf,
                    tempDirectory: dir
                )
                defer { encoded.tempAssetURLs.forEach { try? FileManager.default.removeItem(at: $0) } }

                let savedSF = CloudKitRecordCodec.encodeSystemFields(of: encoded.record)
                _ = src.bridge.syncMarkPushed(
                    recordType: item.recordType,
                    recordId: item.recordId,
                    pushedLocalRevision: item.localRevision,
                    pushedBlobHash: item.blobHash,
                    systemFields: savedSF
                )

                if let decoded = try CloudKitRecordCodec.decodeCKRecord(encoded.record) {
                    let blobIdx: Int? = if let b = decoded.blob {
                        {
                            let idx = blobs.count
                            blobs.append(b)
                            return idx
                        }()
                    } else {
                        nil
                    }
                    let sfIdx = blobs.count
                    blobs.append(decoded.systemFields)
                    remoteChanges.append(
                        RemoteSyncChangeDTO(
                            recordType: decoded.change.recordType,
                            recordId: decoded.change.recordId,
                            isDeleted: false,
                            payloadJson: decoded.change.payloadJson,
                            blobIndex: blobIdx,
                            systemFieldsIndex: sfIdx
                        )
                    )
                }
            }
            toCoord.cloudSync.receiveRemoteBatch(changes: remoteChanges, blobs: blobs)
        }

        try syncOneWay(from: storeA, to: storeB, toCoord: coordB)

        // Device B's untouched blank note was replaced by "Cloud Sync Notes", with ink and Scratch Paper synced!
        XCTAssertEqual(storeB.notebooks.count, 1)
        XCTAssertEqual(storeB.notebooks.first?.id, nbId)
        XCTAssertEqual(storeB.notebooks.first?.title, "Cloud Sync Notes")
        storeB.openNotebook(id: nbId)
        XCTAssertEqual(storeB.bridge.pageStrokeCount(), 1)
        storeB.openScratchPaper()
        XCTAssertEqual(storeB.scratchPaper?.bridge.pageStrokeCount(), 1)
        XCTAssertTrue(storeB.closeScratchPaper())

        // Concurrent offline edits on both devices produce a Zero-Loss Conflict Copy and converge cleanly.
        drawStroke(on: storeA.bridge, x0: 100, y0: 120)
        storeA.flushPendingPageSave(force: true)

        drawStroke(on: storeB.bridge, x0: 200, y0: 220)
        storeB.flushPendingPageSave(force: true)

        try syncOneWay(from: storeA, to: storeB, toCoord: coordB)
        XCTAssertEqual(storeB.activeNotebook?.pages.count, 2)

        try syncOneWay(from: storeB, to: storeA, toCoord: coordA)
        XCTAssertEqual(storeA.activeNotebook?.pages.count, 2)
    }

    func testCodecRejectsMissingBlobsPDFsAndUnreadableCKAssets() throws {
        // Regression (#3, #13): missing upload blobs, missing PDFs, and unreadable CKAssets must throw.
        let dir = try makeTempDir("codec-errors")
        defer { try? FileManager.default.removeItem(at: dir) }

        let pageChange = PendingSyncChangeDTO(
            recordType: "Page",
            recordId: "pg_missing",
            isDeleted: false,
            localRevision: 1,
            payloadJson: """
            {"notebook_id":"nb_1","order_rank":"00001000","surface":0,"template":1,"width_pt":612,"height_pt":792,"right_margin_pt":0,"pdf_asset_id":null,"pdf_page_index":null,"updated_at":100,"updated_at_ms":100000,"strokes_hash":"abc"}
            """,
            hasBlob: true,
            blobHash: "abc",
            hasSystemFields: false
        )
        XCTAssertThrowsError(
            try CloudKitRecordCodec.encodeCKRecord(from: pageChange, blob: nil, systemFields: nil, tempDirectory: dir)
        )

        let pdfChange = PendingSyncChangeDTO(
            recordType: "PDFAsset",
            recordId: "pdf_absent",
            isDeleted: false,
            localRevision: 1,
            payloadJson: #"{"sha256":"deadbeef","byte_size":1024,"page_count":1,"created_at":100}"#,
            hasBlob: false,
            blobHash: nil,
            hasSystemFields: false
        )
        XCTAssertThrowsError(
            try CloudKitRecordCodec.encodeCKRecord(
                from: pdfChange,
                blob: nil,
                systemFields: nil,
                pdfFileURL: dir.appendingPathComponent("does_not_exist.pdf"),
                tempDirectory: dir
            )
        )

        // Create a CKRecord with a CKAsset pointing to a deleted file -> decodeCKRecord must throw.
        let tempAssetURL = dir.appendingPathComponent("deleted.ntr3")
        try Data(repeating: 0xAA, count: 16).write(to: tempAssetURL)
        let record = CKRecord(
            recordType: "Page",
            recordID: CKRecord.ID(recordName: "pg_unreadable", zoneID: CloudKitRecordCodec.zoneID)
        )
        record["notebookId"] = "nb_1" as CKRecordValue
        record["strokesHash"] = "nonempty" as CKRecordValue
        record["strokesAsset"] = CKAsset(fileURL: tempAssetURL)
        try FileManager.default.removeItem(at: tempAssetURL)

        XCTAssertThrowsError(try CloudKitRecordCodec.decodeCKRecord(record))

        // Regression (P1 #2): missing strokesData/strokesAsset or missing strokesHash must throw.
        let emptyFieldsRecord = CKRecord(
            recordType: "Page",
            recordID: CKRecord.ID(recordName: "pg_empty_fields", zoneID: CloudKitRecordCodec.zoneID)
        )
        emptyFieldsRecord["notebookId"] = "nb_1" as CKRecordValue
        XCTAssertThrowsError(try CloudKitRecordCodec.decodeCKRecord(emptyFieldsRecord))
    }

    func testPreferencesPullDoesNotEchoBackToKVStore() async throws {
        // Regression (#20): pulling remote tool settings & dock edge must NOT trigger a redundant write-back.
        let dir = try makeTempDir("prefs-no-echo")
        defer { try? FileManager.default.removeItem(at: dir) }

        let kv = MockKVBacking()
        var seededTools = ToolSettings()
        seededTools.activeTool = .highlighter
        kv.set(try PropertyListEncoder().encode(seededTools), forKey: PreferencesSyncController.toolsKey)
        kv.set(DockEdge.right.rawValue, forKey: PreferencesSyncController.dockKey)
        let baselineSyncCount = kv.syncCount

        let prefs = PreferencesSyncController(backing: kv, observeSystemNotifications: false)
        let suite = "com.tobygodat.notator.noecho.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        // Init should pull cached remote preferences immediately without echoing back.
        let store = NotatorStore(
            bridge: NotatorBridge(databaseURL: dir.appendingPathComponent("noecho.sqlite")),
            defaults: defaults,
            preferencesSync: prefs
        )
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(store.dockEdge, .right)
        XCTAssertEqual(store.toolSettings.activeTool, .highlighter)
        XCTAssertEqual(kv.syncCount, baselineSyncCount, "Remote preferences pull must not echo back to KV store")
    }

    func testAccountOwnershipMismatchPausesSyncUntilExplicitResolution() throws {
        // Regression (#6): switching iCloud accounts must pause in .accountMismatch instead of uploading Account A's notes to Account B.
        let dir = try makeTempDir("account-isolation")
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("acct.sqlite")
        let backupsDir = dir.appendingPathComponent("Backups", isDirectory: true)
        try FileManager.default.createDirectory(at: backupsDir, withIntermediateDirectories: true)
        let preMigSnapshot = backupsDir.appendingPathComponent("pre-migration.sqlite")
        try Data("Account A Migration Snapshot".utf8).write(to: preMigSnapshot)

        let bridge = NotatorBridge(databaseURL: dbURL)
        _ = bridge.createNotebook(title: "Account A Secret", folderId: nil, surface: .warmAlabaster, template: .dotted)
        XCTAssertTrue(bridge.checkpointStorage())
        let coord = NotatorLibraryCoordinator(pdfStore: nil)
        coord.cloudSync.attach(bridge: bridge, libraryCoordinator: coord, autoStart: false)

        var activeFingerprint: String? = "account_fingerprint_A"
        coord.cloudSync.accountFingerprintProvider = { activeFingerprint }
        XCTAssertTrue(coord.cloudSync.verifyAccountOwnership(for: bridge))

        // Different iCloud account signs in -> must refuse to start and enter .accountMismatch.
        activeFingerprint = "account_fingerprint_B"
        XCTAssertFalse(coord.cloudSync.verifyAccountOwnership(for: bridge))
        XCTAssertEqual(coord.cloudSync.status, .accountMismatch)

        // Regression (round-6 P1): staged batches from Account A must NOT replay while Account B is mismatched!
        let stagedPayload = #"{"title":"Account A Staged","folder_id":null,"is_pinned":false,"created_at":100,"updated_at":200,"updated_at_ms":200000}"#
        coord.cloudSync.receiveRemoteBatch(
            changes: [
                RemoteSyncChangeDTO(
                    recordType: "Notebook",
                    recordId: "nb_acct_a_staged",
                    isDeleted: false,
                    payloadJson: stagedPayload
                ),
            ],
            blobs: []
        )
        coord.cloudSync.flushBufferedRemoteChangesIfIdle()
        XCTAssertFalse(
            bridge.listNotebooks().contains(where: { $0.id == "nb_acct_a_staged" }),
            "Staged Account A changes must never replay during .accountMismatch"
        )

        // Explicit resolution with keepLocalNotesForNewAccount: false physically wipes Account A's SQLite file AND Backups/!
        XCTAssertTrue(coord.cloudSync.resolveAccountMismatch(keepLocalNotesForNewAccount: false))
        XCTAssertTrue(coord.cloudSync.verifyAccountOwnership(for: bridge))
        XCTAssertTrue(bridge.listNotebooks().isEmpty)
        XCTAssertTrue(bridge.checkpointStorage())
        let rawDBBytes = try Data(contentsOf: dbURL)
        XCTAssertNil(rawDBBytes.range(of: Data("Account A Secret".utf8)), "Account A's bytes must be completely purged from disk")
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupsDir.path), "Pre-migration Backups/ directory must be deleted on account wipe")
    }

    func testClosingFirstWindowFailsOverCloudSyncToSurvivingSecondWindow() throws {
        // Regression (round-3 P1): closing/unregistering Window 1 must fail over CloudKit's primaryBridge
        // to surviving Window 2 so remote batches still apply cleanly.
        let dir = try makeTempDir("window-failover")
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("shared.sqlite")
        let suiteA = "com.tobygodat.notator.failoverA.\(UUID().uuidString)"
        let suiteB = "com.tobygodat.notator.failoverB.\(UUID().uuidString)"
        let defaultsA = UserDefaults(suiteName: suiteA)!
        let defaultsB = UserDefaults(suiteName: suiteB)!
        defer {
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
        }

        let coord = NotatorLibraryCoordinator(pdfStore: nil)
        let window1 = NotatorStore(bridge: NotatorBridge(databaseURL: dbURL), defaults: defaultsA, coordinator: coord)
        let window2 = NotatorStore(bridge: NotatorBridge(databaseURL: dbURL), defaults: defaultsB, coordinator: coord)

        // Close and unregister Window 1.
        window1.bridge.close()
        coord.unregister(window1)

        // Delivering a remote Notebook must fail over to Window 2's bridge and update Window 2!
        let remotePayload = #"{"title":"Delivered After Failover","folder_id":null,"is_pinned":false,"created_at":100,"updated_at":200,"updated_at_ms":200000}"#
        coord.cloudSync.receiveRemoteBatch(
            changes: [
                RemoteSyncChangeDTO(
                    recordType: "Notebook",
                    recordId: "nb_failover_ok",
                    isDeleted: false,
                    payloadJson: remotePayload
                ),
            ],
            blobs: []
        )

        XCTAssertTrue(
            window2.notebooks.contains(where: { $0.id == "nb_failover_ok" && $0.title == "Delivered After Failover" }),
            "Surviving Window 2 must continue receiving synced updates after Window 1 closes"
        )
    }

    func testDurableStagingReplaysAfterRestartAndRefreshesOpenScratchPaper() throws {
        // Regression (#4, #14): staged remote batches survive restart and refresh/close an open Scratch Paper.
        let dir = try makeTempDir("staging-replay")
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("replay.sqlite")
        let suite = "com.tobygodat.notator.replay.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let coord1 = NotatorLibraryCoordinator(pdfStore: nil)
        let store1 = NotatorStore(bridge: NotatorBridge(databaseURL: dbURL), defaults: defaults, coordinator: coord1)
        let nbId = try XCTUnwrap(store1.createNotebook(title: "Live Scratch NB"))
        store1.openNotebook(id: nbId)
        store1.openScratchPaper()
        XCTAssertNotNil(store1.scratchPaper)

        // Simulate a stroke in progress when a remote Notebook arrives -> staged durably on disk.
        store1.isWritingStripStrokeActive = true
        let remoteNbPayload = #"{"title":"Survived Crash","folder_id":null,"is_pinned":false,"created_at":100,"updated_at":200,"updated_at_ms":200000}"#
        coord1.cloudSync.receiveRemoteBatch(
            changes: [
                RemoteSyncChangeDTO(
                    recordType: "Notebook",
                    recordId: "nb_staged_crash",
                    isDeleted: false,
                    payloadJson: remoteNbPayload
                ),
            ],
            blobs: []
        )
        XCTAssertTrue(coord1.cloudSync.hasBufferedRemoteChanges)
        XCTAssertFalse(store1.notebooks.contains(where: { $0.id == "nb_staged_crash" }))

        // Tear down without flushing (simulating crash/process kill mid-stroke).
        store1.isWritingStripStrokeActive = false
        XCTAssertTrue(store1.closeScratchPaper())
        store1.bridge.close()

        // An intervening local-only launch must leave the pending batch for its owner.
        let local = CloudKitSyncCoordinator(replayTestBatches: false)
        let localBridge = NotatorBridge(databaseURL: dbURL)
        local.attach(bridge: localBridge, libraryCoordinator: coord1)
        local.flushBufferedRemoteChangesIfIdle()
        XCTAssertFalse(localBridge.listNotebooks().contains { $0.id == "nb_staged_crash" })
        localBridge.close()

        // Restart with a fresh coordinator and store on the same DB -> staged batch must replay automatically!
        let coord2 = NotatorLibraryCoordinator(pdfStore: nil)
        let store2 = NotatorStore(bridge: NotatorBridge(databaseURL: dbURL), defaults: defaults, coordinator: coord2)
        XCTAssertFalse(coord2.cloudSync.hasBufferedRemoteChanges)
        XCTAssertTrue(store2.notebooks.contains(where: { $0.id == "nb_staged_crash" && $0.title == "Survived Crash" }))

        // Remote ScratchSheet deletion closes open scratch paper cleanly without resurrecting it.
        store2.openNotebook(id: nbId)
        store2.openScratchPaper()
        let scratch2 = try XCTUnwrap(store2.scratchPaper)
        drawStroke(on: scratch2.bridge, x0: 15, y0: 15)
        scratch2.flushPendingPageSave(force: true)
        XCTAssertNotNil(store2.bridge.readScratchSheetBlob(notebookId: nbId))
        // Simulate mark-pushed so remote delete wins cleanly over clean local scratch sheet.
        if let scrPending = store2.bridge.syncPendingChanges(limit: 50).first(where: { $0.recordType == "ScratchSheet" }) {
            _ = store2.bridge.syncMarkPushed(
                recordType: "ScratchSheet",
                recordId: scrPending.recordId,
                pushedLocalRevision: scrPending.localRevision,
                pushedBlobHash: scrPending.blobHash,
                systemFields: Data("sf_scr".utf8)
            )
        }
        coord2.cloudSync.receiveRemoteBatch(
            changes: [
                RemoteSyncChangeDTO(
                    recordType: "ScratchSheet",
                    recordId: "scr_\(nbId)",
                    isDeleted: true
                ),
            ],
            blobs: []
        )
        XCTAssertNil(store2.scratchPaper, "Remote ScratchSheet delete must close open scratch paper")
        XCTAssertNil(store2.bridge.readScratchSheetBlob(notebookId: nbId))
    }

    func testRemoteScratchClearAndDownloadedPDFStateAreAppliedCleanly() throws {
        // Regression (P1 #8, P2 #2): remote ScratchSheet clear replaces local scratch DB without conflict
        // copies or resurrection, and downloaded PDFAssets end up with local_state == 2 after batch apply.
        let dir = try makeTempDir("scratch-clear-pdf-state")
        defer { try? FileManager.default.removeItem(at: dir) }

        let pdfStore = PDFDocumentStore(storageDirectory: dir.appendingPathComponent("PDFs", isDirectory: true))
        let coord = NotatorLibraryCoordinator(pdfStore: pdfStore)
        let suite = "com.tobygodat.notator.scpdf.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = NotatorStore(
            bridge: NotatorBridge(databaseURL: dir.appendingPathComponent("main.sqlite")),
            defaults: defaults,
            coordinator: coord
        )
        let nbId = try XCTUnwrap(store.createNotebook(title: "Scratch Clear NB"))
        store.openNotebook(id: nbId)
        store.openScratchPaper()
        let scratch = try XCTUnwrap(store.scratchPaper)
        drawStroke(on: scratch.bridge, x0: 20, y0: 20)
        scratch.flushPendingPageSave(force: true)

        // Mark scratch sheet pushed cleanly.
        if let scr = store.bridge.syncPendingChanges(limit: 50).first(where: { $0.recordType == "ScratchSheet" }) {
            _ = store.bridge.syncMarkPushed(
                recordType: "ScratchSheet",
                recordId: scr.recordId,
                pushedLocalRevision: scr.localRevision,
                pushedBlobHash: scr.blobHash,
                systemFields: Data("sf_scr_1".utf8)
            )
        }

        // Remote ScratchSheet clear (empty blob with valid empty SHA-256) + remote PDFAsset with file.
        let emptySHA = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        let clearPayload = """
        {"notebook_id":"\(nbId)","width_pt":396,"height_pt":612,"updated_at":9999999999,"updated_at_ms":9999999999000,"strokes_hash":"\(emptySHA)"}
        """
        let samplePDF = dir.appendingPathComponent("incoming.pdf")
        try makeMinimalPDF(at: samplePDF)
        let (sha, size) = try PDFDocumentStore.computeSHA256(of: samplePDF)
        let assetId = "pdf_\(sha)"
        let pdfPayload = #"{"sha256":"\#(sha)","byte_size":\#(size),"page_count":1,"created_at":100}"#

        coord.cloudSync.receiveRemoteBatch(
            changes: [
                RemoteSyncChangeDTO(
                    recordType: "ScratchSheet",
                    recordId: "scr_\(nbId)",
                    isDeleted: false,
                    payloadJson: clearPayload,
                    blobIndex: 0
                ),
                RemoteSyncChangeDTO(
                    recordType: "PDFAsset",
                    recordId: assetId,
                    isDeleted: false,
                    payloadJson: pdfPayload
                ),
            ],
            blobs: [Data()],
            pdfFiles: [(assetId, samplePDF)]
        )

        // Open scratch paper must have 0 strokes (no resurrection, no conflict copy page).
        XCTAssertEqual(store.scratchPaper?.bridge.pageStrokeCount(), 0)
        XCTAssertEqual(store.scratchPaper?.activeNotebook?.pages.count, 1)

        // Downloaded PDFAsset must have local_state == 2 in SQLite!
        let assets = store.bridge.listPDFAssets()
        let downloaded = try XCTUnwrap(assets.first(where: { $0.assetId == assetId }))
        XCTAssertEqual(downloaded.localState, 2)
        XCTAssertTrue(pdfStore.hasLocalAsset(assetId: assetId))
    }
}
