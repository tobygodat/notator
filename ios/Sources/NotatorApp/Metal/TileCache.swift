import CoreGraphics
import Foundation
import Metal
import UIKit

/// Coordinate key for a committed 512x512 page tile at a quantized zoom LOD bucket.
/// `pass == 0`: transparent premultiplied ink tile.
/// `pass == 1`: transparent premultiplied max-blended highlighter tile.
/// `pass == 2`: flattened procedural paper and ink tile.
/// `pass == 3`: procedural paper and committed highlights beneath a live marker.
struct TileKey: Hashable, Sendable {
    let pageId: String
    let tileX: Int
    let tileY: Int
    let lodBucket: Int
    let pass: UInt8

    init(pageId: String, tileX: Int, tileY: Int, lodBucket: Int, pass: UInt8 = 0) {
        self.pageId = pageId
        self.tileX = tileX
        self.tileY = tileY
        self.lodBucket = lodBucket
        self.pass = pass
    }
}

/// The logical tile owns invalidation; its texture can cover a smaller, pixel-aligned region.
final class CachedTile {
    let key: TileKey
    let texture: MTLTexture
    let pageRect: CGRect
    let textureRect: CGRect
    var isDirty: Bool = true {
        didSet {
            if !isDirty { requiresImmediateRefresh = false }
        }
    }
    var requiresImmediateRefresh = false
    var hasRenderedContent: Bool = false
    var lastUsedFrame: UInt64 = 0
    let byteCost: Int

