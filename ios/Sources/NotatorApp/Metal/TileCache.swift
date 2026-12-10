import CoreGraphics
import Foundation
import Metal
#if canImport(UIKit)
import UIKit
#endif

/// Coordinate key for a committed 512x512 composite page tile at a quantized zoom LOD bucket.
struct TileKey: Hashable, Sendable {
    let pageId: String
    let tileX: Int
    let tileY: Int
    let lodBucket: Int
}

/// Stable immutable content identity for a PDF page background.
/// Intentionally excludes mutable ink state, paperSurface, template, and Light/Dark appearance
/// so warm PDF tiles survive ink writes, erases, lasso edits, undo/redo, and appearance changes.
struct PDFPageIdentity: Hashable, Sendable {
    let assetId: String
    let pdfPageIndex: Int
    let widthHundredths: Int
    let heightHundredths: Int

    init(assetId: String, pdfPageIndex: Int, widthPoints: Float, heightPoints: Float) {
        self.assetId = assetId
        self.pdfPageIndex = pdfPageIndex
        self.widthHundredths = Int((Double(max(widthPoints, 1)) * 100.0).rounded())
        self.heightHundredths = Int((Double(max(heightPoints, 1)) * 100.0).rounded())
    }

    init?(page: PageSummary) {
        guard let assetId = page.pdfAssetId, let pdfPageIndex = page.pdfPageIndex else {
            return nil
        }
        self.init(
            assetId: assetId,
            pdfPageIndex: pdfPageIndex,
            widthPoints: page.widthPoints,
            heightPoints: page.heightPoints
        )
    }
}

/// Coordinate key for an immutable 512x512 PDF background tile at a quantized zoom LOD bucket.
struct PDFTileKey: Hashable, Sendable {
    let identity: PDFPageIdentity
    let tileX: Int
    let tileY: Int
    let lodBucket: Int
}

/// Cached 512x512 BGRA8 Metal texture with dirty-rect tracking and LRU timestamp.
final class CachedTile {
    let key: TileKey
    let texture: MTLTexture
    var pageRect: CGRect
    var isDirty: Bool = true
    var hasRenderedPDF: Bool = false
    var lastUsedFrame: UInt64 = 0
    let byteCost: Int

    init(key: TileKey, texture: MTLTexture, pageRect: CGRect, byteCost: Int) {
        self.key = key
        self.texture = texture
        self.pageRect = pageRect
        self.byteCost = byteCost
    }
}

/// Cached immutable 512x512 BGRA8 Metal texture holding only a rasterized PDF page tile.
/// Populated once before any GPU command buffer reads it, never mutated in-place afterward,
/// and never marked dirty by ink edits.
final class CachedPDFTile {
    let key: PDFTileKey
    let texture: MTLTexture
    let byteCost: Int
    var lastUsedFrame: UInt64 = 0
    var associatedPageIds: Set<String>

    init(key: PDFTileKey, texture: MTLTexture, byteCost: Int, pageId: String) {
        self.key = key
        self.texture = texture
        self.byteCost = byteCost
        self.associatedPageIds = [pageId]
    }
}

/// Unregisters a NotificationCenter observer automatically on deallocation.
private final class NotificationToken {
    private let observer: NSObjectProtocol

    init(_ observer: NSObjectProtocol) {
        self.observer = observer
    }

    deinit {
        NotificationCenter.default.removeObserver(observer)
    }
}

/// Strictly budgeted 512x512 `bgra8Unorm` LRU tile cache (48 MB default cap shared across both
/// mutable composite tiles and immutable PDF background tiles). Evicts stale zoom-bucket tiles
/// immediately on LOD change, evicts LRU tiles at budget (preferring composite tiles before
/// expensive CPU-rasterized PDF backgrounds), and purges cleanly on memory warnings.
@MainActor
final class TileCache {
    static let tilePixelSize: Int = 512
    static let maxMemoryBytes: Int = 48 * 1024 * 1024 // 48 MB shared cap
    static let bytesPerTile: Int = tilePixelSize * tilePixelSize * 4 // 1 MB per 512x512 BGRA8 tile

    let maxMemoryBytes: Int

