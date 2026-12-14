import CryptoKit
import Foundation
import os

public enum LibraryBackupError: LocalizedError, Sendable {
    case missingDatabase
    case checkpointFailed
    case missingReferencedPDF(String)
    case invalidArchiveFormat
    case unsupportedArchiveVersion(UInt32)
    case checksumMismatch
    case invalidEntryPath(String)
    case truncatedArchive
    case corruptedDatabase
    case restoreReopenFailed
    case pendingRecoveryPreserved

    public var errorDescription: String? {
        switch self {
        case .missingDatabase:
            "The library database could not be found."
        case .checkpointFailed:
            "Could not flush and checkpoint the library database before backup."
        case .missingReferencedPDF(let assetId):
            "Cannot export backup while referenced PDF \"\(assetId)\" is not downloaded to this device."
        case .invalidArchiveFormat:
            "This file is not a valid Notator backup archive."
        case .unsupportedArchiveVersion(let version):
            "This backup was created with a newer version of Notator (format v\(version))."
        case .checksumMismatch:
            "This backup file appears damaged (checksum verification failed)."
        case .invalidEntryPath(let path):
            "The backup contains an invalid file path (\"\(path)\")."
        case .truncatedArchive:
            "This backup file is incomplete or truncated."
        case .corruptedDatabase:
            "The database inside this backup could not be opened."
        case .restoreReopenFailed:
            "The restored library could not be opened; your previous library has been kept."
        case .pendingRecoveryPreserved:
            "A previous backup restore could not finish rolling back; your original library backup is preserved and cannot be overwritten."
        }
    }
}

/// Exports and restores a self-contained, SHA-256 verified, zlib-compressed `.notatorbackup`
/// snapshot containing the checkpointed SQLite library, imported PDFs, and per-notebook scratch paper.
///
/// Binary layout:
///   [0..4)   Magic "NTBK"
///   [4..8)   Format version (UInt32 LE = 1)
///   [8..40)  SHA-256 digest of uncompressed payload
///   [40..)   zlib-compressed payload:
///              [0..4)  Manifest JSON byte length (UInt32 LE)
///              [4..4+L) UTF-8 JSON BackupManifest
///              [4+L..) Concatenated raw file payloads in manifest order
@MainActor
public enum LibraryBackupManager {
    private static let logger = Logger(subsystem: "com.tobygodat.notator", category: "LibraryBackup")
    private static let magic: [UInt8] = Array("NTBK".utf8)
    private static let currentVersion: UInt32 = 1
    private static let headerSize = 4 + 4 + 32

    private struct ManifestEntry: Codable {
        let relativePath: String
        let byteCount: Int
    }

    private struct BackupManifest: Codable {
        let version: UInt32
        let createdAt: Int64
        let files: [ManifestEntry]
    }