    init(key: TileKey, texture: MTLTexture, pageRect: CGRect, textureRect: CGRect, byteCost: Int) {
        self.key = key
        self.texture = texture
        self.pageRect = pageRect
        self.textureRect = textureRect
        self.byteCost = byteCost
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

/// Strictly budgeted 512x512 `bgra8Unorm` LRU tile cache (48 MB max; ~48 tiles = ~12.6M px,
/// holds a full supersampled Fit-Width page without thrashing during pan). Evicts stale
/// zoom-bucket tiles immediately on LOD change, evicts LRU tiles at budget, and purges cleanly
/// on `UIApplication.didReceiveMemoryWarningNotification`.
@MainActor
final class TileCache {
    static let tilePixelSize: Int = 512
    static let maxMemoryBytes: Int = 48 * 1024 * 1024
    static let pdfModeMemoryBytes: Int = 24 * 1024 * 1024
    static let bytesPerTile: Int = tilePixelSize * tilePixelSize * 4 // 1 MB per 512x512 BGRA8 tile

    private let device: MTLDevice
    private var tiles: [TileKey: CachedTile] = [:]
    private var emptyAnnotations = Set<TileKey>()

    func isEmptyAnnotation(_ key: TileKey) -> Bool { emptyAnnotations.contains(key) }

    // Empty ink layers on paper and PDFs have no texture to cache. Remember the
    // negative spatial query only until the next edit or cache change.
    func noteEmptyAnnotation(_ key: TileKey) {
        if emptyAnnotations.count >= 512 { emptyAnnotations.removeAll(keepingCapacity: true) }
        emptyAnnotations.insert(key)
    }
    private var activeLodByPage: [String: Int] = [:]
    private var totalBytes: Int = 0
    let capacityBytes: Int
    private var memoryBudgetBytes: Int
    private var frameCounter: UInt64 = 0
    private var memoryWarningToken: NotificationToken?
    var onMemoryWarning: (() -> Void)?

    init(device: MTLDevice, maxMemoryBytes: Int = TileCache.maxMemoryBytes) {
        self.device = device
        self.capacityBytes = max(0, maxMemoryBytes)
        self.memoryBudgetBytes = capacityBytes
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

    func setMemoryBudget(_ bytes: Int) {
        let clamped = min(bytes, capacityBytes)
        guard memoryBudgetBytes != clamped else { return }
        memoryBudgetBytes = clamped
        evictIfNeeded(incomingBytes: 0)
    }

    func hasTiles(forPageId pageId: String) -> Bool {
        tiles.keys.contains(where: { $0.pageId == pageId })
    }

    func existingTile(for key: TileKey) -> CachedTile? {
        guard let existing = tiles[key] else { return nil }
        existing.lastUsedFrame = frameCounter
        return existing
    }

    func removeTile(for key: TileKey) {
        if let removed = tiles.removeValue(forKey: key) {
            totalBytes = max(0, totalBytes - removed.byteCost)
        }
    }

    func isCachedAndClean(for key: TileKey) -> Bool {
        guard let existing = tiles[key] else { return false }
        return !existing.isDirty
    }

    func tile(for key: TileKey, pageRect: CGRect, pixelCrop: CGRect? = nil) -> CachedTile? {
        let pixels = pixelCrop ?? CGRect(x: 0, y: 0, width: Self.tilePixelSize, height: Self.tilePixelSize)
        let pointSize = pageRect.width / CGFloat(Self.tilePixelSize)
        let textureRect = pixelCrop == nil ? pageRect : CGRect(
            x: pageRect.minX + pixels.minX * pointSize, y: pageRect.minY + pixels.minY * pointSize,
            width: pixels.width * pointSize, height: pixels.height * pointSize
        )
        if let existing = tiles[key], existing.textureRect == textureRect {
            existing.lastUsedFrame = frameCounter
            return existing
        }

        removeTile(for: key)

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: Int(pixels.width),
            height: Int(pixels.height),
            mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .private

        guard let texture = device.makeTexture(descriptor: desc) else {
            return nil
        }
        let byteCost = max(texture.allocatedSize, texture.width * texture.height * 4)
        guard byteCost <= memoryBudgetBytes else { return nil }
        evictIfNeeded(incomingBytes: byteCost)
        texture.label = "Notator.Tile.\(key.tileX)_\(key.tileY)_L\(key.lodBucket)"

        let entry = CachedTile(
            key: key,
            texture: texture,
            pageRect: pageRect,
            textureRect: textureRect,
            byteCost: byteCost
        )
        entry.lastUsedFrame = frameCounter
        tiles[key] = entry
        totalBytes += byteCost
        return entry
    }

    /// Clean tiles at the current LOD can take a stamp. Affected dirty tiles must include the stroke
    /// on the first frame after lift, when the active-ink overlay is gone.
    func prepareForStrokeStamp(pageId: String, dirtyPageRect: CGRect, lodBucket: Int) {
        emptyAnnotations.removeAll(keepingCapacity: true)
        for tile in tiles.values where tile.key.pageId == pageId && tile.pageRect.intersects(dirtyPageRect) {
            let stampExtent = tile.pageRect.intersection(dirtyPageRect)
            if tile.key.lodBucket != lodBucket || !tile.textureRect.contains(stampExtent) {
                tile.isDirty = true
            }
            if tile.isDirty {
                tile.requiresImmediateRefresh = true
            }
        }
    }

    /// Incremental opaque ink must reach both cached representations when switching tools.
    func cleanTiles(pageId: String, dirtyPageRect: CGRect, lodBucket: Int) -> [CachedTile] {
        var result: [CachedTile] = []
        for (_, tile) in tiles where tile.key.pageId == pageId && tile.key.lodBucket == lodBucket && (tile.key.pass == 0 || tile.key.pass == 2) && !tile.isDirty {
            if tile.pageRect.intersects(dirtyPageRect) {
                result.append(tile)
            }
        }
        return result
    }

    /// Marks only tiles intersecting `dirtyPageRect` as needing re-rasterization.
    func invalidate(pageId: String, dirtyPageRect: CGRect, requiresImmediateRefresh: Bool = false) {
        emptyAnnotations.removeAll(keepingCapacity: true)
        for (_, tile) in tiles where tile.key.pageId == pageId {
            if tile.pageRect.intersects(dirtyPageRect) {
                tile.isDirty = true
                if requiresImmediateRefresh {
                    tile.requiresImmediateRefresh = true
                }
            }
        }
    }

    /// Marks every cached tile for `pageId` dirty (e.g. paper surface/template switch or undo/redo).
    func invalidatePage(_ pageId: String, requiresImmediateRefresh: Bool = false) {
        emptyAnnotations.removeAll(keepingCapacity: true)
        for (_, tile) in tiles where tile.key.pageId == pageId {
            tile.isDirty = true
            // A Pencil interruption can remove the reveal before its first frame.
            if requiresImmediateRefresh { tile.requiresImmediateRefresh = true }
        }
    }

    /// Immediately evicts old zoom-bucket tiles for `pageId` when zoom crosses an LOD boundary.
    /// O(1) zero-alloc no-op on steady-state frames where `lodBucket` is unchanged.
    func pruneOtherLodBuckets(for pageId: String, keeping lodBucket: Int) {
        if activeLodByPage[pageId] == lodBucket {
            return
        }
        emptyAnnotations.removeAll(keepingCapacity: true)
        activeLodByPage[pageId] = lodBucket
        let dropKeys = tiles.keys.filter { $0.pageId == pageId && $0.lodBucket != lodBucket }
        for key in dropKeys {
            if let removed = tiles.removeValue(forKey: key) {
                totalBytes = max(0, totalBytes - removed.byteCost)
            }
        }
    }

    /// Drops tiles belonging to pages other than `keepPageIds` to keep RAM minimal.
    func prunePages(keeping keepPageIds: Set<String>) {
        emptyAnnotations.removeAll(keepingCapacity: true)
        activeLodByPage = activeLodByPage.filter { keepPageIds.contains($0.key) }
        let dropKeys = tiles.keys.filter { !keepPageIds.contains($0.pageId) }
        for key in dropKeys {
            if let removed = tiles.removeValue(forKey: key) {
                totalBytes = max(0, totalBytes - removed.byteCost)
            }
        }
    }

    func evictAll() {
        emptyAnnotations.removeAll(keepingCapacity: true)
        tiles.removeAll(keepingCapacity: false)
        activeLodByPage.removeAll(keepingCapacity: false)
        totalBytes = 0
    }

    var currentMemoryBytes: Int { totalBytes }
    var tileCount: Int { tiles.count }
    var tileBudget: Int { memoryBudgetBytes / Self.bytesPerTile }

    private func evictIfNeeded(incomingBytes: Int) {
        guard totalBytes + incomingBytes > memoryBudgetBytes else { return }
        let sortedByAge = tiles.values.sorted { $0.lastUsedFrame < $1.lastUsedFrame }
        for victim in sortedByAge {
            if totalBytes + incomingBytes <= memoryBudgetBytes {
                break
            }
            tiles.removeValue(forKey: victim.key)
            totalBytes = max(0, totalBytes - victim.byteCost)
        }
    }
}