    private let device: MTLDevice
    private var tiles: [TileKey: CachedTile] = [:]
    private var pdfTiles: [PDFTileKey: CachedPDFTile] = [:]
    private var cleanPDFOnlyTileRects: [TileKey: CGRect] = [:]
    private var activeLodByPage: [String: Int] = [:]
    private var activePDFIdentityByPage: [String: PDFPageIdentity] = [:]
    private var totalBytes: Int = 0
    private var frameCounter: UInt64 = 0
    private var memoryWarningToken: NotificationToken?
    var onMemoryWarning: (() -> Void)?

    init(device: MTLDevice, maxMemoryBytes: Int = TileCache.maxMemoryBytes) {
        self.device = device
        self.maxMemoryBytes = max(maxMemoryBytes, Self.bytesPerTile * 2)
        #if canImport(UIKit)
        let observer = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.evictAll()
                self?.onMemoryWarning?()
            }
        }
        self.memoryWarningToken = NotificationToken(observer)
        #endif
    }

    /// Quantize zoom into logarithmic LOD buckets using `ceil` at 1.25x steps so tile density
    /// is ALWAYS 1.00x..1.25x native Retina pixels (zero blurry upscaling of committed ink!).
    /// Returns `(bucketIndex, tileWorldSizeInPagePoints)`.
    static func lodBucket(for zoom: CGFloat, screenScale: CGFloat) -> (bucket: Int, tileWorldPoints: CGFloat) {
        let effectiveScale = max(zoom * screenScale, 1.0)
        let bucket = Int(ceil(log(Double(effectiveScale)) / log(1.25)))
        let bucketScale = pow(1.25, Double(bucket))
        let tileWorldPoints = CGFloat(tilePixelSize) / CGFloat(bucketScale)
        return (bucket, tileWorldPoints)
    }

    func beginFrame() {
        frameCounter &+= 1
    }

    func isCachedAndClean(for key: TileKey) -> Bool {
        guard let existing = tiles[key] else { return false }
        return !existing.isDirty
    }

    func isCachedAndClean(for key: TileKey, pdfKey: PDFTileKey?) -> Bool {
        if let existing = tiles[key], !existing.isDirty {
            return true
        }
        if let pdfKey, cleanPDFOnlyTileRects[key] != nil, pdfTiles[pdfKey] != nil {
            return true
        }
        return false
    }

    /// Returns an already-cached composite tile without allocating a new one.
    func cachedCompositeTile(for key: TileKey) -> CachedTile? {
        guard let existing = tiles[key] else { return nil }
        existing.lastUsedFrame = frameCounter
        return existing
    }

    /// Returns an existing composite tile or allocates a `.private` 512x512 texture under the shared budget.
    func tile(
        for key: TileKey,
        pageRect: CGRect,
        protectedPDFKey: PDFTileKey? = nil
    ) -> CachedTile? {
        if let existing = tiles[key] {
            existing.pageRect = pageRect
            existing.lastUsedFrame = frameCounter
            return existing
        }

        evictIfNeeded(
            incomingBytes: Self.bytesPerTile,
            protectedCompositeKey: key,
            protectedPDFKey: protectedPDFKey
        )

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: Self.tilePixelSize,
            height: Self.tilePixelSize,
            mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .private

        guard let texture = device.makeTexture(descriptor: desc) else {
            return nil
        }
        texture.label = "Notator.Tile.\(key.tileX)_\(key.tileY)_L\(key.lodBucket)"

        let entry = CachedTile(
            key: key,
            texture: texture,
            pageRect: pageRect,
            byteCost: Self.bytesPerTile
        )
        entry.lastUsedFrame = frameCounter
        tiles[key] = entry
        totalBytes += Self.bytesPerTile
        return entry
    }

    /// Drops a composite tile immediately and returns its byte cost to the shared budget
    /// (used when a PDF tile becomes stroke-free after erase/undo so only the immutable PDF tile stays resident).
    func removeCompositeTile(for key: TileKey) {
        if let removed = tiles.removeValue(forKey: key) {
            totalBytes = max(0, totalBytes - removed.byteCost)
        }
    }

    // MARK: - Immutable PDF Background Tile Cache

    /// Fast warm lookup for an immutable PDF background tile.
    /// Marks the tile used on the current frame and associates it with `pageId`.
    func cachedPDFTile(for key: PDFTileKey, pageId: String) -> CachedPDFTile? {
        guard let existing = pdfTiles[key] else { return nil }
        existing.lastUsedFrame = frameCounter
        if !existing.associatedPageIds.contains(pageId) {
            existing.associatedPageIds.insert(pageId)
        }
        return existing
    }

    /// Allocates a fresh immutable PDF background texture before uploading.
    /// Uses `.shared` on unified-memory GPUs (all iPads & Apple Silicon) so CPU upload needs zero
    /// per-tile staging textures and zero GPU blit passes; falls back to `.private` on discrete GPUs.
    func makePDFTileTexture(for key: PDFTileKey) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: Self.tilePixelSize,
            height: Self.tilePixelSize,
            mipmapped: false
        )
        desc.usage = .shaderRead
        desc.storageMode = device.hasUnifiedMemory ? .shared : .private
        let texture = device.makeTexture(descriptor: desc)
        texture?.label = "Notator.PDFTile.\(key.identity.pdfPageIndex)_\(key.tileX)_\(key.tileY)_L\(key.lodBucket)"
        return texture
    }

    /// Inserts a freshly populated immutable PDF tile into the shared budget cache.
    /// Must only be called with a texture whose pixels are already finalized (never mutated after insertion).
    func storePDFTile(
        for key: PDFTileKey,
        texture: MTLTexture,
        pageId: String,
        protectedCompositeKey: TileKey? = nil
    ) -> CachedPDFTile {
        if let existing = pdfTiles.removeValue(forKey: key) {
            totalBytes = max(0, totalBytes - existing.byteCost)
        }

        evictIfNeeded(
            incomingBytes: Self.bytesPerTile,
            protectedCompositeKey: protectedCompositeKey,
            protectedPDFKey: key
        )

        let entry = CachedPDFTile(
            key: key,
            texture: texture,
            byteCost: Self.bytesPerTile,
            pageId: pageId
        )
        entry.lastUsedFrame = frameCounter
        pdfTiles[key] = entry
        totalBytes += Self.bytesPerTile
        return entry
    }

    func isCleanPDFOnlyTile(for key: TileKey) -> Bool {
        cleanPDFOnlyTileRects[key] != nil
    }

    func markCleanPDFOnlyTile(for key: TileKey, pageRect: CGRect) {
        cleanPDFOnlyTileRects[key] = pageRect
    }

    func clearCleanPDFOnlyTile(for key: TileKey) {
        cleanPDFOnlyTileRects.removeValue(forKey: key)
    }

    /// True if allocating `incomingBytes` will not evict any tile already used on the current frame.
    func hasBudgetWithoutEvictingCurrentFrame(incomingBytes: Int) -> Bool {
        if totalBytes + incomingBytes <= maxMemoryBytes {
            return true
        }
        var reclaimableBytes = 0
        for tile in tiles.values where tile.lastUsedFrame < frameCounter {
            reclaimableBytes += tile.byteCost
            if totalBytes - reclaimableBytes + incomingBytes <= maxMemoryBytes {
                return true
            }
        }
        for pdfTile in pdfTiles.values where pdfTile.lastUsedFrame < frameCounter {
            reclaimableBytes += pdfTile.byteCost
            if totalBytes - reclaimableBytes + incomingBytes <= maxMemoryBytes {
                return true
            }
        }
        return false
    }

    /// Synchronizes a page's active PDF identity; O(1) zero-alloc no-op when unchanged.
    /// Evicts stale PDF background tiles if the page's PDF asset, page index, or dimensions changed.
    func syncPDFIdentity(for pageId: String, identity: PDFPageIdentity?) {
        if activePDFIdentityByPage[pageId] == identity {
            return
        }
        activePDFIdentityByPage[pageId] = identity

        let staleCleanKeys = cleanPDFOnlyTileRects.keys.filter { $0.pageId == pageId }
        for key in staleCleanKeys {
            cleanPDFOnlyTileRects.removeValue(forKey: key)
        }
        for (_, tile) in tiles where tile.key.pageId == pageId {
            tile.isDirty = true
        }

        let stalePDFKeys = pdfTiles.compactMap { (key, entry) -> PDFTileKey? in
            guard entry.associatedPageIds.contains(pageId), key.identity != identity else {
                return nil
            }
            return key
        }
        for key in stalePDFKeys {
            guard let entry = pdfTiles[key] else { continue }
            entry.associatedPageIds.remove(pageId)
            if entry.associatedPageIds.isEmpty {
                pdfTiles.removeValue(forKey: key)
                totalBytes = max(0, totalBytes - entry.byteCost)
            }
        }
    }

    // MARK: - Invalidation & Pruning

    /// Marks only composite tiles intersecting `dirtyPageRect` as needing re-rasterization.
    /// Immutable PDF background tiles remain warm and untouched.
    func invalidate(pageId: String, dirtyPageRect: CGRect) {
        for (_, tile) in tiles where tile.key.pageId == pageId {
            if tile.pageRect.intersects(dirtyPageRect) {
                tile.isDirty = true
            }
        }
        let dirtyCleanKeys = cleanPDFOnlyTileRects.compactMap { (key, rect) -> TileKey? in
            guard key.pageId == pageId, rect.intersects(dirtyPageRect) else { return nil }
            return key
        }
        for key in dirtyCleanKeys {
            cleanPDFOnlyTileRects.removeValue(forKey: key)
        }
    }

    /// Marks every cached composite tile for `pageId` dirty (e.g. undo/redo, clear, appearance change).
    /// Immutable PDF background tiles remain warm and untouched.
    func invalidatePage(_ pageId: String) {
        for (_, tile) in tiles where tile.key.pageId == pageId {
            tile.isDirty = true
        }
        let pageCleanKeys = cleanPDFOnlyTileRects.keys.filter { $0.pageId == pageId }
        for key in pageCleanKeys {
            cleanPDFOnlyTileRects.removeValue(forKey: key)
        }
    }

    /// Explicitly evicts all cached PDF background tiles for `assetId` (e.g. when deleting an asset).
    func invalidatePDFAsset(_ assetId: String) {
        var affectedPages: Set<String> = []
        let dropKeys = pdfTiles.keys.filter { $0.identity.assetId == assetId }
        for key in dropKeys {
            if let removed = pdfTiles.removeValue(forKey: key) {
                totalBytes = max(0, totalBytes - removed.byteCost)
                affectedPages.formUnion(removed.associatedPageIds)
            }
        }
        for pageId in affectedPages {
            invalidatePage(pageId)
        }
    }

    /// Immediately evicts old zoom-bucket composite and PDF tiles for `pageId` when zoom crosses an LOD boundary.
    /// O(1) zero-alloc no-op on steady-state frames where `lodBucket` is unchanged.
    func pruneOtherLodBuckets(for pageId: String, keeping lodBucket: Int) {
        if activeLodByPage[pageId] == lodBucket {
            return
        }
        activeLodByPage[pageId] = lodBucket

        let dropCompositeKeys = tiles.keys.filter { $0.pageId == pageId && $0.lodBucket != lodBucket }
        for key in dropCompositeKeys {
            if let removed = tiles.removeValue(forKey: key) {
                totalBytes = max(0, totalBytes - removed.byteCost)
            }
        }

        let dropCleanKeys = cleanPDFOnlyTileRects.keys.filter { $0.pageId == pageId && $0.lodBucket != lodBucket }
        for key in dropCleanKeys {
            cleanPDFOnlyTileRects.removeValue(forKey: key)
        }

        let dropPDFKeys = pdfTiles.compactMap { (key, entry) -> PDFTileKey? in
            guard key.lodBucket != lodBucket, entry.associatedPageIds.contains(pageId) else {
                return nil
            }
            return key
        }
        for key in dropPDFKeys {
            guard let entry = pdfTiles[key] else { continue }
            entry.associatedPageIds.remove(pageId)
            if entry.associatedPageIds.isEmpty {
                pdfTiles.removeValue(forKey: key)
                totalBytes = max(0, totalBytes - entry.byteCost)
            }
        }
    }

    /// Drops composite and PDF tiles belonging to pages other than `keepPageIds` to keep RAM minimal.
    func prunePages(keeping keepPageIds: Set<String>) {
        activeLodByPage = activeLodByPage.filter { keepPageIds.contains($0.key) }
        activePDFIdentityByPage = activePDFIdentityByPage.filter { keepPageIds.contains($0.key) }

        let dropCompositeKeys = tiles.keys.filter { !keepPageIds.contains($0.pageId) }
        for key in dropCompositeKeys {
            if let removed = tiles.removeValue(forKey: key) {
                totalBytes = max(0, totalBytes - removed.byteCost)
            }
        }

        let dropCleanKeys = cleanPDFOnlyTileRects.keys.filter { !keepPageIds.contains($0.pageId) }
        for key in dropCleanKeys {
            cleanPDFOnlyTileRects.removeValue(forKey: key)
        }

        var dropPDFKeys: [PDFTileKey] = []
        for (key, entry) in pdfTiles {
            entry.associatedPageIds = entry.associatedPageIds.intersection(keepPageIds)
            if entry.associatedPageIds.isEmpty {
                dropPDFKeys.append(key)
            }
        }
        for key in dropPDFKeys {
            if let removed = pdfTiles.removeValue(forKey: key) {
                totalBytes = max(0, totalBytes - removed.byteCost)
            }
        }
    }

    func evictAll() {
        tiles.removeAll(keepingCapacity: false)
        pdfTiles.removeAll(keepingCapacity: false)
        cleanPDFOnlyTileRects.removeAll(keepingCapacity: false)
        activeLodByPage.removeAll(keepingCapacity: false)
        activePDFIdentityByPage.removeAll(keepingCapacity: false)
        totalBytes = 0
    }

    var currentMemoryBytes: Int { totalBytes }
    var compositeTileCount: Int { tiles.count }
    var pdfTileCount: Int { pdfTiles.count }
    var tileCount: Int { tiles.count + pdfTiles.count }

    // MARK: - Shared-Budget LRU Eviction

    private enum EvictionVictim {
        case composite(TileKey, lastUsedFrame: UInt64)
        case pdf(PDFTileKey, lastUsedFrame: UInt64)

        var lastUsedFrame: UInt64 {
            switch self {
            case .composite(_, let frame): frame
            case .pdf(_, let frame): frame
            }
        }

        var isPDF: Bool {
            switch self {
            case .composite: false
            case .pdf: true
            }
        }
    }

    private func evictIfNeeded(
        incomingBytes: Int,
        protectedCompositeKey: TileKey? = nil,
        protectedPDFKey: PDFTileKey? = nil
    ) {
        guard totalBytes + incomingBytes > maxMemoryBytes else { return }

        var candidates: [EvictionVictim] = []
        candidates.reserveCapacity(tiles.count + pdfTiles.count)

        for (key, tile) in tiles where key != protectedCompositeKey {
            candidates.append(.composite(key, lastUsedFrame: tile.lastUsedFrame))
        }
        for (key, pdfTile) in pdfTiles where key != protectedPDFKey {
            candidates.append(.pdf(key, lastUsedFrame: pdfTile.lastUsedFrame))
        }

        let currentFrame = frameCounter
        let recentThreshold = currentFrame > 0 ? currentFrame - 1 : 0
        candidates.sort { lhs, rhs in
            // 1. Evict stale tiles (unused in both the current and previous frame) before anything active.
            let lhsActive = lhs.lastUsedFrame >= recentThreshold
            let rhsActive = rhs.lastUsedFrame >= recentThreshold
            if lhsActive != rhsActive {
                return !lhsActive
            }
            if !lhsActive {
                // Both stale: oldest first, composite before PDF on ties.
                if lhs.lastUsedFrame != rhs.lastUsedFrame {
                    return lhs.lastUsedFrame < rhs.lastUsedFrame
                }
                return !lhs.isPDF && rhs.isPDF
            }
            // 2. Within the active working set (current + previous frame), always evict GPU-recomposable
            // composite tiles before CPU-rasterized PDF backgrounds so an in-progress frame never evicts
            // a still-visible previous-frame PDF tile before reaching it in the visible tile loop.
            if lhs.isPDF != rhs.isPDF {
                return !lhs.isPDF
            }
            return lhs.lastUsedFrame < rhs.lastUsedFrame
        }

        for victim in candidates {
            if totalBytes + incomingBytes <= maxMemoryBytes {
                break
            }
            switch victim {
            case .composite(let key, _):
                if let removed = tiles.removeValue(forKey: key) {
                    totalBytes = max(0, totalBytes - removed.byteCost)
                }
            case .pdf(let key, _):
                if let removed = pdfTiles.removeValue(forKey: key) {
                    totalBytes = max(0, totalBytes - removed.byteCost)
                    for pageId in removed.associatedPageIds {
                        let cleanKey = TileKey(
                            pageId: pageId,
                            tileX: key.tileX,
                            tileY: key.tileY,
                            lodBucket: key.lodBucket
                        )
                        cleanPDFOnlyTileRects.removeValue(forKey: cleanKey)
                    }
                }
            }
        }
    }
}