    /// Exports a full backup of `databaseURL`, its companion `.scratch` folder, and `pdfStore`
    /// into a temporary `.notatorbackup` file suitable for sharing or saving to Files.
    public static func exportBackup(
        databaseURL: URL,
        pdfStore: PDFDocumentStore = .shared,
        coordinator: NotatorLibraryCoordinator = .shared,
        outputDirectory: URL? = nil
    ) throws -> URL {
        guard coordinator.flushAndCheckpointWithBackgroundTask(for: databaseURL) else {
            throw LibraryBackupError.checkpointFailed
        }

        let fm = FileManager.default
        guard fm.fileExists(atPath: databaseURL.path) else {
            throw LibraryBackupError.missingDatabase
        }

        // Verify all PDFs referenced by active pages are present locally and checkpoint if standalone.
        let referencedPDFs: Set<String>
        if let primary = coordinator.stores(for: databaseURL).first {
            guard let refs = primary.bridge.referencedPDFAssetIDs() else {
                throw LibraryBackupError.corruptedDatabase
            }
            referencedPDFs = refs
        } else {
            let tempBridge = NotatorBridge(databaseURL: databaseURL)
            defer { tempBridge.close() }
            guard tempBridge.isReady else {
                throw LibraryBackupError.corruptedDatabase
            }
            guard tempBridge.checkpointStorage() else {
                throw LibraryBackupError.checkpointFailed
            }
            guard let refs = tempBridge.referencedPDFAssetIDs() else {
                throw LibraryBackupError.corruptedDatabase
            }
            referencedPDFs = refs
        }
        for assetId in referencedPDFs.sorted() where !pdfStore.hasLocalAsset(assetId: assetId) {
            throw LibraryBackupError.missingReferencedPDF(assetId)
        }

        var entries: [(relativePath: String, data: Data)] = []
        entries.append(("notator.sqlite", try Data(contentsOf: databaseURL)))

        // Include PDFs stored under pdfStore.storageDirectory.
        if fm.fileExists(atPath: pdfStore.storageDirectory.path) {
            let pdfFiles = try fm.contentsOfDirectory(
                at: pdfStore.storageDirectory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
            for file in pdfFiles.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
            where file.pathExtension.lowercased() == "pdf" {
                let name = file.lastPathComponent
                let data = try Data(contentsOf: file)
                entries.append(("PDFs/\(name)", data))
            }
        }

        // Include per-notebook scratch paper SQLite databases (checkpointing any stale WAL sidecars).
        let scratchRoot = databaseURL.appendingPathExtension("scratch")
        if fm.fileExists(atPath: scratchRoot.path) {
            let scratchDirs = try fm.contentsOfDirectory(
                at: scratchRoot,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
            for dir in scratchDirs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let paperDB = dir.appendingPathComponent("paper.sqlite")
                guard fm.fileExists(atPath: paperDB.path) else { continue }
                let walPath = paperDB.path + "-wal"
                if fm.fileExists(atPath: walPath) {
                    let tempBridge = NotatorBridge(databaseURL: paperDB)
                    let ok = tempBridge.isReady && tempBridge.checkpointStorage()
                    tempBridge.close()
                    guard ok else {
                        throw LibraryBackupError.checkpointFailed
                    }
                }
                let data = try Data(contentsOf: paperDB)
                entries.append(("scratch/\(dir.lastPathComponent)/paper.sqlite", data))
            }
        }

        let manifest = BackupManifest(
            version: currentVersion,
            createdAt: Int64(Date().timeIntervalSince1970),
            files: entries.map { ManifestEntry(relativePath: $0.relativePath, byteCount: $0.data.count) }
        )
        let manifestData = try JSONEncoder().encode(manifest)

        var payload = Data()
        payload.reserveCapacity(4 + manifestData.count + entries.reduce(0) { $0 + $1.data.count })
        var manifestLenLE = UInt32(manifestData.count).littleEndian
        withUnsafeBytes(of: &manifestLenLE) { payload.append(contentsOf: $0) }
        payload.append(manifestData)
        for entry in entries {
            payload.append(entry.data)
        }

        let digest = SHA256.hash(data: payload)
        let compressed = try (payload as NSData).compressed(using: .zlib) as Data

        var archive = Data()
        archive.reserveCapacity(headerSize + compressed.count)
        archive.append(contentsOf: magic)
        var versionLE = currentVersion.littleEndian
        withUnsafeBytes(of: &versionLE) { archive.append(contentsOf: $0) }
        archive.append(contentsOf: digest)
        archive.append(compressed)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let fileName = "Notator-Backup-\(formatter.string(from: Date())).notatorbackup"
        let destDir = outputDirectory ?? fm.temporaryDirectory
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        let destURL = destDir.appendingPathComponent(fileName)
        try archive.write(to: destURL, options: .atomic)

        Self.logger.info("Exported backup (\(entries.count, privacy: .public) files, \(archive.count, privacy: .public) bytes)")
        return destURL
    }

    /// Validates, stages, verifies SQLite integrity, and atomically restores a `.notatorbackup`
    /// archive over `databaseURL` and `pdfStore` using `coordinator` (rolling back on error).
    public static func restoreBackup(
        from archiveURL: URL,
        databaseURL: URL,
        pdfStore: PDFDocumentStore = .shared,
        coordinator: NotatorLibraryCoordinator = .shared
    ) throws {
        let didAccess = archiveURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                archiveURL.stopAccessingSecurityScopedResource()
            }
        }

