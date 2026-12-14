import CNotatorCore
import CoreGraphics
import Foundation
import XCTest
@testable import NotatorApp

@MainActor
final class DurabilityAndBackupTests: XCTestCase {
    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("notator-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suite = "com.tobygodat.notator.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (defaults, suite)
    }

    private func makeMinimalPDF(at url: URL, red: CGFloat = 0.95) throws {
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let consumer = CGDataConsumer(url: url as CFURL),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            XCTFail("Failed creating PDF context")
            return
        }
        ctx.beginPDFPage(nil)
        ctx.setFillColor(red: red, green: 0.95, blue: 0.92, alpha: 1.0)
        ctx.fill(mediaBox)
        ctx.endPDFPage()
        ctx.closePDF()
    }

    private func drawSingleStroke(on bridge: NotatorBridge, x0: Float = 40, y0: Float = 50) {
        let s0 = NotatorInputSample(
            x: x0, y: y0, timestamp: 1.0, force: 0.6, altitude: .pi / 3,
            azimuth_x: 1, azimuth_y: 0, roll_angle: 0, estimation_id: 0,
            is_predicted: 0, _pad: (0, 0, 0, 0, 0, 0, 0)
        )
        let s1 = NotatorInputSample(
            x: x0 + 100, y: y0 + 12, timestamp: 1.02, force: 0.6, altitude: .pi / 3,
            azimuth_x: 1, azimuth_y: 0, roll_angle: 0, estimation_id: 0,
            is_predicted: 0, _pad: (0, 0, 0, 0, 0, 0, 0)
        )
        _ = bridge.strokeBegin(s0)
        _ = bridge.strokeAppend([s1])
        _ = bridge.strokeEnd()
    }

    func testMultiWindowCoordinatorSyncsLibraryAndPageSavesAcrossSiblings() throws {
        let dir = try makeTempDir("multiwindow")
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("notator.sqlite")
        let (defaultsA, suiteA) = makeIsolatedDefaults()
        let (defaultsB, suiteB) = makeIsolatedDefaults()
        defer {
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
        }

        let coordinator = NotatorLibraryCoordinator(pdfStore: nil)
        let windowA = NotatorStore(bridge: NotatorBridge(databaseURL: dbURL), defaults: defaultsA, coordinator: coordinator)
        let windowB = NotatorStore(bridge: NotatorBridge(databaseURL: dbURL), defaults: defaultsB, coordinator: coordinator)

        let createdId = try XCTUnwrap(windowA.createNotebook(title: "Shared From A"))
        XCTAssertTrue(windowB.notebooks.contains(where: { $0.id == createdId && $0.title == "Shared From A" }))

        windowA.renameNotebook(id: createdId, newTitle: "Renamed In A")
        XCTAssertTrue(windowB.notebooks.contains(where: { $0.id == createdId && $0.title == "Renamed In A" }))

        // Open the same notebook in both windows, draw on Window A, flush, and verify Window B reloads the stroke.
        windowA.openNotebook(id: createdId)
        windowB.openNotebook(id: createdId)
        XCTAssertEqual(windowB.bridge.pageStrokeCount(), 0)

        drawSingleStroke(on: windowA.bridge)
        windowA.flushPendingPageSave(force: true)
        XCTAssertEqual(windowB.bridge.pageStrokeCount(), 1)

        // Background flush + WAL checkpoint succeeds cleanly across both windows.
        XCTAssertTrue(coordinator.flushAndCheckpointWithBackgroundTask(for: dbURL))

        // Deleting in Window A clears active notebook in Window B cleanly.
        windowA.deleteNotebook(id: createdId)
        XCTAssertNil(windowB.activeNotebook)
        XCTAssertFalse(windowB.notebooks.contains(where: { $0.id == createdId }))
    }

    func testOrphanedPDFPruningKeepsReferencedDuplicatesAndDeletesOrphans() throws {
        let dir = try makeTempDir("pdfgc")
        defer { try? FileManager.default.removeItem(at: dir) }

        let pdfDir = dir.appendingPathComponent("PDFs", isDirectory: true)
        let pdfStore = PDFDocumentStore(storageDirectory: pdfDir)
        let sourcePDF = dir.appendingPathComponent("sample.pdf")
        let orphanPDF = dir.appendingPathComponent("orphan.pdf")
        try makeMinimalPDF(at: sourcePDF, red: 0.95)
        try makeMinimalPDF(at: orphanPDF, red: 0.50)

        let imported = try pdfStore.importPDF(from: sourcePDF)
        let orphan = try pdfStore.importPDF(from: orphanPDF)
        XCTAssertNotEqual(imported.assetId, orphan.assetId)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pdfStore.assetURL(for: imported.assetId).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: pdfStore.assetURL(for: orphan.assetId).path))

        let dbURL = dir.appendingPathComponent("notator.sqlite")
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let coordinator = NotatorLibraryCoordinator(pdfStore: pdfStore)
        let bridge = NotatorBridge(databaseURL: dbURL)
        let nbId = try XCTUnwrap(bridge.createNotebook(title: "PDF Book", folderId: nil, surface: .purePaper, template: .blank))
        let pageId = try XCTUnwrap(bridge.getNotebookDetail(id: nbId)?.firstPageId)
        XCTAssertTrue(bridge.setPagePDFBackground(pageId: pageId, pdfAssetId: imported.assetId, pdfPageIndex: 0))

        // Starting NotatorStore prunes the unreferenced orphan PDF while keeping the referenced one.
        let store = NotatorStore(bridge: bridge, defaults: defaults, coordinator: coordinator)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pdfStore.assetURL(for: imported.assetId).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: pdfStore.assetURL(for: orphan.assetId).path))

        // Duplicating shares the same PDF asset; deleting the original must keep the PDF file.
        store.duplicateNotebook(id: nbId)
        let dupId = try XCTUnwrap(store.notebooks.first(where: { $0.id != nbId && $0.title == "PDF Book Copy" })?.id)
        store.deleteNotebook(id: nbId)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pdfStore.assetURL(for: imported.assetId).path))

        // Deleting the last referencing notebook removes the PDF file.
        store.deleteNotebook(id: dupId)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pdfStore.assetURL(for: imported.assetId).path))
    }

    func testLibraryBackupExportRestoreAndTamperRejection() throws {
        let dir = try makeTempDir("backup")
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("notator.sqlite")
        let pdfStore = PDFDocumentStore(storageDirectory: dir.appendingPathComponent("PDFs", isDirectory: true))
        let coordinator = NotatorLibraryCoordinator(pdfStore: pdfStore)
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = NotatorStore(bridge: NotatorBridge(databaseURL: dbURL), defaults: defaults, coordinator: coordinator)
        let nbId = try XCTUnwrap(store.createNotebook(title: "Physics Lecture"))
        store.openNotebook(id: nbId)
        drawSingleStroke(on: store.bridge)
        store.flushPendingPageSave(force: true)

        // Add a PDF asset and attach it to the notebook.
        let sourcePDF = dir.appendingPathComponent("slides.pdf")
        try makeMinimalPDF(at: sourcePDF)
        let pdfInfo = try pdfStore.importPDF(from: sourcePDF)
        let pageId = try XCTUnwrap(store.activePage?.id)
        XCTAssertTrue(store.bridge.setPagePDFBackground(pageId: pageId, pdfAssetId: pdfInfo.assetId, pdfPageIndex: 0))

        // Add a scratch paper stroke for this notebook.
        store.openScratchPaper()
        let scratch = try XCTUnwrap(store.scratchPaper)
        drawSingleStroke(on: scratch.bridge, x0: 20, y0: 20)
        scratch.flushPendingPageSave(force: true)
        XCTAssertTrue(store.closeScratchPaper())

        // Export backup archive.
        let archiveURL = try XCTUnwrap(store.exportLibraryBackup(pdfStore: pdfStore))
        defer { try? FileManager.default.removeItem(at: archiveURL) }
        XCTAssertEqual(archiveURL.pathExtension, "notatorbackup")

        // Mutate live library (delete Physics Lecture + create a different note).
        store.deleteNotebook(id: nbId)
        _ = store.createNotebook(title: "Temporary Note")
        XCTAssertFalse(store.notebooks.contains(where: { $0.id == nbId }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: pdfStore.assetURL(for: pdfInfo.assetId).path))

        // Tampered archive must be rejected without disturbing live state.
        var tamperedData = try Data(contentsOf: archiveURL)
        tamperedData[tamperedData.count - 1] ^= 0xFF
        let tamperedURL = dir.appendingPathComponent("tampered.notatorbackup")
        try tamperedData.write(to: tamperedURL)
        XCTAssertFalse(store.restoreLibraryBackup(from: tamperedURL, pdfStore: pdfStore))
        XCTAssertNotNil(store.backupError)
        XCTAssertTrue(store.notebooks.contains(where: { $0.title == "Temporary Note" }))

        // Restoring the valid archive brings back the notebook, ink, PDF, and scratch paper.
        XCTAssertTrue(store.restoreLibraryBackup(from: archiveURL, pdfStore: pdfStore))
        XCTAssertNil(store.backupError)
        XCTAssertTrue(store.notebooks.contains(where: { $0.id == nbId && $0.title == "Physics Lecture" }))
        XCTAssertFalse(store.notebooks.contains(where: { $0.title == "Temporary Note" }))
        XCTAssertTrue(FileManager.default.fileExists(atPath: pdfStore.assetURL(for: pdfInfo.assetId).path))

        store.openNotebook(id: nbId)
        XCTAssertEqual(store.bridge.pageStrokeCount(), 1)
        store.openScratchPaper()
        XCTAssertEqual(store.scratchPaper?.bridge.pageStrokeCount(), 1)
    }

    func testAtomicFileSwapRollbackPreservesUntouchedLiveFiles() throws {
        // Regression (#1): injected failure on move #1 and move #2 must leave every untouched live file intact.
        enum TestIOError: Error { case injected }

        for failAtCall in [1, 2, 3] {
            var fs: Set<String> = ["/live/db", "/live/pdfs", "/live/scratch", "/staged/db", "/staged/pdfs"]
            var moveCalls = 0
            let pairs: [(live: URL, backup: URL)] = [
                (URL(fileURLWithPath: "/live/db"), URL(fileURLWithPath: "/rollback/db")),
                (URL(fileURLWithPath: "/live/pdfs"), URL(fileURLWithPath: "/rollback/pdfs")),
                (URL(fileURLWithPath: "/live/scratch"), URL(fileURLWithPath: "/rollback/scratch")),
            ]
            let replacements: [(staged: URL, target: URL)] = [
                (URL(fileURLWithPath: "/staged/db"), URL(fileURLWithPath: "/live/db")),
                (URL(fileURLWithPath: "/staged/pdfs"), URL(fileURLWithPath: "/live/pdfs")),
            ]

            XCTAssertThrowsError(
                try LibraryBackupManager.performAtomicFileSwap(
                    liveFilesToSwap: pairs,
                    replacements: replacements,
                    fileExists: { fs.contains($0) },
                    moveItem: { src, dst in
                        moveCalls += 1
                        if moveCalls == failAtCall {
                            throw TestIOError.injected
                        }
                        XCTAssertTrue(fs.remove(src.path) != nil)
                        fs.insert(dst.path)
                    },
                    removeItem: { url in
                        XCTAssertTrue(fs.remove(url.path) != nil)
                    }
                )
            )
            XCTAssertTrue(fs.contains("/live/db"), "live db missing after failure at call \(failAtCall)")
            XCTAssertTrue(fs.contains("/live/pdfs"), "live pdfs missing after failure at call \(failAtCall)")
            XCTAssertTrue(fs.contains("/live/scratch"), "live scratch missing after failure at call \(failAtCall)")
        }

        // Regression (round-4 P1): if deleting replacement -wal fails during rollback, rollback must NOT
        // move the original DB back next to the lingering replacement WAL (keep original safely in rollback).
        let liveDB = URL(fileURLWithPath: "/live/notator.sqlite")
        let liveWAL = URL(fileURLWithPath: "/live/notator.sqlite-wal")
        let backupDB = URL(fileURLWithPath: "/rollback/notator.sqlite")
        var fs2: Set<String> = [liveDB.path, liveWAL.path, backupDB.path]
        let ok = LibraryBackupManager.rollbackSwap(
            installedTargets: [liveDB],
            movedOriginals: [(live: liveDB, backup: backupDB)],
            sidecarsToClear: [liveWAL],
            fileExists: { fs2.contains($0) },
            moveItem: { src, dst in
                fs2.remove(src.path)
                fs2.insert(dst.path)
            },
            removeItem: { url in
                if url.path == liveWAL.path {
                    throw TestIOError.injected
                }
                fs2.remove(url.path)
            }
        )
        XCTAssertFalse(ok)
        XCTAssertTrue(fs2.contains(backupDB.path), "Original DB must stay safely preserved in rollback when -wal deletion fails")
    }

    func testBackupExportFailsWhenReferencedPDFIsMissing() throws {
        // Regression (#7): cloud-only / missing referenced PDF must fail export instead of producing an incomplete backup.
        let dir = try makeTempDir("backup-missing-pdf")
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("notator.sqlite")
        let pdfStore = PDFDocumentStore(storageDirectory: dir.appendingPathComponent("PDFs", isDirectory: true))
        let coordinator = NotatorLibraryCoordinator(pdfStore: pdfStore)
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = NotatorStore(bridge: NotatorBridge(databaseURL: dbURL), defaults: defaults, coordinator: coordinator)
        let nbId = try XCTUnwrap(store.createNotebook(title: "Cloud PDF Note"))
        store.openNotebook(id: nbId)
        let pageId = try XCTUnwrap(store.activePage?.id)
        XCTAssertTrue(store.bridge.setPagePDFBackground(pageId: pageId, pdfAssetId: "pdf_missing_cloud_only", pdfPageIndex: 0))

        XCTAssertThrowsError(
            try LibraryBackupManager.exportBackup(
                databaseURL: dbURL,
                pdfStore: pdfStore,
                coordinator: coordinator
            )
        ) { error in
            guard case LibraryBackupError.missingReferencedPDF(let assetId) = error else {
                XCTFail("Expected missingReferencedPDF, got \(error)")
                return
            }
            XCTAssertEqual(assetId, "pdf_missing_cloud_only")
        }
    }

    func testInterruptedRestoreJournalRecoversOriginalLibraryAndClearsReplacementWAL() throws {
        // Regression (P1 #10 & round-3 WAL replay): if process terminates after moving checkpointed
        // original DB into .notator-restore-journal and leaving a replacement DB + replacement -wal
        // at live paths, recovery must remove replacement -wal/-shm before restoring the original DB.
        let dir = try makeTempDir("journal-recovery")
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("notator.sqlite")
        let bridge1 = NotatorBridge(databaseURL: dbURL)
        let nbId = try XCTUnwrap(bridge1.createNotebook(title: "Pre-Crash Original", folderId: nil, surface: .warmAlabaster, template: .dotted))
        XCTAssertTrue(bridge1.checkpointStorage())
        bridge1.close()

        let fm = FileManager.default
        let journalDir = LibraryBackupManager.restoreJournalDirectory(for: dbURL)
        try fm.createDirectory(at: journalDir, withIntermediateDirectories: true)
        let backupDB = journalDir.appendingPathComponent("notator.sqlite")
        try fm.moveItem(at: dbURL, to: backupDB)
        XCTAssertFalse(fm.fileExists(atPath: dbURL.path))

        // Place a replacement DB that has an uncheckpointed -wal sidecar at live paths.
        let replacementBridge = NotatorBridge(databaseURL: dbURL)
        _ = replacementBridge.createNotebook(title: "REPLACEMENT WAL", folderId: nil, surface: .warmAlabaster, template: .dotted)
        // Copy the replacement DB + WAL before closing so a live -wal exists during crash recovery.
        let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
        let savedWalData = try? Data(contentsOf: walURL)
        replacementBridge.close()
        if let savedWalData, !savedWalData.isEmpty {
            try savedWalData.write(to: walURL)
        } else {
            try Data("stale-wal-bytes".utf8).write(to: walURL)
        }
        XCTAssertTrue(fm.fileExists(atPath: walURL.path))

        let journalJSON = """
        {
          "targetDatabasePath": "\(dbURL.standardizedFileURL.path)",
          "pairs": [
            { "livePath": "\(dbURL.path)", "backupPath": "\(backupDB.path)" }
          ],
          "replacementTargetPaths": ["\(dbURL.path)"]
        }
        """
        try Data(journalJSON.utf8).write(to: journalDir.appendingPathComponent("journal.json"))

        // Opening a fresh bridge simulates next app launch -> must clear replacement WAL and recover original DB.
        let recovered = NotatorBridge(databaseURL: dbURL)
        defer { recovered.close() }
        XCTAssertTrue(recovered.isReady)
        let names = recovered.listNotebooks().map(\.title)
        XCTAssertTrue(names.contains("Pre-Crash Original"))
        XCTAssertFalse(names.contains("REPLACEMENT WAL"))
        XCTAssertTrue(recovered.listNotebooks().contains(where: { $0.id == nbId }))
        XCTAssertFalse(fm.fileExists(atPath: journalDir.path))
    }
}
