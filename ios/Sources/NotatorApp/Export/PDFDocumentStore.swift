import CoreGraphics
import CryptoKit
import Foundation
import Metal
#if canImport(UIKit)
import UIKit
#endif

/// Metadata extracted from a newly imported PDF document.
public struct ImportedPDFInfo: Sendable {
    public let assetId: String
    public let title: String
    public let pageSizes: [CGSize]
    public let sha256: String
    public let byteSize: Int64
    public let wasNewlyCreated: Bool

    public init(
        assetId: String,
        title: String,
        pageSizes: [CGSize],
        sha256: String = "",
        byteSize: Int64 = 0,
        wasNewlyCreated: Bool = true
    ) {
        self.assetId = assetId
        self.title = title
        self.pageSizes = pageSizes
        self.sha256 = sha256
        self.byteSize = byteSize
        self.wasNewlyCreated = wasNewlyCreated
    }
}

/// Errors thrown while importing or validating PDF assets.
public enum PDFDocumentStoreError: LocalizedError, Sendable {
    case unreadableDocument(URL)
    case encryptedDocument(URL)
    case emptyDocument(URL)

    public var errorDescription: String? {
        switch self {
        case .unreadableDocument(let url):
            "Could not open PDF document \"\(url.lastPathComponent)\"."
        case .encryptedDocument(let url):
            "PDF document \"\(url.lastPathComponent)\" is password-protected and cannot be imported."
        case .emptyDocument(let url):
            "PDF document \"\(url.lastPathComponent)\" contains no pages."
        }
    }
}

/// Unregisters a NotificationCenter observer automatically on deallocation.
private final class PDFStoreNotificationToken {
    private let observer: NSObjectProtocol

    init(_ observer: NSObjectProtocol) {
        self.observer = observer
    }

    deinit {
        NotificationCenter.default.removeObserver(observer)
    }
}

/// Manages imported PDF assets under `Application Support/Notator/PDFs/<assetId>.pdf`,
/// maintains a bounded 4-document LRU cache of open `CGPDFDocument` handles, and renders
/// crisp supersampled tiles for Metal as well as vector PDF pages for export and previews.
@MainActor
public final class PDFDocumentStore {
    public typealias ImportedPDFInfo = NotatorApp.ImportedPDFInfo

    public static let shared = PDFDocumentStore()

    private static let maxCachedDocuments: Int = 4
    private static let defaultPageSize = CGSize(width: 612, height: 792)
    private static let maxValidPageDimension: CGFloat = 14400

    public nonisolated let storageDirectory: URL
    private let colorSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private var docCache: [String: (doc: CGPDFDocument, lastUse: UInt64)] = [:]
    private var useCounter: UInt64 = 0
    private var scratchBuffer: [UInt8] = []
    private var memoryWarningToken: PDFStoreNotificationToken?

    /// Total number of CPU PDF tile rasterizations executed by this store.
    public private(set) var tileRasterizationCount: Int = 0