        let archive = try Data(contentsOf: archiveURL)
        let extracted = try decodeAndVerifyArchive(archive)

        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory
            .appendingPathComponent("notator-restore-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        let stagedDB = stagingDir.appendingPathComponent("notator.sqlite")
        let stagedPDFs = stagingDir.appendingPathComponent("PDFs", isDirectory: true)
        let stagedScratch = stagingDir.appendingPathComponent("scratch", isDirectory: true)

        var wroteDB = false
        for (relativePath, data) in extracted {
            if relativePath == "notator.sqlite" {
                try data.write(to: stagedDB, options: .atomic)
                wroteDB = true
            } else if relativePath.hasPrefix("PDFs/") {
                let name = String(relativePath.dropFirst("PDFs/".count))
                try fm.createDirectory(at: stagedPDFs, withIntermediateDirectories: true)
                try data.write(to: stagedPDFs.appendingPathComponent(name), options: .atomic)
            } else if relativePath.hasPrefix("scratch/") {
                let tail = String(relativePath.dropFirst("scratch/".count))
                let parts = tail.split(separator: "/")
                guard parts.count == 2, parts[1] == "paper.sqlite" else {
                    throw LibraryBackupError.invalidEntryPath(relativePath)
                }
                let dir = stagedScratch.appendingPathComponent(String(parts[0]), isDirectory: true)
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                try data.write(to: dir.appendingPathComponent("paper.sqlite"), options: .atomic)
            }
        }

        guard wroteDB else {
            throw LibraryBackupError.missingDatabase
        }

        // Verify the extracted database is a real SQLite 3 file (rejects 0-byte or truncated files
        // before NotatorBridge/SQLite could auto-initialize a fresh empty schema inside it).
        let sqliteMagic = Data("SQLite format 3\0".utf8)
        let stagedHeader: Data
        do {
            let handle = try FileHandle(forReadingFrom: stagedDB)
            defer { try? handle.close() }
            stagedHeader = try handle.read(upToCount: 100) ?? Data()
        } catch {
            throw LibraryBackupError.corruptedDatabase
        }
        guard stagedHeader.count >= 100, stagedHeader.prefix(16) == sqliteMagic else {
            throw LibraryBackupError.corruptedDatabase
        }

        // Verify the extracted SQLite DB opens cleanly, checkpoints cleanly, and contains all
        // core Notator application tables before touching live user data.
        let verifyBridge = NotatorBridge(databaseURL: stagedDB)
        defer { verifyBridge.close() }
        guard verifyBridge.isReady,
              verifyBridge.checkpointStorage(),
              verifyBridge.referencedPDFAssetIDs() != nil else {
            throw LibraryBackupError.corruptedDatabase
        }
        _ = verifyBridge.listNotebooks()
        guard verifyBridge.lastError() == nil else { throw LibraryBackupError.corruptedDatabase }
        _ = verifyBridge.listFolders()
        guard verifyBridge.lastError() == nil else { throw LibraryBackupError.corruptedDatabase }
        _ = verifyBridge.listTags()
        guard verifyBridge.lastError() == nil else { throw LibraryBackupError.corruptedDatabase }
        verifyBridge.close()

        let scratchRoot = databaseURL.appendingPathExtension("scratch")
        let rollbackDir = Self.restoreJournalDirectory(for: databaseURL)
        // Attempt recovery if a prior restore journal exists; if recovery could not finish
        // (for example, an undeletable replacement WAL), NEVER delete the preserved original!
        if fm.fileExists(atPath: rollbackDir.path) {
            Self.recoverInterruptedRestoreIfNeeded(databaseURL: databaseURL)
            if fm.fileExists(atPath: rollbackDir.path) {
                throw LibraryBackupError.pendingRecoveryPreserved
            }
        }
        try fm.createDirectory(at: rollbackDir, withIntermediateDirectories: true)

        let liveFilesToSwap: [(live: URL, backup: URL)] = [
            (databaseURL, rollbackDir.appendingPathComponent("notator.sqlite")),
            (URL(fileURLWithPath: databaseURL.path + "-wal"), rollbackDir.appendingPathComponent("notator.sqlite-wal")),
            (URL(fileURLWithPath: databaseURL.path + "-shm"), rollbackDir.appendingPathComponent("notator.sqlite-shm")),
            (pdfStore.storageDirectory, rollbackDir.appendingPathComponent("PDFs")),
            (scratchRoot, rollbackDir.appendingPathComponent("scratch")),
        ]
        var replacements: [(staged: URL, target: URL)] = [(stagedDB, databaseURL)]
        if fm.fileExists(atPath: stagedPDFs.path) {
            replacements.append((stagedPDFs, pdfStore.storageDirectory))
        }
        if fm.fileExists(atPath: stagedScratch.path) {
            replacements.append((stagedScratch, scratchRoot))
        }

        // Persist a durable crash-recovery journal in the same container directory BEFORE moving
        // any live files so process termination mid-swap automatically recovers the original library.
        let journal = RestoreJournal(
            targetDatabasePath: databaseURL.standardizedFileURL.path,
            pairs: liveFilesToSwap.map { RestoreJournalPair(livePath: $0.live.path, backupPath: $0.backup.path) },
            replacementTargetPaths: replacements.map { $0.target.path }
        )
        let journalURL = rollbackDir.appendingPathComponent("journal.json")
        try JSONEncoder().encode(journal).write(to: journalURL, options: .atomic)

        let walSidecars: [URL] = [
            URL(fileURLWithPath: databaseURL.path + "-wal"),
            URL(fileURLWithPath: databaseURL.path + "-shm"),
        ]
        var swapOutcome: SwapOutcome?
        var preserveRollbackDir = false

        do {
            try coordinator.performCoordinatedDatabaseSwap(
                for: databaseURL,
                swapFiles: {
                    try fm.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.createDirectory(at: pdfStore.storageDirectory.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let result = try Self.performAtomicFileSwap(
                        liveFilesToSwap: liveFilesToSwap,
                        replacements: replacements,
                        sidecarsToClearOnRollback: walSidecars,
                        fileExists: { fm.fileExists(atPath: $0) },
                        moveItem: { try fm.moveItem(at: $0, to: $1) },
                        removeItem: { try fm.removeItem(at: $0) }
                    )
                    swapOutcome = result
                },
                rollbackFiles: {
                    guard let outcome = swapOutcome else { return }
                    let rolledBackCleanly = Self.rollbackSwap(
                        installedTargets: outcome.installedTargets,
                        movedOriginals: outcome.movedOriginals,
                        sidecarsToClear: walSidecars,
                        fileExists: { fm.fileExists(atPath: $0) },
                        moveItem: { try fm.moveItem(at: $0, to: $1) },
                        removeItem: { try fm.removeItem(at: $0) }
                    )
                    if !rolledBackCleanly {
                        preserveRollbackDir = true
                        Self.logger.error("Rollback could not restore every file; preserving rollback backup at \(rollbackDir.path, privacy: .public)")
                    }
                }
            )
            if !preserveRollbackDir {
                try? fm.removeItem(at: rollbackDir)
            }
        } catch let swapFailure as AtomicSwapFailure {
            if swapFailure.rollbackSucceeded {
                try? fm.removeItem(at: rollbackDir)
            } else {
                Self.logger.error("Atomic swap rollback incomplete; preserving rollback backup at \(rollbackDir.path, privacy: .public)")
            }
            throw swapFailure.underlyingError
        } catch {
            if !preserveRollbackDir {
                try? fm.removeItem(at: rollbackDir)
            }
            throw error
        }

        Self.logger.info("Restored library backup cleanly from \(archiveURL.lastPathComponent, privacy: .public)")
    }

    private struct RestoreJournalPair: Codable {
        let livePath: String
        let backupPath: String
    }

    private struct RestoreJournal: Codable {
        let targetDatabasePath: String
        let pairs: [RestoreJournalPair]
        let replacementTargetPaths: [String]
    }

    static func restoreJournalDirectory(for databaseURL: URL) -> URL {
        databaseURL
            .deletingLastPathComponent()
            .appendingPathComponent(".notator-restore-journal", isDirectory: true)
    }

    /// Recovers the original library if a previous backup restore was interrupted by process
    /// termination before completing and removing its durable swap journal.
    public static func recoverInterruptedRestoreIfNeeded(databaseURL: URL) {
        guard databaseURL.path != ":memory:" else { return }
        let fm = FileManager.default
        let journalDir = restoreJournalDirectory(for: databaseURL)
        let journalURL = journalDir.appendingPathComponent("journal.json")
        guard fm.fileExists(atPath: journalURL.path),
              let data = try? Data(contentsOf: journalURL),
              let journal = try? JSONDecoder().decode(RestoreJournal.self, from: data),
              journal.targetDatabasePath == databaseURL.standardizedFileURL.path else {
            return
        }

        Self.logger.warning("Detected interrupted backup restore journal at \(journalDir.path, privacy: .public); rolling back to original library")
        var allRestored = true

        // Clear any replacement -wal / -shm sidecars before restoring the original main DB so
        // a replacement WAL can NEVER be replayed onto the original database.
        let mainBackupExists = journal.pairs.contains {
            $0.livePath == databaseURL.path && fm.fileExists(atPath: $0.backupPath)
        }
        var walClearFailed = false
        if mainBackupExists {
            for sidecarPath in [databaseURL.path + "-wal", databaseURL.path + "-shm"]
            where fm.fileExists(atPath: sidecarPath) {
                do {
                    try fm.removeItem(atPath: sidecarPath)
                } catch {
                    allRestored = false
                    walClearFailed = true
                }
            }
        }

        // Remove any replacement targets whose original backup exists, then restore originals.
        // If clearing a replacement WAL/SHM sidecar failed, DO NOT restore the original main DB
        // next to the lingering replacement WAL (keep the original safely in the journal dir).
        for pair in journal.pairs.reversed() where fm.fileExists(atPath: pair.backupPath) {
            if walClearFailed && (
                pair.livePath == databaseURL.path
                    || pair.livePath == databaseURL.path + "-wal"
                    || pair.livePath == databaseURL.path + "-shm"
            ) {
                continue
            }
            let liveURL = URL(fileURLWithPath: pair.livePath)
            let backupURL = URL(fileURLWithPath: pair.backupPath)
            if fm.fileExists(atPath: liveURL.path) {
                do {
                    try fm.removeItem(at: liveURL)
                } catch {
                    allRestored = false
                    continue
                }
            }
            do {
                try fm.moveItem(at: backupURL, to: liveURL)
            } catch {
                allRestored = false
            }
        }
        if allRestored {
            try? fm.removeItem(at: journalDir)
        } else {
            Self.logger.error("Interrupted restore recovery could not move every file; preserving journal at \(journalDir.path, privacy: .public)")
        }
    }

    struct SwapOutcome {
        let movedOriginals: [(live: URL, backup: URL)]
        let installedTargets: [URL]
    }

    struct AtomicSwapFailure: Error {
        let underlyingError: Error
        let rollbackSucceeded: Bool
    }

    /// Moves existing live files to backup locations, installs staged replacements, and rolls back
    /// ONLY newly installed targets and already-moved originals if any step fails.
    static func performAtomicFileSwap(
        liveFilesToSwap: [(live: URL, backup: URL)],
        replacements: [(staged: URL, target: URL)],
        sidecarsToClearOnRollback: [URL] = [],
        fileExists: (String) -> Bool,
        moveItem: (URL, URL) throws -> Void,
        removeItem: (URL) throws -> Void
    ) throws -> SwapOutcome {
        var movedOriginals: [(live: URL, backup: URL)] = []
        var installedTargets: [URL] = []

        do {
            for pair in liveFilesToSwap where fileExists(pair.live.path) {
                try moveItem(pair.live, pair.backup)
                movedOriginals.append(pair)
            }
            for item in replacements {
                try moveItem(item.staged, item.target)
                installedTargets.append(item.target)
            }
            return SwapOutcome(movedOriginals: movedOriginals, installedTargets: installedTargets)
        } catch {
            let rollbackOK = rollbackSwap(
                installedTargets: installedTargets,
                movedOriginals: movedOriginals,
                sidecarsToClear: sidecarsToClearOnRollback,
                fileExists: fileExists,
                moveItem: moveItem,
                removeItem: removeItem
            )
            throw AtomicSwapFailure(underlyingError: error, rollbackSucceeded: rollbackOK)
        }
    }

    @discardableResult
    static func rollbackSwap(
        installedTargets: [URL],
        movedOriginals: [(live: URL, backup: URL)],
        sidecarsToClear: [URL] = [],
        fileExists: (String) -> Bool,
        moveItem: (URL, URL) throws -> Void,
        removeItem: (URL) throws -> Void
    ) -> Bool {
        var allSucceeded = true
        var sidecarClearFailed = false
        // Remove any replacement SQLite WAL/SHM sidecars if the replacement DB was installed
        // so replacement WAL frames can never replay onto the restored original DB.
        if !installedTargets.isEmpty {
            for sidecar in sidecarsToClear where fileExists(sidecar.path) {
                do {
                    try removeItem(sidecar)
                } catch {
                    allSucceeded = false
                    sidecarClearFailed = true
                }
            }
        }
        // If clearing a replacement WAL/SHM sidecar failed, abort restoring the SQLite DB next to
        // the lingering replacement WAL so the original stays safely preserved in rollback storage.
        let blockedPaths: Set<String> = sidecarClearFailed
            ? Set(sidecarsToClear.flatMap { sidecar -> [String] in
                let p = sidecar.path
                if p.hasSuffix("-wal") {
                    return [p, String(p.dropLast(4))]
                } else if p.hasSuffix("-shm") {
                    return [p, String(p.dropLast(4))]
                }
                return [p]
            })
            : []

        // Remove ONLY replacement items that were actually installed; untouched live originals stay untouched.
        for target in installedTargets.reversed() where fileExists(target.path) {
            if blockedPaths.contains(target.path) {
                continue
            }
            do {
                try removeItem(target)
            } catch {
                allSucceeded = false
            }
        }
        // Restore every original that was moved into rollback storage (skipping DB paths blocked by a lingering WAL).
        for pair in movedOriginals.reversed() where fileExists(pair.backup.path) {
            if blockedPaths.contains(pair.live.path) {
                continue
            }
            do {
                try moveItem(pair.backup, pair.live)
            } catch {
                allSucceeded = false
            }
        }
        return allSucceeded
    }

    private static func decodeAndVerifyArchive(_ archive: Data) throws -> [(relativePath: String, data: Data)] {
        guard archive.count > headerSize else {
            throw LibraryBackupError.invalidArchiveFormat
        }
        guard Array(archive.prefix(4)) == magic else {
            throw LibraryBackupError.invalidArchiveFormat
        }

        let version = archive[4..<8].withUnsafeBytes { raw -> UInt32 in
            raw.loadUnaligned(as: UInt32.self).littleEndian
        }
        guard version == currentVersion else {
            throw LibraryBackupError.unsupportedArchiveVersion(version)
        }

        let expectedDigest = Data(archive[8..<40])
        let compressedPayload = Data(archive[40...])
        let payload: Data
        do {
            payload = try (compressedPayload as NSData).decompressed(using: .zlib) as Data
        } catch {
            throw LibraryBackupError.invalidArchiveFormat
        }

        let actualDigest = Data(SHA256.hash(data: payload))
        guard actualDigest == expectedDigest else {
            throw LibraryBackupError.checksumMismatch
        }

        guard payload.count >= 4 else {
            throw LibraryBackupError.truncatedArchive
        }
        let manifestLen = Int(payload[0..<4].withUnsafeBytes { raw -> UInt32 in
            raw.loadUnaligned(as: UInt32.self).littleEndian
        })
        guard manifestLen > 0, 4 + manifestLen <= payload.count else {
            throw LibraryBackupError.truncatedArchive
        }

        let manifestData = payload[4..<(4 + manifestLen)]
        let manifest: BackupManifest
        do {
            manifest = try JSONDecoder().decode(BackupManifest.self, from: manifestData)
        } catch {
            throw LibraryBackupError.invalidArchiveFormat
        }
        guard manifest.version == currentVersion else {
            throw LibraryBackupError.unsupportedArchiveVersion(manifest.version)
        }

        var cursor = 4 + manifestLen
        var results: [(relativePath: String, data: Data)] = []
        results.reserveCapacity(manifest.files.count)

        for entry in manifest.files {
            guard isAllowedRelativePath(entry.relativePath) else {
                throw LibraryBackupError.invalidEntryPath(entry.relativePath)
            }
            guard entry.byteCount >= 0, cursor + entry.byteCount <= payload.count else {
                throw LibraryBackupError.truncatedArchive
            }
            let slice = Data(payload[cursor..<(cursor + entry.byteCount)])
            cursor += entry.byteCount
            results.append((entry.relativePath, slice))
        }

        guard cursor == payload.count else {
            throw LibraryBackupError.truncatedArchive
        }
        return results
    }

    private static func isAllowedRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains(".."), !path.contains("\\") else {
            return false
        }
        if path == "notator.sqlite" {
            return true
        }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        if parts.count == 2, parts[0] == "PDFs", !parts[1].isEmpty, parts[1].lowercased().hasSuffix(".pdf") {
            return true
        }
        if parts.count == 3, parts[0] == "scratch", !parts[1].isEmpty, parts[2] == "paper.sqlite" {
            return true
        }
        return false
    }
}
