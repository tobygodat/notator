import CoreGraphics
import Foundation
import Metal
import UIKit

/// Coordinate key for a committed 512x512 page tile at a quantized zoom LOD bucket.
struct TileKey: Hashable, Sendable {
    let pageId: String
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
    var lastUsedFrame: UInt64 = 0
    let byteCost: Int

    init(key: TileKey, texture: MTLTexture, pageRect: CGRect, byteCost: Int) {
        self.key = key
        self.texture = texture
        self.pageRect = pageRect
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

/// Strictly budgeted 512x512 `bgra8Unorm` LRU tile cache (36 MB max; ~36 tiles = ~9.4M px,
/// >1.6x full 12.9" screen). Evicts stale zoom-bucket tiles immediately on LOD change,
/// evicts LRU tiles at budget, and purges cleanly on `UIApplication.didReceiveMemoryWarningNotification`.
@MainActor
final class TileCache {
    static let tilePixelSize: Int = 512
    static let maxMemoryBytes: Int = 36 * 1024 * 1024 // 36 MB cap
    static let bytesPerTile: Int = tilePixelSize * tilePixelSize * 4 // 1 MB per 512x512 BGRA8 tile

    private let device: MTLDevice
    private var tiles: [TileKey: CachedTile] = [:]
    private var activeLodByPage: [String: Int] = [:]
    private var totalBytes: Int = 0
    private var frameCounter: UInt64 = 0
    private var memoryWarningToken: NotificationToken?
    var onMemoryWarning: (() -> Void)?

    init(device: MTLDevice) {
        self.device = device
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

    /// Quantize zoom into logarithmic LOD buckets (changes whenever zoom shifts by ~1.5x).
    /// Returns `(bucketIndex, tileWorldSizeInPagePoints)`.
    static func lodBucket(for zoom: CGFloat, screenScale: CGFloat) -> (bucket: Int, tileWorldPoints: CGFloat) {
        let effectiveScale = max(zoom * screenScale, 0.5)
        // Step every ~1.5x zoom so zooming stays sharp without thrashing tile re-renders
        let bucket = Int(floor(log(Double(effectiveScale)) / log(1.5)))
        let bucketScale = pow(1.5, Double(bucket))
        let tileWorldPoints = CGFloat(tilePixelSize) / CGFloat(bucketScale)
        return (bucket, tileWorldPoints)
    }

    func beginFrame() {
        frameCounter &+= 1
    }

    func tile(for key: TileKey, pageRect: CGRect) -> CachedTile? {
        if let existing = tiles[key] {
            existing.lastUsedFrame = frameCounter
            return existing
        }

        evictIfNeeded(incomingBytes: Self.bytesPerTile)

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

    /// Marks only tiles intersecting `dirtyPageRect` as needing re-rasterization.
    func invalidate(pageId: String, dirtyPageRect: CGRect) {
        for (_, tile) in tiles where tile.key.pageId == pageId {
            if tile.pageRect.intersects(dirtyPageRect) {
                tile.isDirty = true
            }
        }
    }

    /// Marks every cached tile for `pageId` dirty (e.g. paper surface/template switch or undo/redo).
    func invalidatePage(_ pageId: String) {
        for (_, tile) in tiles where tile.key.pageId == pageId {
            tile.isDirty = true
        }
    }

    /// Immediately evicts old zoom-bucket tiles for `pageId` when zoom crosses an LOD boundary.
    /// O(1) zero-alloc no-op on steady-state frames where `lodBucket` is unchanged.
    func pruneOtherLodBuckets(for pageId: String, keeping lodBucket: Int) {
        if activeLodByPage[pageId] == lodBucket {
            return
        }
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
        activeLodByPage = activeLodByPage.filter { keepPageIds.contains($0.key) }
        let dropKeys = tiles.keys.filter { !keepPageIds.contains($0.pageId) }
        for key in dropKeys {
            if let removed = tiles.removeValue(forKey: key) {
                totalBytes = max(0, totalBytes - removed.byteCost)
            }
        }
    }

    func evictAll() {
        tiles.removeAll(keepingCapacity: false)
        activeLodByPage.removeAll(keepingCapacity: false)
        totalBytes = 0
    }

    var currentMemoryBytes: Int { totalBytes }
    var tileCount: Int { tiles.count }

    private func evictIfNeeded(incomingBytes: Int) {
        guard totalBytes + incomingBytes > Self.maxMemoryBytes else { return }
        let sortedByAge = tiles.values.sorted { $0.lastUsedFrame < $1.lastUsedFrame }
        for victim in sortedByAge {
            if totalBytes + incomingBytes <= Self.maxMemoryBytes {
                break
            }
            tiles.removeValue(forKey: victim.key)
            totalBytes = max(0, totalBytes - victim.byteCost)
        }
    }
}