    public init(storageDirectory: URL? = nil) {
        self.storageDirectory = storageDirectory ?? Self.defaultStorageDirectory()
        #if canImport(UIKit)
        let observer = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.purgeCache()
            }
        }
        self.memoryWarningToken = PDFStoreNotificationToken(observer)
        #endif
    }

    /// Resets `tileRasterizationCount` to zero (useful for verification and benchmarks).
    public func resetTileRasterizationCount() {
        tileRasterizationCount = 0
    }

    /// Copies a user-selected PDF into `Application Support/Notator/PDFs/<assetId>.pdf`,
    /// validates it, and returns its asset ID, display title, and rotated page sizes in points.
    public func importPDF(from sourceURL: URL) throws -> ImportedPDFInfo {
        let didAccess = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        try FileManager.default.createDirectory(
            at: storageDirectory,
            withIntermediateDirectories: true
        )

        // Stream-hash the PDF with SHA-256 so assets are content-addressed and automatically
        // deduplicated across notebooks and synced CloudKit devices.
        let (sha256, byteSize) = try Self.computeSHA256(of: sourceURL)
        let assetId = "pdf_\(sha256)"
        let destURL = assetURL(for: assetId)
        let alreadyExisted = FileManager.default.fileExists(atPath: destURL.path)

        if !alreadyExisted {
            let tmpURL = storageDirectory.appendingPathComponent(".\(assetId).\(UUID().uuidString).tmp")
            do {
                try FileManager.default.copyItem(at: sourceURL, to: tmpURL)
                try FileManager.default.moveItem(at: tmpURL, to: destURL)
            } catch {
                try? FileManager.default.removeItem(at: tmpURL)
                throw error
            }
        }

        guard let doc = CGPDFDocument(destURL as CFURL) else {
            if !alreadyExisted {
                try? FileManager.default.removeItem(at: destURL)
            }
            throw PDFDocumentStoreError.unreadableDocument(sourceURL)
        }

        if doc.isEncrypted && !doc.isUnlocked {
            if !alreadyExisted {
                try? FileManager.default.removeItem(at: destURL)
            }
            throw PDFDocumentStoreError.encryptedDocument(sourceURL)
        }

        let pageCount = doc.numberOfPages
        guard pageCount > 0 else {
            if !alreadyExisted {
                try? FileManager.default.removeItem(at: destURL)
            }
            throw PDFDocumentStoreError.emptyDocument(sourceURL)
        }

        var pageSizes: [CGSize] = []
        pageSizes.reserveCapacity(pageCount)
        for index in 1...pageCount {
            if let page = doc.page(at: index) {
                pageSizes.append(Self.effectivePageSize(for: page))
            } else {
                pageSizes.append(Self.defaultPageSize)
            }
        }

        cacheDocument(doc, for: assetId)

        let rawTitle = sourceURL
            .deletingPathExtension()
            .lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title = rawTitle.isEmpty ? "Imported PDF" : rawTitle

        return ImportedPDFInfo(
            assetId: assetId,
            title: title,
            pageSizes: pageSizes,
            sha256: sha256,
            byteSize: byteSize,
            wasNewlyCreated: !alreadyExisted
        )
    }

    /// Returns whether the backing PDF file for `assetId` is currently present on local disk.
    public nonisolated func hasLocalAsset(assetId: String) -> Bool {
        FileManager.default.fileExists(atPath: assetURL(for: assetId).path)
    }

    /// Installs a downloaded CloudKit `CKAsset` PDF file atomically into `storageDirectory`.
    public func storeDownloadedAsset(assetId: String, from fileURL: URL) throws {
        try FileManager.default.createDirectory(
            at: storageDirectory,
            withIntermediateDirectories: true
        )
        let destURL = assetURL(for: assetId)
        let tmpURL = storageDirectory.appendingPathComponent(".\(assetId).\(UUID().uuidString).tmp")
        try FileManager.default.copyItem(at: fileURL, to: tmpURL)
        if FileManager.default.fileExists(atPath: destURL.path) {
            _ = try FileManager.default.replaceItemAt(destURL, withItemAt: tmpURL)
        } else {
            try FileManager.default.moveItem(at: tmpURL, to: destURL)
        }
        docCache.removeValue(forKey: assetId)
    }

    /// Computes lowercase hex SHA-256 and byte length by streaming 64 KB chunks.
    public nonisolated static func computeSHA256(of fileURL: URL) throws -> (sha256: String, byteSize: Int64) {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        var total: Int64 = 0
        while true {
            let chunk = try handle.read(upToCount: 65_536) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            total += Int64(chunk.count)
        }
        let digest = hasher.finalize()
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return (hex, total)
    }

    /// Returns the 0-based `CGPDFPage` for `assetId` from the bounded LRU document cache.
    public func pdfPage(assetId: String, pageIndex: Int) -> CGPDFPage? {
        guard pageIndex >= 0, let doc = document(for: assetId) else {
            return nil
        }
        let oneBased = pageIndex + 1
        guard oneBased >= 1 && oneBased <= doc.numberOfPages else {
            return nil
        }
        return doc.page(at: oneBased)
    }

    /// Renders `tileRectInPage` (in top-left Y-down Notator page coordinates) into a
    /// `pixelSize x pixelSize` BGRA8 pixel buffer matching `MTLPixelFormat.bgra8Unorm`.
    public func renderTile(
        assetId: String,
        pageIndex: Int,
        tileRectInPage: CGRect,
        pageSize: CGSize,
        pixelSize: Int
    ) -> Data? {
        guard renderTileIntoScratch(
            assetId: assetId,
            pageIndex: pageIndex,
            tileRectInPage: tileRectInPage,
            pageSize: pageSize,
            pixelWidth: pixelSize,
            pixelHeight: pixelSize
        ) else {
            return nil
        }

        let byteCount = pixelSize * pixelSize * 4
        return scratchBuffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return nil }
            return Data(bytes: base, count: byteCount)
        }
    }

    /// Renders `tileRectInPage` (in top-left Y-down Notator page coordinates) using the
    /// reusable BGRA8 scratch buffer and uploads it directly into a CPU-accessible `texture`.
    public func uploadTile(
        assetId: String,
        pageIndex: Int,
        tileRectInPage: CGRect,
        pageSize: CGSize,
        into texture: MTLTexture
    ) -> Bool {
        guard texture.storageMode != .private else {
            return false
        }
        let width = texture.width
        let height = texture.height
        guard renderTileIntoScratch(
            assetId: assetId,
            pageIndex: pageIndex,
            tileRectInPage: tileRectInPage,
            pageSize: pageSize,
            pixelWidth: width,
            pixelHeight: height
        ) else {
            return false
        }

        var uploaded = false
        scratchBuffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            texture.replace(
                region: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0,
                withBytes: base,
                bytesPerRow: width * 4
            )
            uploaded = true
        }
        return uploaded
    }

    /// Renders `tileRectInPage` (in top-left Y-down Notator page coordinates) directly into
    /// caller-provided BGRA8 memory (for example a `.shared` staging `MTLBuffer`), avoiding
    /// intermediate CPU copies.
    public func renderTile(
        assetId: String,
        pageIndex: Int,
        tileRectInPage: CGRect,
        pageSize: CGSize,
        pixelWidth: Int,
        pixelHeight: Int,
        into destination: UnsafeMutableRawPointer,
        bytesPerRow: Int
    ) -> Bool {
        guard pixelWidth > 0,
              pixelHeight > 0,
              bytesPerRow >= pixelWidth * 4,
              tileRectInPage.minX.isFinite,
              tileRectInPage.minY.isFinite,
              tileRectInPage.width.isFinite,
              tileRectInPage.height.isFinite,
              tileRectInPage.width > 0,
              tileRectInPage.height > 0,
              pageSize.width.isFinite,
              pageSize.height.isFinite,
              pageSize.width > 0,
              pageSize.height > 0,
              let page = pdfPage(assetId: assetId, pageIndex: pageIndex) else {
            return false
        }

        let bitmapInfo =
            CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let cg = CGContext(
            data: destination,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return false
        }

        cg.interpolationQuality = .high
        cg.setShouldAntialias(true)
        cg.setShouldSmoothFonts(true)

        cg.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        cg.fill(CGRect(x: 0, y: 0, width: CGFloat(pixelWidth), height: CGFloat(pixelHeight)))

        // CGBitmapContext row 0 (Metal UV v = 0, top of tile) corresponds to cg y = pixelHeight.
        // Map upright Y-up page coordinates [0, pageSize] so tileRectInPage.minY lands at
        // y = pixelHeight and tileRectInPage.maxY lands at y = 0.
        let scaleX = CGFloat(pixelWidth) / tileRectInPage.width
        let scaleY = CGFloat(pixelHeight) / tileRectInPage.height

        cg.saveGState()
        cg.scaleBy(x: scaleX, y: scaleY)
        cg.translateBy(x: -tileRectInPage.minX, y: tileRectInPage.maxY - pageSize.height)
        Self.drawPDFPageYUp(page, in: cg, targetYUpRect: CGRect(origin: .zero, size: pageSize))
        cg.restoreGState()

        tileRasterizationCount += 1
        return true
    }

    /// Draws the PDF page right-side-up inside `targetRect` in a UIKit Y-down `CGContext`
    /// (such as `UIGraphicsPDFRenderer` or `UIGraphicsImageRenderer`), preserving vector fidelity.
    public func drawPDFPage(
        assetId: String,
        pageIndex: Int,
        in cg: CGContext,
        targetRect: CGRect
    ) {
        guard targetRect.width > 0, targetRect.height > 0 else { return }

        cg.saveGState()
        cg.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        cg.fill(targetRect)

        guard let page = pdfPage(assetId: assetId, pageIndex: pageIndex) else {
            cg.restoreGState()
            return
        }

        cg.clip(to: targetRect)
        cg.interpolationQuality = .high
        cg.setShouldAntialias(true)
        cg.setShouldSmoothFonts(true)

        // Flip UIKit Y-down coordinates locally inside targetRect so (0, 0) is
        // the visual bottom-left and (targetRect.width, targetRect.height) is top-right.
        cg.translateBy(x: targetRect.minX, y: targetRect.maxY)
        cg.scaleBy(x: 1.0, y: -1.0)

        Self.drawPDFPageYUp(page, in: cg, targetYUpRect: CGRect(origin: .zero, size: targetRect.size))
        cg.restoreGState()
    }

    /// Evicts `assetId` from the open-document cache and removes its backing PDF file if present.
    public func deleteAsset(assetId: String) {
        docCache.removeValue(forKey: assetId)
        let url = assetURL(for: assetId)
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Removes any stored `.pdf` asset files in `storageDirectory` that are not in `referencedIds`.
    /// Returns the asset IDs of orphaned PDF files deleted.
    @discardableResult
    public func pruneUnreferencedAssetIDs(keeping referencedIds: Set<String>) -> [String] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: storageDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var removedIds: [String] = []
        for url in entries where url.pathExtension.lowercased() == "pdf" {
            let assetId = url.deletingPathExtension().lastPathComponent
            guard !assetId.isEmpty, !referencedIds.contains(assetId) else { continue }
            docCache.removeValue(forKey: assetId)
            if (try? FileManager.default.removeItem(at: url)) != nil {
                removedIds.append(assetId)
            }
        }
        return removedIds
    }

    /// Removes any stored `.pdf` asset files in `storageDirectory` that are not in `referencedIds`.
    /// Returns the number of orphaned PDF files deleted.
    @discardableResult
    public func pruneUnreferencedAssets(keeping referencedIds: Set<String>) -> Int {
        pruneUnreferencedAssetIDs(keeping: referencedIds).count
    }

    /// Purges cached `CGPDFDocument` handles and releases the reusable tile scratch buffer.
    public func purgeCache() {
        docCache.removeAll(keepingCapacity: false)
        scratchBuffer.removeAll(keepingCapacity: false)
    }

    /// File URL for a stored PDF asset.
    public nonisolated func assetURL(for assetId: String) -> URL {
        let safeId = URL(fileURLWithPath: assetId).lastPathComponent
        return storageDirectory.appendingPathComponent("\(safeId).pdf", isDirectory: false)
    }

    // MARK: - Private Helpers

    private func document(for assetId: String) -> CGPDFDocument? {
        if let entry = docCache[assetId] {
            useCounter &+= 1
            docCache[assetId] = (doc: entry.doc, lastUse: useCounter)
            return entry.doc
        }

        let url = assetURL(for: assetId)
        guard FileManager.default.fileExists(atPath: url.path),
              let doc = CGPDFDocument(url as CFURL),
              !(doc.isEncrypted && !doc.isUnlocked) else {
            return nil
        }

        cacheDocument(doc, for: assetId)
        return doc
    }

    private func cacheDocument(_ doc: CGPDFDocument, for assetId: String) {
        if docCache[assetId] == nil && docCache.count >= Self.maxCachedDocuments {
            if let victimKey = docCache.min(by: { $0.value.lastUse < $1.value.lastUse })?.key {
                docCache.removeValue(forKey: victimKey)
            }
        }
        useCounter &+= 1
        docCache[assetId] = (doc: doc, lastUse: useCounter)
    }

    private func renderTileIntoScratch(
        assetId: String,
        pageIndex: Int,
        tileRectInPage: CGRect,
        pageSize: CGSize,
        pixelWidth: Int,
        pixelHeight: Int
    ) -> Bool {
        guard pixelWidth > 0, pixelHeight > 0 else {
            return false
        }

        let byteCount = pixelWidth * pixelHeight * 4
        if scratchBuffer.count < byteCount {
            scratchBuffer = [UInt8](repeating: 0, count: byteCount)
        }

        let bytesPerRow = pixelWidth * 4
        return scratchBuffer.withUnsafeMutableBytes { raw in
            guard let baseAddress = raw.baseAddress else { return false }
            return renderTile(
                assetId: assetId,
                pageIndex: pageIndex,
                tileRectInPage: tileRectInPage,
                pageSize: pageSize,
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight,
                into: baseAddress,
                bytesPerRow: bytesPerRow
            )
        }
    }

    /// Returns the effective visible PDF box (cropBox intersected with mediaBox when both are valid).
    nonisolated private static func effectiveBox(for page: CGPDFPage) -> CGRect {
        let mediaBox = page.getBoxRect(.mediaBox)
        var box = page.getBoxRect(.cropBox)
        if box.isNull || box.isEmpty {
            box = mediaBox
        } else if !mediaBox.isNull && !mediaBox.isEmpty {
            let clipped = box.intersection(mediaBox)
            if !clipped.isNull && !clipped.isEmpty {
                box = clipped
            }
        }
        return box
    }

    /// Draws `page` upright into `targetYUpRect` within a standard CoreGraphics Y-up context.
    /// Explicitly computes cropBox normalization, `/Rotate` clockwise rotation, and uniform
    /// scale so zoomed tiles scale up cleanly (`CGPDFPage.getDrawingTransform` never scales > 1x).
    nonisolated static func drawPDFPageYUp(
        _ page: CGPDFPage,
        in cg: CGContext,
        targetYUpRect: CGRect
    ) {
        let box = effectiveBox(for: page)
        guard !box.isNull,
              box.width > 0,
              box.height > 0,
              targetYUpRect.width > 0,
              targetYUpRect.height > 0 else {
            return
        }

        let rot = ((page.rotationAngle % 360) + 360) % 360
        let rotW = (rot == 90 || rot == 270) ? box.height : box.width
        let rotH = (rot == 90 || rot == 270) ? box.width : box.height
        guard rotW > 0, rotH > 0 else { return }

        let scale = min(targetYUpRect.width / rotW, targetYUpRect.height / rotH)
        let fitW = rotW * scale
        let fitH = rotH * scale
        let offsetX = targetYUpRect.minX + (targetYUpRect.width - fitW) * 0.5
        let offsetY = targetYUpRect.minY + (targetYUpRect.height - fitH) * 0.5

        cg.saveGState()
        cg.translateBy(x: offsetX, y: offsetY)
        cg.scaleBy(x: scale, y: scale)

        switch rot {
        case 90:
            cg.translateBy(x: 0, y: box.width)
            cg.rotate(by: -.pi / 2)
        case 180:
            cg.translateBy(x: box.width, y: box.height)
            cg.rotate(by: .pi)
        case 270:
            cg.translateBy(x: box.height, y: 0)
            cg.rotate(by: .pi / 2)
        default:
            break
        }

        cg.translateBy(x: -box.minX, y: -box.minY)
        cg.clip(to: box)
        cg.drawPDFPage(page)
        cg.restoreGState()
    }

    private static func effectivePageSize(for page: CGPDFPage) -> CGSize {
        let box = effectiveBox(for: page)
        let rot = ((page.rotationAngle % 360) + 360) % 360
        let rawW = (rot == 90 || rot == 270) ? box.height : box.width
        let rawH = (rot == 90 || rot == 270) ? box.width : box.height

        guard rawW.isFinite, rawH.isFinite, rawW >= 1, rawH >= 1 else {
            return defaultPageSize
        }
        return CGSize(
            width: min(rawW, maxValidPageDimension),
            height: min(rawH, maxValidPageDimension)
        )
    }

    private static func defaultStorageDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("Notator", isDirectory: true)
            .appendingPathComponent("PDFs", isDirectory: true)
    }
}
