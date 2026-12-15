import CNotatorCore
import CoreGraphics
import Foundation
import Metal
import QuartzCore
import SwiftUI
import UIKit
import os
import simd

extension PaperShadowUniforms {
    // The fragment shader discards the interior beyond the offset shadow's
    // two-point inner edge. Keep the original quad for identical edge derivatives.
    func forEachShadowBand(width: Int, height: Int, _ draw: (MTLScissorRect) -> Void) {
        guard width > 0, height > 0 else { return }
        let scale = SIMD2(Float(width), Float(height)) / viewportSize
        let inset = SIMD2<Float>(repeating: abs(shadowOffsetY) + cornerRadius + 3)
        let lower = (pageOriginScreen + inset) * scale
        let upper = (pageOriginScreen + pageSizeScreen - inset) * scale
        func clipped(_ pixel: Float, to limit: Int) -> Int {
            Int(min(Float(limit), max(0, pixel)))
        }
        let left = clipped(ceil(lower.x) + 2, to: width)
        let top = clipped(ceil(lower.y) + 2, to: height)
        let right = clipped(floor(upper.x) - 2, to: width)
        let bottom = clipped(floor(upper.y) - 2, to: height)
        guard left < right, top < bottom else {
            draw(MTLScissorRect(x: 0, y: 0, width: width, height: height))
            return
        }
        if top > 0 { draw(MTLScissorRect(x: 0, y: 0, width: width, height: top)) }
        if bottom < height { draw(MTLScissorRect(x: 0, y: bottom, width: width, height: height - bottom)) }
        if left > 0 { draw(MTLScissorRect(x: 0, y: top, width: left, height: bottom - top)) }
        if right < width { draw(MTLScissorRect(x: right, y: top, width: width - right, height: bottom - top)) }
    }
}

/// Layout frame of a single page inside the continuous vertical multi-page document stack.
struct PageLayoutFrame: Equatable, Sendable {
    let page: PageSummary
    let docFrame: CGRect
    let index: Int
}

extension Array where Element == PageLayoutFrame {
    // The page stack is ordered and non-overlapping. Keep both scrolling and
    // rendering proportional to the visible range, even in a large textbook.
    func firstPageEnding(atOrAfter y: CGFloat) -> Int {
        var low = startIndex, high = endIndex
        while low < high {
            let mid = low + (high - low) / 2
            if self[mid].docFrame.maxY < y { low = mid + 1 } else { high = mid }
        }
        return low
    }

    func nearestPageIndex(toY y: CGFloat) -> Int? {
        guard !isEmpty else { return nil }
        let next = firstPageEnding(atOrAfter: y)
        if next == endIndex { return endIndex - 1 }
        if next > 0, y - self[next - 1].docFrame.maxY <= self[next].docFrame.minY - y {
            return next - 1
        }
        return next
    }
}

/// Demand-driven 3-layer Metal Ink Renderer streaming zero-copy `NotatorInkVertex` buffers
/// straight from Rust `notator-core`:
/// - Layer 1: Paper template + Committed 512x512 LRU Tile Cache (dirty-rect re-rasterized only on change)
/// - Layer 2: Active in-progress stroke layer (highlighter composited behind ink)
/// - Layer 3: Ephemeral predicted tail overlay (cleared every frame) + Scribble-to-Erase terracotta wash +
///            140ms dissolve overlay + Lasso marquee + 120Hz hover cursor & stroke highlight
@MainActor
final class MetalInkRenderer {
    private static let logger = Logger(subsystem: "com.tobygodat.notator", category: "MetalInkRenderer")

    private static let maxFramesInFlight = 2
    nonisolated private static let defaultArenaBytes = 256 * 1024
    nonisolated private static let maxRetainedArenaBytes = 1024 * 1024

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let shaders: InkShaderLibrary
    let tileCache: TileCache
    let pdfTextureCache: PDFTextureCache

    // Double-buffered per-frame linear bump arena so every draw call in flight reads an
    // immutable (MTLBuffer, offset) slice until GPU completion (zero intra/inter-frame races)
    // while keeping queue depth <= 2 frames (eliminating 3-frame CAMetalLayer FIFO stall).
    private let inFlightSemaphore = DispatchSemaphore(value: maxFramesInFlight)
    private var frameRingIndex: Int = 0
    private var frameRevisions = [UInt64](repeating: 0, count: maxFramesInFlight)
    private var frameArenas: [MTLBuffer?] = Array(repeating: nil, count: maxFramesInFlight)

    private struct VisiblePageTiles {
        let layout: PageLayoutFrame
        enum Layers { case flattenedPaper, layeredPaper, pdf }
        let layers: Layers
        let pdfBase: PDFBasePageTexture?
        let pdfDetail: PDFDetailTexture?
        let underlayStart: Int
        let underlayCount: Int
        let tileStart: Int
        let tileCount: Int
    }

    // Pre-allocated per-frame scratch buffers to keep the 120Hz render loop allocation-free.
    private var visiblePageTilesScratch: [VisiblePageTiles] = []
    private var visibleTilesScratch: [CachedTile] = []
    private var visibleUnderlayTilesScratch: [CachedTile] = []
    private var visiblePageIdsScratch: Set<String> = []
    private var keepPageIdsScratch: Set<String> = []
    private var lastKeptPageIds: Set<String> = []
    private var pdfKeepPageIdsScratch: Set<String> = []
    private var lastPDFKeptPageIds: Set<String> = []
    private var mipmapPendingTexturesScratch: [MTLTexture] = []
    private var lassoPointsScratch: [SIMD2<Float>] = []

    // Dedicated 512x512 private scratch texture for non-compounding max-alpha highlighter tiles.
    private let highlighterAccumTexture: MTLTexture
    // 1x1 white fallback texture for instant zero-hitch PDF page placeholder while async render finishes.
    private let whitePlaceholderTexture: MTLTexture

    /// Lightweight per-frame telemetry returned to the optional on-device 120Hz benchmark harness.
    struct RenderMetrics: Sendable {
        var restoredInkUploadBytes = 0
        var restoreInkMs: Double = 0
        var drewPDFBase = false
        var renderWallMs: Double?
        var inFlightWaitMs: Double?
        var vertexUploadBytes: Int?
        var tileRasterCpuUs: Double = 0
        var dirtyTileCount: Int = 0
        var annotationQueries = 0
        var submitted = false
        var deferredForGPU = false
        var hasRemainingDirtyTiles: Bool = false
        var nextDrawableWaitUs: Double = 0
        var encodeSubmitUs: Double = 0
        var submittedAt: CFTimeInterval = 0
        var frameId: Int = 0
    }

    /// Optional GPU completion and presentation callbacks for the 120Hz benchmark harness (nil during normal drawing).
    var onFrameGPUCompleted: (@Sendable (_ frameId: Int, _ gpuDurationMs: Double) -> Void)?
    var onPencilGPUCompleted: (@Sendable (Int, CFTimeInterval, CFTimeInterval) -> Void)?
    var onFramePresented: (@Sendable (_ frameId: Int, _ presentedTime: CFTimeInterval) -> Void)?

    /// Per-frame bump allocator, retaining up to 1 MiB per slot (2 MiB for long live strokes).
    /// Burst frames (e.g. full-page dirty tile rasterization) spill into transient overflow chunks
    /// freed automatically on GPU completion instead of pinning multi-MB buffers forever.
    private struct FrameVertexArena {
        var reusableBuffer: MTLBuffer?
        var revision: UInt64
        private var activeBuffer: MTLBuffer?
        private var usingReusableBuffer: Bool = true
        var offset: Int = 0
        var totalBytesWritten: Int = 0

        init(reusableBuffer: MTLBuffer?, revision: UInt64) {
            self.revision = revision
            self.reusableBuffer = reusableBuffer
            self.activeBuffer = reusableBuffer
            self.usingReusableBuffer = true
        }

        @MainActor mutating func write(
            bytes: UnsafeRawPointer,
            count: Int,
            device: MTLDevice,
            livePen: NotatorBridge? = nil
        ) -> (MTLBuffer, Int)? {
            guard count > 0 else { return nil }
            let alignedOffset = (offset + 15) & ~15
            // Only a live mesh at byte zero can reuse this slot's previous prefix.
            // Any tile upload at zero, buffer growth or eviction loses that proof.
            var skip = 0
            if alignedOffset == 0 {
                if let livePen {
                    let prefix = livePen.activeVertexPrefix(revision: &revision)
                    skip = min(count, prefix * MemoryLayout<NotatorInkVertex>.stride)
                } else {
                    revision = 0
                }
            }
            if let existing = activeBuffer, alignedOffset + count <= existing.length {
                if skip < count {
                    existing.contents().advanced(by: alignedOffset + skip)
                        .copyMemory(from: bytes.advanced(by: skip), byteCount: count - skip)
                }
                offset = alignedOffset + count
                totalBytesWritten += count - skip
                return (existing, alignedOffset)
            }

            // Earlier draw calls in this command buffer remain backed by the previous
            // MTLBuffer (retained by MTLRenderCommandEncoder until commandBuffer finishes).
            let reusableLen = reusableBuffer?.length ?? 0
            let limit = MetalInkRenderer.maxRetainedArenaBytes * (livePen == nil ? 1 : 2)
            if usingReusableBuffer && reusableLen < limit && count <= limit {
                // Leave room for the next input batch, even when the first frame
                // sees a long line that is already larger than the default slot.
                var grownLen = max(reusableLen * 2, MetalInkRenderer.defaultArenaBytes)
                while grownLen < count { grownLen *= 2 }
                grownLen = min(grownLen, limit)
                guard let newBuf = device.makeBuffer(length: grownLen, options: .storageModeShared) else {
                    revision = 0
                    return nil
                }
                if alignedOffset != 0 { revision = 0 }
                newBuf.contents().copyMemory(from: bytes, byteCount: count)
                reusableBuffer = newBuf
                activeBuffer = newBuf
                offset = count
                totalBytesWritten += count
                return (newBuf, 0)
            }

            // Transient burst overflow chunk: never doubles exponentially and never replaces `reusableBuffer`.
            if alignedOffset == 0 { revision = 0 }
            let overflowLen = max(count, MetalInkRenderer.maxRetainedArenaBytes)
            guard let overflowBuf = device.makeBuffer(length: overflowLen, options: .storageModeShared) else {
                return nil
            }
            overflowBuf.contents().copyMemory(from: bytes, byteCount: count)
            activeBuffer = overflowBuf
            usingReusableBuffer = false
            offset = count
            totalBytesWritten += count
            return (overflowBuf, 0)
        }
    }

    init?(
        device: MTLDevice? = nil,
        tileCacheMaxBytes: Int = TileCache.maxMemoryBytes,
        pdfStore: PDFDocumentStore = .shared
    ) {
        guard let device = device ?? MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue()
        else {
            Self.logger.error("Metal device or command queue unavailable.")
            return nil
        }

        let hlDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: TileCache.tilePixelSize,
            height: TileCache.tilePixelSize,
            mipmapped: false
        )
        hlDesc.usage = [.renderTarget, .shaderRead]
        hlDesc.storageMode = .private

        let whiteDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: 1,
            height: 1,
            mipmapped: false
        )
        whiteDesc.usage = .shaderRead
        whiteDesc.storageMode = .shared

        do {
            let shaders = try InkShaderLibrary(device: device, pixelFormat: .bgra8Unorm)
            guard let hlTex = device.makeTexture(descriptor: hlDesc),
                  let whiteTex = device.makeTexture(descriptor: whiteDesc)
            else {
                Self.logger.error("Failed to allocate Metal scratch textures.")
                return nil
            }
            var whitePixel: [UInt8] = [255, 255, 255, 255]
            whiteTex.replace(
                region: MTLRegionMake2D(0, 0, 1, 1),
                mipmapLevel: 0,
                withBytes: &whitePixel,
                bytesPerRow: 4
            )
            whiteTex.label = "Notator.WhitePlaceholder"

            self.device = device
            self.commandQueue = queue
            self.shaders = shaders
            self.tileCache = TileCache(device: device, maxMemoryBytes: tileCacheMaxBytes)
            self.pdfTextureCache = PDFTextureCache(device: device, pdfStore: pdfStore)
            self.highlighterAccumTexture = hlTex
            self.whitePlaceholderTexture = whiteTex
            self.visiblePageTilesScratch.reserveCapacity(8)
            self.visibleTilesScratch.reserveCapacity(48)
            self.visibleUnderlayTilesScratch.reserveCapacity(24)
            self.visiblePageIdsScratch.reserveCapacity(8)
            self.keepPageIdsScratch.reserveCapacity(8)
            self.pdfKeepPageIdsScratch.reserveCapacity(8)
            self.mipmapPendingTexturesScratch.reserveCapacity(4)
            self.lassoPointsScratch.reserveCapacity(256)
            self.pdfTextureCache.onTextureInstalled = { [weak self] in self?.updateTileBudget() }
            self.tileCache.onMemoryWarning = { [weak self] in
                self?.trimIdleMemory()
            }
        } catch {
            Self.logger.error("Failed to compile Notator Metal shaders: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Shrinks any retained arena buffer larger than `defaultArenaBytes` (256 KB) when idle
    /// or under memory pressure. Safe while GPU work finishes because command buffers retain
    /// their bound `MTLBuffer`s independently until completion.
    func trimIdleMemory() {
        for i in 0..<frameArenas.count {
            if let buf = frameArenas[i], buf.length > Self.defaultArenaBytes {
                frameArenas[i] = nil
                frameRevisions[i] = 0
            }
        }
    }

    struct PaperReveal {
        let previous: MTLTexture
        let camera: CanvasCamera
        let viewSize: CGSize
        let pages: Set<String>
        let started: CFTimeInterval
        let reduceMotion: Bool
        let destination: NotatorTokens.PaperSurface

        func progress(at time: CFTimeInterval) -> Float {
            let duration = reduceMotion ? NotatorTokens.Motion.paperDissolve : NotatorTokens.Motion.paperBloom
            return Float(min(1, max(0, (time - started) / duration)))
        }
    }

    /// Capture the previous composite on the same queue before replacing its tiles.
    /// Match the drawable so fine rules and nib edges stay sharp outside the bloom.
    func capturePaper(in state: FrameState, pages: Set<String>, destination: NotatorTokens.PaperSurface,
                      reduceMotion: Bool) -> PaperReveal? {
        let width = Int((state.viewSize.width * state.contentScale).rounded())
        let height = Int((state.viewSize.height * state.contentScale).rounded())
        guard !pages.isEmpty, width > 1, height > 1, width * height <= 6_500_000 else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
        )
        desc.storageMode = .private
        desc.usage = [.renderTarget, .shaderRead]
        guard let texture = device.makeTexture(descriptor: desc) else { return nil }
        var snapshot = state
        snapshot.allowTilePrefetch = false
        snapshot.allowPDFDetailUpgrade = false
        snapshot.hoverState = PencilHoverState()
        snapshot.straightedge = StraightedgeState()
        snapshot.dissolvingVertices = []
        if let prior = snapshot.paperReveal,
           prior.camera != state.camera || prior.viewSize != state.viewSize ||
           prior.previous.width != width || prior.previous.height != height ||
           prior.progress(at: state.currentTime) >= 1 || (reduceMotion && !prior.reduceMotion) {
            snapshot.paperReveal = nil
        }
        snapshot.isPaperCapture = true
        guard renderOffscreen(into: texture, state: snapshot, waitUntilCompleted: false).submitted else { return nil }
        return PaperReveal(previous: texture, camera: state.camera, viewSize: state.viewSize, pages: pages,
                           started: state.currentTime, reduceMotion: reduceMotion, destination: destination)
    }

    struct FrameState {
        var page: PageSummary
        var pageLayouts: [PageLayoutFrame]
        var activePageIndex: Int
        var camera: CanvasCamera
        var viewSize: CGSize
        var contentScale: CGFloat
        var deskColor: SIMD4<Float>
        var bridge: NotatorBridge
        var dissolvingVertices: [DissolvingVertices]
        var hoverState: PencilHoverState
        var straightedge: StraightedgeState
        var isDarkAppearance: Bool
        var toolSettings: ToolSettings
        var currentTime: CFTimeInterval
        var paperReveal: PaperReveal?
        var isPaperCapture = false
        var lockedTileZoom: CGFloat? = nil
        var isWriting = false
        var allowTilePrefetch: Bool = false
        var pruneCache: Bool = true
        var allowPDFDetailUpgrade: Bool = true
        var scrollDirectionHint: Int = 1
        var fastStampDirtyRect: CGRect? = nil
        var fastStampPageId: String? = nil
        var benchmarkFrameId: Int = -1
    }

    /// Renders a single frame into `metalLayer`. Invoked strictly on demand (0% idle GPU).
    /// Acquires `inFlightSemaphore` BEFORE CPU tile queries & dirty tile rasterization, and
    /// acquires `metalLayer.nextDrawable()` AFTER dirty tile rasterization so the drawable
    /// is held for <1 ms during the final composite pass.
    @discardableResult
    func render(
        into metalLayer: CAMetalLayer,
        preacquiredDrawable: CAMetalDrawable? = nil,
        acquireDrawable: (() -> CAMetalDrawable?)? = nil,
        state: FrameState
    ) -> RenderMetrics {
        let metrics = RenderMetrics(frameId: state.benchmarkFrameId)
        guard state.viewSize.width > 1, state.viewSize.height > 1 else {
            if state.benchmarkFrameId >= 0 {
                onFramePresented?(state.benchmarkFrameId, -1.0)
            }
            return metrics
        }

        return renderCore(
            state: state,
            acquireTarget: { metrics in
                let drawable: CAMetalDrawable
                let encodeStart: CFTimeInterval
                if let preacquiredDrawable {
                    drawable = preacquiredDrawable
                    encodeStart = CACurrentMediaTime()
                    metrics.nextDrawableWaitUs = 0.0
                } else {
                    let drawableWaitStart = CACurrentMediaTime()
                    let acquired = if let acquireDrawable { acquireDrawable() } else { metalLayer.nextDrawable() }
                    guard let acquired else { return nil }
                    drawable = acquired
                    encodeStart = CACurrentMediaTime()
                    metrics.nextDrawableWaitUs = (encodeStart - drawableWaitStart) * 1_000_000.0
                }
                return (drawable.texture, drawable, encodeStart)
            },
            waitUntilCompleted: false
        )
    }

    /// Renders a single frame offscreen into `targetTexture` using the exact production tile cache,
    /// asynchronous PDF background cache, and 3-layer composite pipeline (for headless verification).
    @discardableResult
    func renderOffscreen(
        into targetTexture: MTLTexture,
        state: FrameState,
        waitUntilCompleted: Bool = true
    ) -> RenderMetrics {
        let metrics = RenderMetrics(frameId: state.benchmarkFrameId)
        guard state.viewSize.width > 1, state.viewSize.height > 1 else {
            return metrics
        }
        return renderCore(
            state: state,
            acquireTarget: { metrics in
                metrics.nextDrawableWaitUs = 0.0
                return (targetTexture, nil, CACurrentMediaTime())
            },
            waitUntilCompleted: waitUntilCompleted
        )
    }

    private func renderCore(
        state: FrameState,
        acquireTarget: (inout RenderMetrics) -> (texture: MTLTexture, drawable: CAMetalDrawable?, encodeStart: CFTimeInterval)?,
        waitUntilCompleted: Bool
    ) -> RenderMetrics {
        var metrics = RenderMetrics(frameId: state.benchmarkFrameId)

        let measureRender = state.benchmarkFrameId >= 0 && onFrameGPUCompleted != nil
        let renderStart = measureRender ? CACurrentMediaTime() : nil
        // When both arenas are busy, keep accepting Pencil events. Retry with
        // the latest ink on the next tick without touching the stamp or cache.
        if waitUntilCompleted {
            inFlightSemaphore.wait()
        } else if inFlightSemaphore.wait(timeout: .now()) == .timedOut {
            metrics.deferredForGPU = true
            if state.benchmarkFrameId >= 0 { onFramePresented?(state.benchmarkFrameId, -1) }
            return metrics
        }
        if let renderStart { metrics.inFlightWaitMs = (CACurrentMediaTime() - renderStart) * 1000 }
        let ringSlot = frameRingIndex
        frameRingIndex = (frameRingIndex + 1) % Self.maxFramesInFlight
        var arena = FrameVertexArena(reusableBuffer: frameArenas[ringSlot], revision: frameRevisions[ringSlot])
        var committed = false
        var offscreenCommandBufferToCommitOnAbort: MTLCommandBuffer? = nil
        defer {
            visibleTilesScratch.removeAll(keepingCapacity: true)
            visiblePageTilesScratch.removeAll(keepingCapacity: true)
            visibleUnderlayTilesScratch.removeAll(keepingCapacity: true)
            mipmapPendingTexturesScratch.removeAll(keepingCapacity: true)
            frameArenas[ringSlot] = arena.reusableBuffer
            frameRevisions[ringSlot] = arena.revision
            if !committed {
                if let offscreenCB = offscreenCommandBufferToCommitOnAbort {
                    let sem = inFlightSemaphore
                    offscreenCB.addCompletedHandler { _ in
                        sem.signal()
                    }
                    offscreenCB.commit()
                } else {
                    // No submission consumed this slot. The other slot may still be in flight.
                    frameRingIndex = ringSlot
                    inFlightSemaphore.signal()
                }
                if state.benchmarkFrameId >= 0 {
                    onFramePresented?(state.benchmarkFrameId, -1.0)
                }
            }
        }

        guard let commandBuffer = commandQueue.makeCommandBuffer() else { return metrics }
        commandBuffer.label = "Notator.Frame"

        tileCache.beginFrame()
        pdfTextureCache.beginFrame()

        let layouts: [PageLayoutFrame] = if !state.pageLayouts.isEmpty {
            state.pageLayouts
        } else {
            [
                PageLayoutFrame(
                    page: state.page,
                    docFrame: CGRect(
                        x: 0,
                        y: 0,
                        width: CGFloat(max(state.page.canvasWidthPoints, 100)),
                        height: CGFloat(max(state.page.heightPoints, 100))
                    ),
                    index: 0
                ),
            ]
        }

        let activeLayout: PageLayoutFrame = if layouts.indices.contains(state.activePageIndex) {
            layouts[state.activePageIndex]
        } else {
            layouts[0]
        }
        let activePage = activeLayout.page
        let activePageOrigin = activeLayout.docFrame.origin

        let visibleDocRect = state.camera.visiblePageRect(viewSize: state.viewSize)
        // Identify visible pages & prune caches keeping tight memory budget (<80 MB across 200+ pages).
        var minVisibleIdx = Int.max
        var maxVisibleIdx = -1
        let activeIsHL = state.bridge.activeStrokeIsHighlighter()
        // During a zoom gesture one flattened tile covers both layers at the locked LOD.
        var layerActivePaper = state.lockedTileZoom == nil || activeIsHL
        visiblePageIdsScratch.removeAll(keepingCapacity: true)
        var revealBounds = CGRect.null
        let start = layouts.firstPageEnding(atOrAfter: visibleDocRect.minY)
        for i in start..<layouts.endIndex {
            if layouts[i].docFrame.minY > visibleDocRect.maxY { break }
            if layouts[i].docFrame.intersects(visibleDocRect) {
                // An all-pages change should cross the gutter once, with no second drop.
                if state.paperReveal?.pages.contains(layouts[i].page.id) == true {
                    revealBounds = revealBounds.union(visibleDocRect.intersection(layouts[i].docFrame))
                }
                if i < minVisibleIdx { minVisibleIdx = i }
                if i > maxVisibleIdx { maxVisibleIdx = i }
                if layouts[i].page.hasPDFBackground { visiblePageIdsScratch.insert(layouts[i].page.id) }
            }
        }

        updateTileBudget()

        func visibleLocalRect(for layout: PageLayoutFrame) -> CGRect {
            visibleDocRect.intersection(layout.docFrame).offsetBy(dx: -layout.docFrame.minX, dy: -layout.docFrame.minY)
        }

        func tileBounds(in rect: CGRect, tileSize: CGFloat) -> (x: ClosedRange<Int>, y: ClosedRange<Int>) {
            let minX = max(0, Int(floor(rect.minX / tileSize)))
            let maxX = max(minX, Int(floor((rect.maxX - 0.001) / tileSize)))
            let minY = max(0, Int(floor(rect.minY / tileSize)))
            let maxY = max(minY, Int(floor((rect.maxY - 0.001) / tileSize)))
            return (minX...maxX, minY...maxY)
        }

        let nativeLOD = TileCache.lodBucket(for: state.camera.zoom, screenScale: state.contentScale)
        var (lodBucket, tileWorldPts) = if let lockedZoom = state.lockedTileZoom {
            TileCache.lodBucket(for: lockedZoom, screenScale: state.contentScale)
        } else {
            nativeLOD
        }
        // A zoom-out exposes more page area. Fit the supersampled tiles in the cache so
        // consecutive frames don't evict and re-rasterize the same visible content.
        if minVisibleIdx <= maxVisibleIdx {
            while true {
                var visibleTileCount = 0
                for idx in minVisibleIdx...maxVisibleIdx {
                    let layout = layouts[idx]
                    let local = visibleLocalRect(for: layout)
                    guard !local.isNull && !local.isEmpty else { continue }
                    let bounds = tileBounds(in: local, tileSize: tileWorldPts)
                    let passes = layout.page.hasPDFBackground || (layerActivePaper && layout.page.id == activePage.id) ? 2 : 1
                    visibleTileCount += bounds.x.count * bounds.y.count * passes
                }
                if visibleTileCount <= tileCache.tileBudget { break }
                if lodBucket <= nativeLOD.bucket {
                    layerActivePaper = false
                    break
                }
                lodBucket -= 1
                tileWorldPts = CGFloat(TileCache.tilePixelSize) / pow(1.25, CGFloat(lodBucket))
            }
        }

        keepPageIdsScratch.removeAll(keepingCapacity: true)
        keepPageIdsScratch.insert(activePage.id)
        pdfKeepPageIdsScratch.removeAll(keepingCapacity: true)
        if activePage.hasPDFBackground {
            pdfKeepPageIdsScratch.insert(activePage.id)
        }
        if maxVisibleIdx >= minVisibleIdx {
            let keepStart = max(0, minVisibleIdx - 1)
            let keepEnd = min(layouts.count - 1, maxVisibleIdx + 1)
            for idx in keepStart...keepEnd {
                keepPageIdsScratch.insert(layouts[idx].page.id)
                if layouts[idx].page.hasPDFBackground {
                    pdfKeepPageIdsScratch.insert(layouts[idx].page.id)
                }
            }
            // Keep +2 lookahead PDF page in scroll direction warm asynchronously off-main-thread.
            let aheadIdx = state.scrollDirectionHint >= 0 ? (maxVisibleIdx + 2) : (minVisibleIdx - 2)
            if layouts.indices.contains(aheadIdx), layouts[aheadIdx].page.hasPDFBackground {
                pdfKeepPageIdsScratch.insert(layouts[aheadIdx].page.id)
            }
        }
        if state.pruneCache && keepPageIdsScratch != lastKeptPageIds {
            tileCache.prunePages(keeping: keepPageIdsScratch)
            lastKeptPageIds = keepPageIdsScratch
        }
        if state.pruneCache && pdfKeepPageIdsScratch != lastPDFKeptPageIds {
            pdfTextureCache.prunePages(keeping: pdfKeepPageIdsScratch)
            lastPDFKeptPageIds = pdfKeepPageIdsScratch
        }
        if state.pruneCache {
            pdfTextureCache.updateVisiblePages(visiblePageIdsScratch)
        }

        let tileStart = CACurrentMediaTime()
        visiblePageTilesScratch.removeAll(keepingCapacity: true)
        visibleTilesScratch.removeAll(keepingCapacity: true)
        visibleUnderlayTilesScratch.removeAll(keepingCapacity: true)
        mipmapPendingTexturesScratch.removeAll(keepingCapacity: true)
        var dirtyCount = 0
        var refreshDirtyCount = 0
        var hasRemainingDirtyTiles = false
        let maxDirtyRefreshesPerFrame = 2

        func canDeferRefresh(_ tile: CachedTile) -> Bool {
            // Never expose a checkerboard of stale tiles behind the reveal.
            tile.hasRenderedContent && !tile.requiresImmediateRefresh &&
                refreshDirtyCount >= maxDirtyRefreshesPerFrame &&
                state.paperReveal?.pages.contains(tile.key.pageId) != true
        }

        // Fast-path O(1) single-stroke tile stamping: when a Pen/Pencil stroke commits
        // onto already-clean cached tiles of the active page, stamp ONLY that stroke directly onto
        // those 1-2 tiles (`loadAction = .load`) instead of re-rasterizing all existing page strokes.
        if let stampRect = state.fastStampDirtyRect, !stampRect.isNull, !stampRect.isEmpty {
            let expanded = stampRect.insetBy(dx: -8, dy: -8)
            if state.fastStampPageId == activePage.id {
                tileCache.prepareForStrokeStamp(
                    pageId: activePage.id,
                    dirtyPageRect: expanded,
                    lodBucket: lodBucket
                )
                let cleanTargets = tileCache.cleanTiles(
                    pageId: activePage.id,
                    dirtyPageRect: expanded,
                    lodBucket: lodBucket
                )
                if !cleanTargets.isEmpty {
                    state.bridge.withLastCommittedStrokeVertices { strokeBuf in
                        guard strokeBuf.count >= 3 else { return }
                        for tile in cleanTargets {
                            stampStrokeOnTile(
                                tile,
                                vertices: strokeBuf,
                                commandBuffer: commandBuffer,
                                page: activePage,
                                arena: &arena
                            )
                            dirtyCount += 1
                        }
                    }
                }
            } else if let targetId = state.fastStampPageId {
                tileCache.invalidate(pageId: targetId, dirtyPageRect: expanded, requiresImmediateRefresh: true)
            }
        }

        if maxVisibleIdx >= minVisibleIdx {
            let screenPixelsPerPoint = state.camera.zoom * state.contentScale

            // 1. Update dirty ink/paper tiles & look up async PDF textures BEFORE acquiring drawable.
            for idx in minVisibleIdx...maxVisibleIdx {
                let layout = layouts[idx]
                let visibleLocal = visibleLocalRect(for: layout)
                guard !visibleLocal.isNull && !visibleLocal.isEmpty else { continue }

                if state.pruneCache {
                    tileCache.pruneOtherLodBuckets(for: layout.page.id, keeping: lodBucket)
                }

                let bounds = tileBounds(in: visibleLocal, tileSize: tileWorldPts)

                let usePDF = layout.page.hasPDFBackground && !pdfTextureCache.isBaseUnavailable(for: layout.page)
                if usePDF || (layerActivePaper && layout.page.id == activePage.id) {
                    let pdfBase = usePDF ? pdfTextureCache.baseTexture(for: layout.page, priority: 0) : nil
                    if let pdfBase, pdfBase.needsMipmaps {
                        mipmapPendingTexturesScratch.append(pdfBase.texture)
                        pdfBase.needsMipmaps = false
                    }
                    let estimatedBasePxPerPt: CGFloat = if let pdfBase {
                        pdfBase.pixelsPerPoint
                    } else {
                        CGFloat(PDFTextureCache.basePixelDimensions(for: layout.docFrame.size).width)
                            / max(layout.docFrame.width, 1.0)
                    }
                    let pdfDetail = usePDF ? pdfTextureCache.detailTexture(
                        for: layout.page,
                        visibleLocalRect: visibleLocal,
                        requiredPixelsPerPoint: screenPixelsPerPoint,
                        basePixelsPerPoint: estimatedBasePxPerPt,
                        allowRequest: state.allowPDFDetailUpgrade
                    ) : nil

                    let hlStartIdx = visibleUnderlayTilesScratch.count
                    let inkStartIdx = visibleTilesScratch.count

                    // Fast path for unannotated PDF pages: 2 O(1) spatial queries over visibleLocal skip
                    // the entire per-tile loop when the page has no cached tiles and zero visible strokes.
                    var needTileLoop = !usePDF || tileCache.hasTiles(forPageId: layout.page.id)
                    if !needTileLoop {
                        let visibleQuery = NotatorRect.from(visibleLocal.insetBy(dx: -4, dy: -4))
                        state.bridge.withPageRectVertices(
                            pageId: layout.page.id,
                            rect: visibleQuery,
                            pass: NOTATOR_PASS_HIGHLIGHTER
                        ) { buf in
                            if buf.count >= 3 { needTileLoop = true }
                        }
                        if !needTileLoop {
                            state.bridge.withPageRectVertices(
                                pageId: layout.page.id,
                                rect: visibleQuery,
                                pass: NOTATOR_PASS_INK
                            ) { buf in
                                if buf.count >= 3 { needTileLoop = true }
                            }
                        }
                    }

                    // Only allocate/rasterize transparent ink & highlighter tiles where strokes actually exist.
                    if needTileLoop {
                        for ty in bounds.y {
                        for tx in bounds.x {
                            let tileRect = CGRect(
                                x: CGFloat(tx) * tileWorldPts,
                                y: CGFloat(ty) * tileWorldPts,
                                width: tileWorldPts,
                                height: tileWorldPts
                            )
                            let queryRect = NotatorRect.from(tileRect.insetBy(dx: -4, dy: -4))

                            var refreshedPaperUnderlay = false
                            let hlKey = TileKey(
                                pageId: layout.page.id,
                                tileX: tx,
                                tileY: ty,
                                lodBucket: lodBucket,
                                pass: usePDF ? 1 : 3
                            )
                            let existingHL = tileCache.existingTile(for: hlKey)
                            if let existingHL, !existingHL.isDirty {
                                visibleUnderlayTilesScratch.append(existingHL)
                            } else if let existingHL, canDeferRefresh(existingHL) {
                                hasRemainingDirtyTiles = true
                                visibleUnderlayTilesScratch.append(existingHL)
                            } else if usePDF && tileCache.isEmptyAnnotation(hlKey) {
                                // No highlighter texture needed.
                            } else if !usePDF {
                                if let tile = tileCache.tile(for: hlKey, pageRect: tileRect) {
                                    let wasRendered = tile.hasRenderedContent
                                    rasterizePaperTile(tile, commandBuffer: commandBuffer, page: layout.page,
                                                      bridge: state.bridge, arena: &arena)
                                    tile.isDirty = false
                                    tile.hasRenderedContent = true
                                    dirtyCount += 1
                                    if wasRendered {
                                        refreshDirtyCount += 1
                                        refreshedPaperUnderlay = true
                                    }
                                    visibleUnderlayTilesScratch.append(tile)
                                }
                            } else {
                                let wasRendered = existingHL?.hasRenderedContent ?? false
                                var hasHL = false
                                metrics.annotationQueries += 1
                                state.bridge.withPageRectVertices(
                                    pageId: layout.page.id,
                                    rect: queryRect,
                                    pass: NOTATOR_PASS_HIGHLIGHTER
                                ) { hlBuf in
                                    guard hlBuf.count >= 3 else {
                                        tileCache.noteEmptyAnnotation(hlKey)
                                        return
                                    }
                                    guard let crop = annotationPixelBounds(hlBuf, in: tileRect),
                                          let tile = tileCache.tile(for: hlKey, pageRect: tileRect, pixelCrop: crop)
                                    else { return }
                                    rasterizePDFHighlighterTile(
                                        tile,
                                        vertices: hlBuf,
                                        commandBuffer: commandBuffer,
                                        page: layout.page,
                                        arena: &arena
                                    )
                                    tile.isDirty = false
                                    tile.hasRenderedContent = true
                                    dirtyCount += 1
                                    if wasRendered {
                                        refreshDirtyCount += 1
                                    }
                                    visibleUnderlayTilesScratch.append(tile)
                                    hasHL = true
                                }
                                if !hasHL {
                                    tileCache.removeTile(for: hlKey)
                                }
                            }

                            let inkKey = TileKey(
                                pageId: layout.page.id,
                                tileX: tx,
                                tileY: ty,
                                lodBucket: lodBucket,
                                pass: 0
                            )
                            let existingInk = tileCache.existingTile(for: inkKey)
                            if let existingInk, !existingInk.isDirty {
                                visibleTilesScratch.append(existingInk)
                            } else if let existingInk, !refreshedPaperUnderlay && canDeferRefresh(existingInk) {
                                hasRemainingDirtyTiles = true
                                visibleTilesScratch.append(existingInk)
                            } else if !tileCache.isEmptyAnnotation(inkKey) {
                                let wasRendered = existingInk?.hasRenderedContent ?? false
                                var hasInk = false
                                metrics.annotationQueries += 1
                                state.bridge.withPageRectVertices(
                                    pageId: layout.page.id,
                                    rect: queryRect,
                                    pass: NOTATOR_PASS_INK
                                ) { inkBuf in
                                    guard inkBuf.count >= 3 else {
                                        tileCache.noteEmptyAnnotation(inkKey)
                                        return
                                    }
                                    // A paper tile reserves room for new pen stamps anywhere in the cell.
                                    let crop = usePDF ? annotationPixelBounds(inkBuf, in: tileRect) : nil
                                    guard (!usePDF || crop != nil),
                                          let tile = tileCache.tile(for: inkKey, pageRect: tileRect, pixelCrop: crop)
                                    else { return }
                                    rasterizePDFInkTile(
                                        tile,
                                        vertices: inkBuf,
                                        commandBuffer: commandBuffer,
                                        page: layout.page,
                                        arena: &arena
                                    )
                                    tile.isDirty = false
                                    tile.hasRenderedContent = true
                                    dirtyCount += 1
                                    if wasRendered && !refreshedPaperUnderlay {
                                        refreshDirtyCount += 1
                                    }
                                    visibleTilesScratch.append(tile)
                                    hasInk = true
                                }
                                if !hasInk {
                                    tileCache.removeTile(for: inkKey)
                                }
                            }
                        }
                    }
                    }

                    visiblePageTilesScratch.append(
                        VisiblePageTiles(
                            layout: layout,
                            layers: usePDF ? .pdf : .layeredPaper,
                            pdfBase: pdfBase,
                            pdfDetail: pdfDetail,
                            underlayStart: hlStartIdx,
                            underlayCount: visibleUnderlayTilesScratch.count - hlStartIdx,
                            tileStart: inkStartIdx,
                            tileCount: visibleTilesScratch.count - inkStartIdx
                        )
                    )
                } else {
                    let tileStartIdx = visibleTilesScratch.count
                    for ty in bounds.y {
                        for tx in bounds.x {
                            let tileRect = CGRect(
                                x: CGFloat(tx) * tileWorldPts,
                                y: CGFloat(ty) * tileWorldPts,
                                width: tileWorldPts,
                                height: tileWorldPts
                            )
                            let key = TileKey(
                                pageId: layout.page.id,
                                tileX: tx,
                                tileY: ty,
                                lodBucket: lodBucket,
                                pass: 2
                            )
                            guard let tile = tileCache.tile(for: key, pageRect: tileRect) else { continue }
                            if tile.isDirty {
                                // Limit background refreshes. New tiles and pen-lift updates need fresh pixels now.
                                if !canDeferRefresh(tile) {
                                    let wasRendered = tile.hasRenderedContent
                                    rasterizePaperTile(
                                        tile,
                                        commandBuffer: commandBuffer,
                                        page: layout.page,
                                        bridge: state.bridge,
                                        arena: &arena
                                    )
                                    tile.isDirty = false
                                    tile.hasRenderedContent = true
                                    dirtyCount += 1
                                    if wasRendered {
                                        refreshDirtyCount += 1
                                    }
                                } else {
                                    hasRemainingDirtyTiles = true
                                }
                            }
                            visibleTilesScratch.append(tile)
                        }
                    }
                    let count = visibleTilesScratch.count - tileStartIdx
                    if count > 0 {
                        visiblePageTilesScratch.append(
                            VisiblePageTiles(
                                layout: layout,
                                layers: .flattenedPaper,
                                pdfBase: nil,
                                pdfDetail: nil,
                                underlayStart: 0,
                                underlayCount: 0,
                                tileStart: tileStartIdx,
                                tileCount: count
                            )
                        )
                    }
                }
            }

            // Keep the current page sharp while the Pencil is down. Resume
            // speculative work at lift, or immediately on pan.
            if !state.isWriting {
                let neighborPDFStart = max(0, minVisibleIdx - 1)
                let neighborPDFEnd = min(layouts.count - 1, maxVisibleIdx + 1)
                for idx in neighborPDFStart...neighborPDFEnd where idx < minVisibleIdx || idx > maxVisibleIdx {
                    let page = layouts[idx].page
                    if page.hasPDFBackground {
                        _ = pdfTextureCache.baseTexture(for: page, priority: 2)
                    }
                }
                let aheadIdx = state.scrollDirectionHint >= 0 ? (maxVisibleIdx + 2) : (minVisibleIdx - 2)
                if layouts.indices.contains(aheadIdx), layouts[aheadIdx].page.hasPDFBackground {
                    _ = pdfTextureCache.baseTexture(for: layouts[aheadIdx].page, priority: 3)
                }
            }

            // On clean frames (0 visible dirty tiles) outside active strokes/pinches, opportunistically
            // pre-warm up to 2 adjacent offscreen procedural-paper tiles (PDF pages warm off-thread above).
            if dirtyCount == 0 && state.allowTilePrefetch {
                var prefetched = 0
                let prefetchStart = max(0, minVisibleIdx - 1)
                let prefetchEnd = min(layouts.count - 1, maxVisibleIdx + 1)

                prefetchPages: for idx in prefetchStart...prefetchEnd {
                    let layout = layouts[idx]
                    guard !layout.page.hasPDFBackground, !(layerActivePaper && layout.page.id == activePage.id) else { continue }
                    tileCache.pruneOtherLodBuckets(for: layout.page.id, keeping: lodBucket)
                    let pageW = layout.docFrame.width
                    let pageH = layout.docFrame.height
                    let pageMaxTX = Int(floor(max(pageW - 0.001, 0) / tileWorldPts))
                    let pageMaxTY = Int(floor(max(pageH - 0.001, 0) / tileWorldPts))

                    let expandedDoc = visibleDocRect.insetBy(dx: -tileWorldPts, dy: -tileWorldPts)
                    let clipped = expandedDoc.intersection(layout.docFrame)
                    guard !clipped.isNull && !clipped.isEmpty else { continue }

                    let localClip = CGRect(
                        x: clipped.minX - layout.docFrame.minX,
                        y: clipped.minY - layout.docFrame.minY,
                        width: clipped.width,
                        height: clipped.height
                    )
                    let prefMinTX = max(0, Int(floor(localClip.minX / tileWorldPts)))
                    let prefMaxTX = min(pageMaxTX, Int(floor(max(localClip.maxX - 0.001, 0) / tileWorldPts)))
                    let prefMinTY = max(0, Int(floor(localClip.minY / tileWorldPts)))
                    let prefMaxTY = min(pageMaxTY, Int(floor(max(localClip.maxY - 0.001, 0) / tileWorldPts)))

                    guard prefMinTX <= prefMaxTX && prefMinTY <= prefMaxTY else { continue }
                    for ty in prefMinTY...prefMaxTY {
                        for tx in prefMinTX...prefMaxTX {
                            let key = TileKey(
                                pageId: layout.page.id,
                                tileX: tx,
                                tileY: ty,
                                lodBucket: lodBucket,
                                pass: 2
                            )
                            if tileCache.isCachedAndClean(for: key) {
                                continue
                            }
                            let tileRect = CGRect(
                                x: CGFloat(tx) * tileWorldPts,
                                y: CGFloat(ty) * tileWorldPts,
                                width: tileWorldPts,
                                height: tileWorldPts
                            )
                            if let tile = tileCache.tile(for: key, pageRect: tileRect), tile.isDirty {
                                rasterizePaperTile(
                                    tile,
                                    commandBuffer: commandBuffer,
                                    page: layout.page,
                                    bridge: state.bridge,
                                    arena: &arena
                                )
                                tile.isDirty = false
                                tile.hasRenderedContent = true
                                prefetched += 1
                                if prefetched >= 2 {
                                    break prefetchPages
                                }
                            }
                        }
                    }
                }
            }
        }

        // Generate GPU mipmaps once for any newly uploaded Tier 1 PDF textures before compositing.
        if !mipmapPendingTexturesScratch.isEmpty, let blit = commandBuffer.makeBlitCommandEncoder() {
            blit.label = "Notator.PDFGenerateMipmaps"
            for tex in mipmapPendingTexturesScratch {
                blit.generateMipmaps(for: tex)
            }
            blit.endEncoding()
        }

        // Tile passes are finished. Reuse their max-blend target for the live marker.
        let markerRect = activeIsHL ? accumulateLiveMarker(
            state: state, page: activePage, pageOrigin: activePageOrigin,
            visibleRect: visibleDocRect, commandBuffer: commandBuffer, arena: &arena
        ) : nil

        metrics.tileRasterCpuUs = (CACurrentMediaTime() - tileStart) * 1_000_000.0
        metrics.dirtyTileCount = dirtyCount
        metrics.hasRemainingDirtyTiles = hasRemainingDirtyTiles

        offscreenCommandBufferToCommitOnAbort = commandBuffer
        guard let target = acquireTarget(&metrics) else { return metrics }
        let targetTexture = target.texture
        let drawable = target.drawable
        let encodeStart = target.encodeStart

        // 3. Main drawable composite pass
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = targetTexture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(
            red: Double(state.deskColor.x),
            green: Double(state.deskColor.y),
            blue: Double(state.deskColor.z),
            alpha: 1.0
        )

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else {
            return metrics
        }
        encoder.label = "Notator.CompositePass"

        let vw = Float(state.viewSize.width)
        let vh = Float(state.viewSize.height)
        let scale = state.contentScale

        // Layer 0.5: Tactile paper sheet soft ambient shadow + crisp 1px edge hairline for every visible page
        if !visiblePageTilesScratch.isEmpty {
            encoder.setRenderPipelineState(shaders.paperShadowPipeline)
            let shadowCol = state.isDarkAppearance
                ? SIMD4<Float>(0.0, 0.0, 0.0, 0.42)
                : SIMD4<Float>(0.11, 0.10, 0.08, 0.10)
            let borderCol = state.isDarkAppearance
                ? SIMD4<Float>(0x3D / 255.0, 0x3C / 255.0, 0x38 / 255.0, 0.90)
                : SIMD4<Float>(0xD6 / 255.0, 0xD3 / 255.0, 0xC7 / 255.0, 0.95)
            let shadowRad: Float = state.isDarkAppearance ? 22.0 : 18.0
            for entry in visiblePageTilesScratch {
                let docFrame = entry.layout.docFrame
                let pageTL = state.camera.pageToScreen(docFrame.origin)
                let pageBR = state.camera.pageToScreen(CGPoint(x: docFrame.maxX, y: docFrame.maxY))
                var shadowU = PaperShadowUniforms(
                    viewportSize: SIMD2<Float>(vw, vh),
                    pageOriginScreen: SIMD2<Float>(Float(pageTL.x), Float(pageTL.y)),
                    pageSizeScreen: SIMD2<Float>(Float(pageBR.x - pageTL.x), Float(pageBR.y - pageTL.y)),
                    shadowColor: shadowCol,
                    borderColor: borderCol,
                    shadowRadius: shadowRad,
                    shadowOffsetY: 4.0,
                    cornerRadius: 0.0,
                    borderWidth: 1.0
                )
                encoder.setVertexBytes(&shadowU, length: MemoryLayout<PaperShadowUniforms>.stride, index: 0)
                encoder.setFragmentBytes(&shadowU, length: MemoryLayout<PaperShadowUniforms>.stride, index: 0)
                shadowU.forEachShadowBand(width: targetTexture.width, height: targetTexture.height) { band in
                    encoder.setScissorRect(band)
                    encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                }
            }
        }

        let viewProj = Self.makeViewportProjection(
            camera: state.camera,
            viewSize: state.viewSize,
            pageOrigin: activePageOrigin
        )
        let zoomF = Float(state.camera.zoom)

        // Layer 1: Blit PDF backgrounds & cached ink/paper tiles clipped cleanly to each page's scissor rect.
        func blitQuad(texture: MTLTexture, docRect: CGRect) {
            let screenTL = state.camera.pageToScreen(docRect.origin)
            let screenW = docRect.width * state.camera.zoom
            let screenH = docRect.height * state.camera.zoom
            let clipX = (Float(screenTL.x) / vw) * 2.0 - 1.0
            let clipY = 1.0 - (Float(screenTL.y) / vh) * 2.0
            let clipW = (Float(screenW) / vw) * 2.0
            let clipH = (Float(screenH) / vh) * 2.0
            var blitU = TileBlitUniforms(
                clipOrigin: SIMD2<Float>(clipX, clipY),
                clipSize: SIMD2<Float>(clipW, clipH),
                alpha: 1.0
            )
            encoder.setVertexBytes(&blitU, length: MemoryLayout<TileBlitUniforms>.stride, index: 0)
            encoder.setFragmentBytes(&blitU, length: MemoryLayout<TileBlitUniforms>.stride, index: 0)
            encoder.setFragmentTexture(texture, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        func compositeMarker() {
            guard let markerRect else { return }
            let dark = activePage.paperSurface.isDark
            encoder.setRenderPipelineState(dark ? shaders.screenHighlighterPipeline : shaders.pdfHighlighterBlitPipeline)
            encoder.setFragmentSamplerState(shaders.tileSampler, index: 0)
            blitQuad(texture: highlighterAccumTexture, docRect: markerRect.offsetBy(
                dx: activePageOrigin.x, dy: activePageOrigin.y
            ))
        }
        for entry in visiblePageTilesScratch {
            let docFrame = entry.layout.docFrame
            let pageTL = state.camera.pageToScreen(docFrame.origin)
            let pageBR = state.camera.pageToScreen(CGPoint(x: docFrame.maxX, y: docFrame.maxY))
            let sx = max(0, Int(floor(pageTL.x * scale)))
            let sy = max(0, Int(floor(pageTL.y * scale)))
            let ex = min(targetTexture.width, Int(ceil(pageBR.x * scale)))
            let ey = min(targetTexture.height, Int(ceil(pageBR.y * scale)))

            guard ex > sx && ey > sy else { continue }
            encoder.setScissorRect(MTLScissorRect(x: sx, y: sy, width: ex - sx, height: ey - sy))

            if entry.layers != .flattenedPaper {
                // 1a. PDF background (Tier 1 mipmapped base page or instant white placeholder + Tier 2 Retina detail)
                let page = entry.layout.page
                let styledPDF = entry.layers == .pdf && !page.isOriginalPDF
                encoder.setRenderPipelineState(styledPDF ? shaders.pdfPaperPipeline : shaders.tileBlitPipeline)
                func blitPDF(texture: MTLTexture, docRect: CGRect) {
                    if styledPDF {
                        // Sample the same page-space pattern across base, detail and extra margin.
                        var paper = PaperUniforms(
                            page: page, rect: docRect.offsetBy(dx: -docFrame.minX, dy: -docFrame.minY),
                            pixelsPerPoint: Float(state.camera.zoom * scale)
                        )
                        encoder.setFragmentBytes(&paper, length: MemoryLayout<PaperUniforms>.stride, index: 1)
                    }
                    blitQuad(texture: texture, docRect: docRect)
                }
                if let base = entry.pdfBase {
                    metrics.drewPDFBase = true
                    encoder.setFragmentSamplerState(shaders.pdfTileSampler, index: 0)
                    // A margin extends the sheet, never the PDF's coordinate system.
                    var sourceFrame = docFrame
                    if entry.layout.page.rightMarginPoints > 0 {
                        sourceFrame.size.width = CGFloat(entry.layout.page.widthPoints)
                        let margin = CGRect(
                            x: sourceFrame.maxX, y: docFrame.minY,
                            width: docFrame.maxX - sourceFrame.maxX, height: docFrame.height
                        )
                        blitPDF(texture: whitePlaceholderTexture, docRect: margin)
                    }
                    blitPDF(texture: base.texture, docRect: sourceFrame)
                } else if entry.layers == .pdf {
                    encoder.setFragmentSamplerState(shaders.tileSampler, index: 0)
                    blitPDF(texture: whitePlaceholderTexture, docRect: docFrame)
                }
                if let detail = entry.pdfDetail {
                    encoder.setFragmentSamplerState(shaders.tileSampler, index: 0)
                    let detailDocRect = CGRect(
                        x: docFrame.minX + detail.pageRect.minX,
                        y: docFrame.minY + detail.pageRect.minY,
                        width: detail.pageRect.width,
                        height: detail.pageRect.height
                    )
                    blitPDF(texture: detail.texture, docRect: detailDocRect)
                }

                // Paper tiles include committed highlights. Transparent PDF highlights multiply over the PDF.
                if entry.underlayCount > 0 {
                    let marker = page.paperSurface.isDark ? shaders.screenHighlighterPipeline : shaders.pdfHighlighterBlitPipeline
                    encoder.setRenderPipelineState(entry.layers == .layeredPaper ? shaders.tileBlitPipeline : marker)
                    encoder.setFragmentSamplerState(shaders.tileSampler, index: 0)
                    let hlEnd = entry.underlayStart + entry.underlayCount
                    for i in entry.underlayStart..<hlEnd {
                        let tile = visibleUnderlayTilesScratch[i]
                        let tileDocRect = CGRect(
                            x: docFrame.minX + tile.textureRect.minX,
                            y: docFrame.minY + tile.textureRect.minY,
                            width: tile.textureRect.width,
                            height: tile.textureRect.height
                        )
                        blitQuad(texture: tile.texture, docRect: tileDocRect)
                    }
                }

                if activeIsHL && entry.layout.page.id == activePage.id {
                    compositeMarker()
                }

                // 1c. Committed PDF ink (transparent premultiplied pen & pencil tiles)
                if entry.tileCount > 0 {
                    encoder.setRenderPipelineState(shaders.premulBlitPipeline)
                    encoder.setFragmentSamplerState(shaders.tileSampler, index: 0)
                    let tileEnd = entry.tileStart + entry.tileCount
                    for i in entry.tileStart..<tileEnd {
                        let tile = visibleTilesScratch[i]
                        let tileDocRect = CGRect(
                            x: docFrame.minX + tile.textureRect.minX,
                            y: docFrame.minY + tile.textureRect.minY,
                            width: tile.textureRect.width,
                            height: tile.textureRect.height
                        )
                        blitQuad(texture: tile.texture, docRect: tileDocRect)
                    }
                }
            } else {
                encoder.setRenderPipelineState(shaders.tileBlitPipeline)
                encoder.setFragmentSamplerState(shaders.tileSampler, index: 0)
                let tileEnd = entry.tileStart + entry.tileCount
                for i in entry.tileStart..<tileEnd {
                    let tile = visibleTilesScratch[i]
                    let tileDocRect = CGRect(
                        x: docFrame.minX + tile.pageRect.minX,
                        y: docFrame.minY + tile.pageRect.minY,
                        width: tile.pageRect.width,
                        height: tile.pageRect.height
                    )
                    blitQuad(texture: tile.texture, docRect: tileDocRect)
                }
            }

            if let reveal = state.paperReveal, !revealBounds.isNull, reveal.pages.contains(entry.layout.page.id) {
                let origin = state.camera.pageToScreen(revealBounds.origin)
                var sheet = SIMD4<Float>(Float(origin.x), Float(origin.y),
                                         Float(revealBounds.width) * zoomF, Float(revealBounds.height) * zoomF)
                var timing = SIMD4<Float>(reveal.progress(at: state.currentTime), reveal.reduceMotion ? 1 : 0,
                                          reveal.destination.isDark ? 0 : 1, Float(scale))
                encoder.setRenderPipelineState(shaders.paperRevealPipeline)
                encoder.setFragmentBytes(&timing, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
                encoder.setFragmentBytes(&sheet, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
                encoder.setFragmentTexture(reveal.previous, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
        }

        // Reset scissor to full viewport for live overlays
        encoder.setScissorRect(MTLScissorRect(x: 0, y: 0, width: targetTexture.width, height: targetTexture.height))

        // Dissolving Scribble-to-Erase strokes (140ms ease-out after lift)
        for group in state.dissolvingVertices where !group.vertices.isEmpty {
            let p = group.progress(at: state.currentTime)
            let eased = 1.0 - (1.0 - p) * (1.0 - p)
            let opacity = max(0, 1.0 - eased)
            group.vertices.withUnsafeBufferPointer { buf in
                encodeVertices(
                    buf,
                    pipeline: shaders.inkPipeline,
                    encoder: encoder,
                    viewProj: viewProj,
                    page: activePage,
                    zoom: zoomF,
                    opacityScale: opacity,
                    overrideColor: SIMD4<Float>(
                        NotatorTokens.scribbleWashRGBA.x,
                        NotatorTokens.scribbleWashRGBA.y,
                        NotatorTokens.scribbleWashRGBA.z,
                        0.55 * opacity
                    ),
                    arena: &arena
                )
            }
        }

        let highlightBehindCachedInk = activeIsHL && (layerActivePaper ||
            (activePage.hasPDFBackground && !pdfTextureCache.isBaseUnavailable(for: activePage)))
        if !activeIsHL {
            encodeLiveStroke(
                state: state, pipeline: shaders.inkPipeline,
                encoder: encoder, viewProj: viewProj, page: activePage, zoom: zoomF,
                arena: &arena
            )
        } else if !highlightBehindCachedInk, let markerRect {
            compositeMarker()
            // Flattened tiles already include ink. Restore the part covered by the live marker.
            let restoreStart = renderStart.map { _ in CACurrentMediaTime() }
            let bytesBeforeRestore = arena.totalBytesWritten
            state.bridge.withPageRectVertices(
                pageId: activePage.id, rect: NotatorRect.from(markerRect.insetBy(dx: -8, dy: -8)),
                pass: NOTATOR_PASS_INK
            ) { vertices in
                encodeVertices(
                    vertices, pipeline: shaders.inkPipeline, encoder: encoder,
                    viewProj: viewProj, page: activePage, zoom: zoomF,
                    opacityScale: 1.0, overrideColor: .zero, arena: &arena
                )
            }
            if let restoreStart {
                metrics.restoreInkMs = (CACurrentMediaTime() - restoreStart) * 1000
                metrics.restoredInkUploadBytes = arena.totalBytesWritten - bytesBeforeRestore
            }
        }

        // Layer 3B: Scribble-to-Erase live terracotta highlight wash (#D97757 @ 35%)
        state.bridge.withScribbleHighlightVertices { scribbleBuf in
            guard !scribbleBuf.isEmpty else { return }
            encodeVertices(
                scribbleBuf,
                pipeline: shaders.inkPipeline,
                encoder: encoder,
                viewProj: viewProj,
                page: activePage,
                zoom: zoomF,
                opacityScale: 1.0,
                overrideColor: NotatorTokens.scribbleWashRGBA,
                arena: &arena
            )
        }

        // Layer 3C: Stroke Eraser hover target highlight
        var hasEraseTarget = false
        if state.hoverState.isVisible, !state.hoverState.isEraserContact,
           state.toolSettings.activeTool == .eraser, state.toolSettings.eraserMode == .stroke,
           state.page.id == activePage.id {
            let point = state.camera.screenToPage(state.hoverState.viewPosition)
            if activeLayout.docFrame.contains(point) {
                state.bridge.withHoverHitVertices(
                    x: Float(point.x - activePageOrigin.x),
                    y: Float(point.y - activePageOrigin.y),
                    radiusPt: state.toolSettings.eraserRadiusPoints
                ) { hitBuf in
                    guard !hitBuf.isEmpty else { return }
                    hasEraseTarget = true
                    encodeVertices(
                        hitBuf,
                        pipeline: shaders.inkPipeline,
                        encoder: encoder,
                        viewProj: viewProj,
                        page: activePage,
                        zoom: zoomF,
                        opacityScale: 1.0,
                        overrideColor: SIMD4<Float>(0xD9 / 255.0, 0x77 / 255.0, 0x57 / 255.0, 0.30),
                        arena: &arena
                    )
                }
            }
        }

        // Layer 3D: Lasso outline / selected bounds marquee + scale/rotate handles
        if !state.isPaperCapture {
            encodeLassoOverlay(
                encoder: encoder,
                viewProj: viewProj,
                camera: state.camera,
                pageOrigin: activePageOrigin,
                viewSize: state.viewSize,
                isDarkAppearance: state.isDarkAppearance,
                bridge: state.bridge,
                time: state.currentTime,
                arena: &arena
            )
        }

        // Layer 3E: 120Hz Translucent Architectural Straightedge / Ruler
        if state.straightedge.isVisible {
            encodeStraightedge(encoder: encoder, state: state)
        }

        // Layer 3F: 120Hz Apple Pencil Hover Cursor / Tilted Nib Ellipse / Dashed Eraser Ring
        if state.hoverState.isVisible {
            encodeHoverCursor(encoder: encoder, state: state, activePage: activePage, hasEraseTarget: hasEraseTarget)
        }

        encoder.endEncoding()
        let sem = inFlightSemaphore
        let frameId = state.benchmarkFrameId
        let gpuCallback = frameId >= 0 ? onFrameGPUCompleted : nil
        let pencilCallback = frameId >= 0 ? onPencilGPUCompleted : nil
        commandBuffer.addCompletedHandler { cb in
            sem.signal()
            if let pencilCallback, cb.status == .completed {
                pencilCallback(frameId, cb.gpuStartTime, cb.gpuEndTime)
            }
            if let gpuCallback {
                let start = cb.gpuStartTime
                let end = cb.gpuEndTime
                if cb.status == .error {
                    gpuCallback(frameId, -2)
                } else if end >= start && start > 0 {
                    gpuCallback(frameId, (end - start) * 1000.0)
                } else {
                    gpuCallback(frameId, -3) // Completed without GPU timestamps.
                }
            }
        }
        if let drawable, frameId >= 0, let presentedCallback = onFramePresented {
            #if !targetEnvironment(simulator)
            drawable.addPresentedHandler { presented in
                // Forward presentedTime unconditionally (including 0 when a frame is skipped)
                // so diagnostics count skipped presentations accurately instead of hiding them.
                presentedCallback(frameId, presented.presentedTime)
            }
            #else
            // Simulator does not provide hardware scanout presentedTime.
            presentedCallback(frameId, 0.0)
            #endif
        }

        committed = true
        metrics.submitted = true
        if let drawable {
            // Present immediately on the very next VSync instead of queueing drawables behind
            // `afterMinimumDuration`, eliminating the 3-frame CAMetalLayer FIFO stall.
            commandBuffer.present(drawable)
        }
        // Timestamp the commit boundary before the GPU can start, not after renderer cleanup.
        if pencilCallback != nil { metrics.submittedAt = CACurrentMediaTime() }
        commandBuffer.commit()
        if waitUntilCompleted {
            commandBuffer.waitUntilCompleted()
        }
        if let renderStart {
            metrics.renderWallMs = (CACurrentMediaTime() - renderStart) * 1000
            metrics.vertexUploadBytes = arena.totalBytesWritten
        }
        metrics.encodeSubmitUs = (CACurrentMediaTime() - encodeStart) * 1_000_000.0
        return metrics
    }

    private func accumulateLiveMarker(
        state: FrameState, page: PageSummary, pageOrigin: CGPoint, visibleRect: CGRect,
        commandBuffer: MTLCommandBuffer, arena: inout FrameVertexArena
    ) -> CGRect? {
        var low = SIMD2<Float>(repeating: .infinity)
        var high = -low
        func include(_ vertices: UnsafeBufferPointer<NotatorInkVertex>) {
            for vertex in vertices {
                let p = SIMD2(vertex.x, vertex.y)
                low = simd_min(low, p)
                high = simd_max(high, p)
            }
        }
        state.bridge.withActiveVertices(include)
        state.bridge.withPredictedVertices(include)
        guard low.x <= high.x, low.y <= high.y else { return nil }

        // Crop to the visible swath so a short stroke at high zoom gets the full texture.
        let bounds = NotatorRect(min_x: low.x, min_y: low.y, max_x: high.x, max_y: high.y).cgRect
        let rect = bounds.insetBy(dx: -1, dy: -1)
            .intersection(visibleRect.offsetBy(dx: -pageOrigin.x, dy: -pageOrigin.y))
            .intersection(CGRect(x: 0, y: 0, width: CGFloat(page.canvasWidthPoints), height: CGFloat(page.heightPoints)))
        guard !rect.isEmpty else { return nil }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = highlighterAccumTexture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        encoder.label = "Notator.LiveMarker"
        encodeLiveStroke(
            state: state, pipeline: shaders.highlighterAccumPipeline, encoder: encoder,
            viewProj: Self.makeTileProjection(tileRect: rect), page: page, zoom: Float(state.camera.zoom),
            arena: &arena
        )
        encoder.endEncoding()
        return rect
    }

    private func encodeLiveStroke(
        state: FrameState,
        pipeline: MTLRenderPipelineState,
        encoder: MTLRenderCommandEncoder,
        viewProj: simd_float4x4,
        page: PageSummary,
        zoom: Float,
        arena: inout FrameVertexArena
    ) {
        state.bridge.withActiveVertices { vertices in
            encodeVertices(
                vertices, pipeline: pipeline, encoder: encoder, viewProj: viewProj,
                page: page, zoom: zoom, opacityScale: 1.0, overrideColor: .zero, arena: &arena,
                livePen: pipeline === shaders.inkPipeline ? state.bridge : nil
            )
        }
        state.bridge.withPredictedVertices { vertices in
            encodeVertices(
                vertices, pipeline: pipeline, encoder: encoder, viewProj: viewProj,
                page: page, zoom: zoom, opacityScale: 1.0, overrideColor: .zero, arena: &arena
            )
        }
    }

    // MARK: - Fast Single-Stroke Incremental Tile Stamp (Zero Full-Tile Re-Rasterization)

    private func stampStrokeOnTile(
        _ tile: CachedTile,
        vertices: UnsafeBufferPointer<NotatorInkVertex>,
        commandBuffer: MTLCommandBuffer,
        page: PageSummary,
        arena: inout FrameVertexArena
    ) {
        let pixelsPerPoint = Float(tile.texture.width) / Float(tile.textureRect.width)
        let tileProj = Self.makeTileProjection(tileRect: tile.textureRect)

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = tile.texture
        rpd.colorAttachments[0].loadAction = .load
        rpd.colorAttachments[0].storeAction = .store

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else { return }
        encoder.label = "Notator.TileFastStamp.\(tile.key.tileX)_\(tile.key.tileY)"
        encodeVertices(
            vertices,
            pipeline: shaders.inkPipeline,
            encoder: encoder,
            viewProj: tileProj,
            page: page,
            zoom: pixelsPerPoint,
            opacityScale: 1.0,
            overrideColor: .zero,
            arena: &arena
        )
        encoder.endEncoding()
        tile.hasRenderedContent = true
    }

    // MARK: - Tile Rasterization (Paper + Non-Compounding Behind-Ink Highlighters + Ink)

    /// Bound the annotation geometry conservatively on the original tile's texel grid.
    private func annotationPixelBounds(_ vertices: UnsafeBufferPointer<NotatorInkVertex>, in cell: CGRect) -> CGRect? {
        guard vertices.count >= 3 else { return nil }
        var lo = SIMD2<Float>(repeating: .infinity)
        var hi = SIMD2<Float>(repeating: -.infinity)
        for vertex in vertices {
            let point = SIMD2(vertex.x, vertex.y)
            lo = simd_min(lo, point)
            hi = simd_max(hi, point)
        }
        let covered = CGRect(x: CGFloat(lo.x), y: CGFloat(lo.y),
                             width: CGFloat(hi.x - lo.x), height: CGFloat(hi.y - lo.y)).intersection(cell)
        guard !covered.isNull else { return nil }
        let density = CGFloat(TileCache.tilePixelSize) / cell.width
        let local = covered.offsetBy(dx: -cell.minX, dy: -cell.minY)
        // Preserve the original sample grid and a transparent texel for bilinear filtering.
        let pixels = local.applying(CGAffineTransform(scaleX: density, y: density))
            .insetBy(dx: -1, dy: -1).integral
        return pixels.intersection(CGRect(x: 0, y: 0, width: TileCache.tilePixelSize, height: TileCache.tilePixelSize))
    }

    /// Rasterizes transparent premultiplied max-blended highlighters for an annotated PDF tile.
    private func rasterizePDFHighlighterTile(
        _ tile: CachedTile,
        vertices: UnsafeBufferPointer<NotatorInkVertex>,
        commandBuffer: MTLCommandBuffer,
        page: PageSummary,
        arena: inout FrameVertexArena
    ) {
        let pixelsPerPoint = Float(tile.texture.width) / Float(tile.textureRect.width)
        let tileProj = Self.makeTileProjection(tileRect: tile.textureRect)

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = tile.texture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else { return }
        encoder.label = "Notator.PDFHighlighterTile.\(tile.key.tileX)_\(tile.key.tileY)"
        encodeVertices(
            vertices,
            pipeline: shaders.highlighterAccumPipeline,
            encoder: encoder,
            viewProj: tileProj,
            page: page,
            zoom: pixelsPerPoint,
            opacityScale: 1.0,
            overrideColor: .zero,
            arena: &arena
        )
        encoder.endEncoding()
    }

    /// Rasterizes transparent premultiplied pen & pencil strokes for an annotated PDF tile
    /// (completely independent of PDF background resolution — zero PDF re-rasterization on ink edits).
    private func rasterizePDFInkTile(
        _ tile: CachedTile,
        vertices: UnsafeBufferPointer<NotatorInkVertex>,
        commandBuffer: MTLCommandBuffer,
        page: PageSummary,
        arena: inout FrameVertexArena
    ) {
        let pixelsPerPoint = Float(tile.texture.width) / Float(tile.textureRect.width)
        let tileProj = Self.makeTileProjection(tileRect: tile.textureRect)

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = tile.texture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else { return }
        encoder.label = "Notator.PDFInkTile.\(tile.key.tileX)_\(tile.key.tileY)"
        encodeVertices(
            vertices,
            pipeline: shaders.inkPipeline,
            encoder: encoder,
            viewProj: tileProj,
            page: page,
            zoom: pixelsPerPoint,
            opacityScale: 1.0,
            overrideColor: .zero,
            arena: &arena
        )
        encoder.endEncoding()
    }

    private func updateTileBudget() {
        let total = TileCache.pdfModeMemoryBytes + PDFTextureCache.maxBaseMemoryBytes + PDFTextureCache.maxDetailMemoryBytes
        tileCache.setMemoryBudget(min(TileCache.maxMemoryBytes, total - pdfTextureCache.currentMemoryBytes))
    }

    /// Rasterizes a procedural paper page tile (paper template -> non-compounding highlighters -> pen/pencil).
    private func rasterizePaperTile(
        _ tile: CachedTile,
        commandBuffer: MTLCommandBuffer,
        page: PageSummary,
        bridge: NotatorBridge,
        arena: inout FrameVertexArena
    ) {
        let pixelsPerPoint = Float(TileCache.tilePixelSize) / Float(max(tile.pageRect.width, 1.0))
        let tileProj = Self.makeTileProjection(tileRect: tile.pageRect)
        let queryRect = NotatorRect.from(tile.pageRect.insetBy(dx: -4, dy: -4))

        // 1. Accumulate highlighters into cleared 512x512 scratch texture with premultiplied max-blend
        //    so overlapping highlighter strokes never self-darken before compositing onto paper.
        var hasHighlighters = false
        bridge.withPageRectVertices(pageId: page.id, rect: queryRect, pass: NOTATOR_PASS_HIGHLIGHTER) { hlBuf in
            guard hlBuf.count >= 3 else { return }
            let hlRpd = MTLRenderPassDescriptor()
            hlRpd.colorAttachments[0].texture = highlighterAccumTexture
            hlRpd.colorAttachments[0].loadAction = .clear
            hlRpd.colorAttachments[0].storeAction = .store
            hlRpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

            guard let hlEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: hlRpd) else { return }
            hlEncoder.label = "Notator.TileHighlighterAccum.\(tile.key.tileX)_\(tile.key.tileY)"
            encodeVertices(
                hlBuf,
                pipeline: shaders.highlighterAccumPipeline,
                encoder: hlEncoder,
                viewProj: tileProj,
                page: page,
                zoom: pixelsPerPoint,
                opacityScale: 1.0,
                overrideColor: .zero,
                arena: &arena
            )
            hlEncoder.endEncoding()
            hasHighlighters = true
        }

        // 2. Main tile render pass: Procedural Paper -> Accumulated Highlighter -> Pen & Pencil
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = tile.texture
        rpd.colorAttachments[0].loadAction = .dontCare
        rpd.colorAttachments[0].storeAction = .store

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else { return }
        encoder.label = "Notator.TileRaster.\(tile.key.tileX)_\(tile.key.tileY)"

        encoder.setRenderPipelineState(shaders.paperPipeline)
        var paperU = PaperUniforms(page: page, rect: tile.pageRect, pixelsPerPoint: pixelsPerPoint)
        encoder.setFragmentBytes(&paperU, length: MemoryLayout<PaperUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)

        // Composite accumulated highlighters ONCE onto procedural paper:
        // optical multiply on light paper keeps ink/rules crisp and matches live preview identically.
        if hasHighlighters {
            encoder.setRenderPipelineState(
                page.paperSurface.isDark ? shaders.screenHighlighterPipeline : shaders.pdfHighlighterBlitPipeline
            )
            encoder.setFragmentSamplerState(shaders.tileSampler, index: 0)
            var blitU = TileBlitUniforms(
                clipOrigin: SIMD2<Float>(-1.0, 1.0),
                clipSize: SIMD2<Float>(2.0, 2.0),
                alpha: 1.0
            )
            encoder.setVertexBytes(&blitU, length: MemoryLayout<TileBlitUniforms>.stride, index: 0)
            encoder.setFragmentBytes(&blitU, length: MemoryLayout<TileBlitUniforms>.stride, index: 0)
            encoder.setFragmentTexture(highlighterAccumTexture, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }

        if tile.key.pass == 2 {
            bridge.withPageRectVertices(pageId: page.id, rect: queryRect, pass: NOTATOR_PASS_INK) { inkBuf in
                guard !inkBuf.isEmpty else { return }
                encodeVertices(
                    inkBuf,
                    pipeline: shaders.inkPipeline,
                    encoder: encoder,
                    viewProj: tileProj,
                    page: page,
                    zoom: pixelsPerPoint,
                    opacityScale: 1.0,
                    overrideColor: .zero,
                    arena: &arena
                )
            }
        }

        encoder.endEncoding()
    }

    private func encodeVertices(
        _ buffer: UnsafeBufferPointer<NotatorInkVertex>,
        pipeline: MTLRenderPipelineState,
        encoder: MTLRenderCommandEncoder,
        viewProj: simd_float4x4,
        page: PageSummary,
        zoom: Float,
        opacityScale: Float,
        overrideColor: SIMD4<Float>,
        arena: inout FrameVertexArena,
        livePen: NotatorBridge? = nil
    ) {
        guard let base = buffer.baseAddress, buffer.count >= 3 else { return }
        let byteCount = buffer.count * MemoryLayout<NotatorInkVertex>.stride
        guard let (vb, offset) = arena.write(bytes: base, count: byteCount, device: device, livePen: livePen) else { return }

        encoder.setRenderPipelineState(pipeline)

        var uniforms = InkPassUniforms(
            viewProj: viewProj,
            paperSize: SIMD2<Float>(page.canvasWidthPoints, page.heightPoints),
            zoomScale: zoom,
            opacityScale: opacityScale,
            overrideColor: overrideColor,
            paperIsDark: page.paperSurface.isDark ? 1 : 0
        )
        encoder.setVertexBuffer(vb, offset: offset, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<InkPassUniforms>.stride, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<InkPassUniforms>.stride, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: buffer.count)
    }

    private func encodeLassoHandle(
        encoder: MTLRenderCommandEncoder,
        viewport: SIMD2<Float>,
        center: CGPoint,
        radius: Float,
        isRotationKnob: Bool,
        fill: SIMD4<Float>,
        ring: SIMD4<Float>
    ) {
        var uniforms = LassoHandleUniforms(
            viewportSize: viewport,
            centerScreen: SIMD2<Float>(Float(center.x), Float(center.y)),
            radiusScreen: radius,
            isRotationKnob: isRotationKnob ? 1 : 0,
            fillColor: fill,
            ringColor: ring
        )
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<LassoHandleUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<LassoHandleUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    private func appendSubdividedEdge(from a: SIMD2<Float>, to b: SIMD2<Float>, step: Float) {
        let dist = simd_length(b - a)
        let segs = max(1, Int(ceil(dist / max(step, 2.0))))
        for i in 0..<segs {
            let t = Float(i) / Float(segs)
            lassoPointsScratch.append(simd_mix(a, b, SIMD2<Float>(repeating: t)))
        }
    }

    private func encodeLassoOverlay(
        encoder: MTLRenderCommandEncoder,
        viewProj: simd_float4x4,
        camera: CanvasCamera,
        pageOrigin: CGPoint,
        viewSize: CGSize,
        isDarkAppearance: Bool,
        bridge: NotatorBridge,
        time: CFTimeInterval,
        arena: inout FrameVertexArena
    ) {
        let selectedCount = bridge.lassoSelectedCount()
        let terracotta = SIMD4<Float>(0xD9 / 255.0, 0x77 / 255.0, 0x57 / 255.0, 0.94)

        if selectedCount > 0 {
            let bounds = bridge.lassoSelectedBounds()
            guard !bounds.isEmpty else { return }
            let boxPage = bounds.cgRect.insetBy(dx: -8, dy: -8)

            // Subdivide perimeter in screen-proportional page steps so marching-ants dashes look crisp at any zoom.
            let stepPage = Float(6.0 / max(camera.zoom, 0.25))
            let pTL = SIMD2<Float>(Float(boxPage.minX), Float(boxPage.minY))
            let pTR = SIMD2<Float>(Float(boxPage.maxX), Float(boxPage.minY))
            let pBR = SIMD2<Float>(Float(boxPage.maxX), Float(boxPage.maxY))
            let pBL = SIMD2<Float>(Float(boxPage.minX), Float(boxPage.maxY))

            lassoPointsScratch.removeAll(keepingCapacity: true)
            appendSubdividedEdge(from: pTL, to: pTR, step: stepPage)
            appendSubdividedEdge(from: pTR, to: pBR, step: stepPage)
            appendSubdividedEdge(from: pBR, to: pBL, step: stepPage)
            appendSubdividedEdge(from: pBL, to: pTL, step: stepPage)
            lassoPointsScratch.append(pTL)

            let boxByteCount = lassoPointsScratch.count * MemoryLayout<SIMD2<Float>>.stride
            var boxSlice: (MTLBuffer, Int)?
            lassoPointsScratch.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    boxSlice = arena.write(bytes: base, count: boxByteCount, device: device)
                }
            }
            if let (pb, offset) = boxSlice {
                encoder.setRenderPipelineState(shaders.lassoLinePipeline)
                var uniforms = LassoUniforms(
                    viewProj: viewProj,
                    color: terracotta,
                    phase: Float(time * 6.0),
                    dashFreq: 1.55
                )
                encoder.setVertexBuffer(pb, offset: offset, index: 0)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<LassoUniforms>.stride, index: 1)
                encoder.setFragmentBytes(&uniforms, length: MemoryLayout<LassoUniforms>.stride, index: 1)
                encoder.drawPrimitives(type: .lineStrip, vertexStart: 0, vertexCount: lassoPointsScratch.count)
            }

            // Solid 22pt vertical stem from top-center of box to rotation knob
            let stemHeightPage = Float(22.0 / max(camera.zoom, 0.1))
            let midX = Float(boxPage.midX)
            let topY = Float(boxPage.minY)
            var stemPts = (
                SIMD2<Float>(midX, topY),
                SIMD2<Float>(midX, topY - stemHeightPage)
            )
            let stemSlice = withUnsafeBytes(of: &stemPts) { raw -> (MTLBuffer, Int)? in
                guard let base = raw.baseAddress else { return nil }
                return arena.write(bytes: base, count: raw.count, device: device)
            }
            if let (sb, sOffset) = stemSlice {
                encoder.setRenderPipelineState(shaders.lassoLinePipeline)
                var stemU = LassoUniforms(
                    viewProj: viewProj,
                    color: terracotta,
                    phase: 0,
                    dashFreq: 0
                )
                encoder.setVertexBuffer(sb, offset: sOffset, index: 0)
                encoder.setVertexBytes(&stemU, length: MemoryLayout<LassoUniforms>.stride, index: 1)
                encoder.setFragmentBytes(&stemU, length: MemoryLayout<LassoUniforms>.stride, index: 1)
                encoder.drawPrimitives(type: .lineStrip, vertexStart: 0, vertexCount: 2)
            }

            // 4 circular corner scale handles (6pt radius) + 1 top-center rotation handle
            let vp = SIMD2<Float>(Float(viewSize.width), Float(viewSize.height))
            let handleFill = isDarkAppearance
                ? SIMD4<Float>(0x2B / 255.0, 0x2A / 255.0, 0x27 / 255.0, 1.0)
                : SIMD4<Float>(1.0, 1.0, 1.0, 1.0)

            let tlScreen = camera.pageToScreen(CGPoint(x: boxPage.minX + pageOrigin.x, y: boxPage.minY + pageOrigin.y))
            let trScreen = camera.pageToScreen(CGPoint(x: boxPage.maxX + pageOrigin.x, y: boxPage.minY + pageOrigin.y))
            let brScreen = camera.pageToScreen(CGPoint(x: boxPage.maxX + pageOrigin.x, y: boxPage.maxY + pageOrigin.y))
            let blScreen = camera.pageToScreen(CGPoint(x: boxPage.minX + pageOrigin.x, y: boxPage.maxY + pageOrigin.y))
            let rotScreen = CGPoint(x: (tlScreen.x + trScreen.x) * 0.5, y: tlScreen.y - 22.0)

            encoder.setRenderPipelineState(shaders.lassoHandlePipeline)
            encodeLassoHandle(encoder: encoder, viewport: vp, center: tlScreen, radius: 6.0, isRotationKnob: false, fill: handleFill, ring: terracotta)
            encodeLassoHandle(encoder: encoder, viewport: vp, center: trScreen, radius: 6.0, isRotationKnob: false, fill: handleFill, ring: terracotta)
            encodeLassoHandle(encoder: encoder, viewport: vp, center: brScreen, radius: 6.0, isRotationKnob: false, fill: handleFill, ring: terracotta)
            encodeLassoHandle(encoder: encoder, viewport: vp, center: blScreen, radius: 6.0, isRotationKnob: false, fill: handleFill, ring: terracotta)
            encodeLassoHandle(encoder: encoder, viewport: vp, center: rotScreen, radius: 6.5, isRotationKnob: true, fill: handleFill, ring: terracotta)
            return
        }

        // Freehand live lasso loop while drawing selection
        lassoPointsScratch.removeAll(keepingCapacity: true)
        bridge.withLassoOutlinePoints { buf in
            for pt in buf {
                lassoPointsScratch.append(SIMD2<Float>(pt.x, pt.y))
            }
        }
        guard lassoPointsScratch.count >= 2 else { return }
        let byteCount = lassoPointsScratch.count * MemoryLayout<SIMD2<Float>>.stride
        var slice: (MTLBuffer, Int)?
        lassoPointsScratch.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                slice = arena.write(bytes: base, count: byteCount, device: device)
            }
        }
        guard let (pb, offset) = slice else { return }

        encoder.setRenderPipelineState(shaders.lassoLinePipeline)
        var uniforms = LassoUniforms(
            viewProj: viewProj,
            color: SIMD4<Float>(0xD9 / 255.0, 0x77 / 255.0, 0x57 / 255.0, 0.90),
            phase: Float(time * 8.0),
            dashFreq: 0.9
        )
        encoder.setVertexBuffer(pb, offset: offset, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<LassoUniforms>.stride, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<LassoUniforms>.stride, index: 1)
        encoder.drawPrimitives(type: .lineStrip, vertexStart: 0, vertexCount: lassoPointsScratch.count)
    }

    private func encodeStraightedge(encoder: MTLRenderCommandEncoder, state: FrameState) {
        let ruler = state.straightedge
        let isDark = state.isDarkAppearance
        let fillColor = isDark
            ? Color.rgbaFloat(hex: 0x2B2A27, alpha: 0.90)
            : Color.rgbaFloat(hex: 0xFAF9F5, alpha: 0.88)
        let borderColor = isDark
            ? Color.rgbaFloat(hex: 0x52504A, alpha: 0.92)
            : Color.rgbaFloat(hex: 0xC9C6B9, alpha: 0.95)
        let tickColor = isDark
            ? Color.rgbaFloat(hex: 0xB8B5AA, alpha: 0.88)
            : Color.rgbaFloat(hex: 0x5E5D59, alpha: 0.85)
        let accentColor = Color.rgbaFloat(hex: 0xD97757, alpha: 0.95)

        encoder.setRenderPipelineState(shaders.rulerPipeline)
        var uniforms = RulerUniforms(
            viewportSize: SIMD2<Float>(Float(state.viewSize.width), Float(state.viewSize.height)),
            centerScreen: SIMD2<Float>(Float(ruler.center.x), Float(ruler.center.y)),
            sizeScreen: SIMD2<Float>(Float(ruler.length), Float(ruler.thickness)),
            angleRad: Float(ruler.angle),
            pixelsPerPoint: Float(state.contentScale),
            isDark: isDark ? 1 : 0,
            isSnapped: ruler.isSnappedToDetent ? 1 : 0,
            fillColor: fillColor,
            borderColor: borderColor,
            tickColor: tickColor,
            accentColor: accentColor
        )
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<RulerUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<RulerUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    private func encodeHoverCursor(
        encoder: MTLRenderCommandEncoder,
        state: FrameState,
        activePage: PageSummary,
        hasEraseTarget: Bool
    ) {
        let hover = state.hoverState
        let baseRadius = max(CGFloat(state.toolSettings.activeStrokeWidthPoints) * 0.5 * state.camera.zoom, 2.2)
        let effectiveSurface: NotatorTokens.PaperSurface = activePage.paperSurface
        let paperIsDark = effectiveSurface.isDark

        let rx: Float
        let ry: Float
        let cursorKind: UInt32
        let ringColor: SIMD4<Float>
        let fillColor: SIMD4<Float>
        let nibRotation: Float

        let contrastRingColor: SIMD4<Float> = paperIsDark
            ? SIMD4<Float>(0.08, 0.08, 0.07, 0.55)
            : SIMD4<Float>(1.0, 0.99, 0.96, 0.72)

        switch state.toolSettings.activeTool {
        case .eraser:
            rx = state.toolSettings.eraserRadiusPoints * Float(state.camera.zoom)
            ry = rx
            cursorKind = hover.isEraserContact || rx < 7 ? 0 : 4
            nibRotation = 0
            ringColor = paperIsDark
                ? SIMD4<Float>(0.95, 0.94, 0.91, 0.88)
                : SIMD4<Float>(0.22, 0.21, 0.19, 0.85)
            fillColor = hover.isEraserContact
                ? .zero
                : SIMD4<Float>(0.85, 0.47, 0.34, hasEraseTarget ? 0.24 : 0.06)

        case .highlighter:
            // Rounded flat chisel rectangle rotated with hand azimuth + Pencil Pro barrel roll.
            rx = Float(max(baseRadius, 5.5))
            ry = Float(max(baseRadius * 0.26, 2.2))
            cursorKind = 3
            nibRotation = Float(hover.azimuth + hover.rollAngle + .pi * 0.39)
            let c = state.toolSettings.resolvedStrokeSIMD(for: effectiveSurface)
            ringColor = SIMD4<Float>(c.x * 0.78, c.y * 0.76, c.z * 0.72, 0.85)
            fillColor = SIMD4<Float>(c.x, c.y, c.z, min(max(state.toolSettings.highlighterOpacity * 1.15, 0.26), 0.55))

        case .pen where state.toolSettings.penTip == .fountain:
            let sharpness = CGFloat(state.toolSettings.tipSharpness)
            let aspect = 0.80 - 0.34 * sharpness
            rx = Float(max(baseRadius * (1.10 + 0.15 * sharpness), 3.4))
            ry = Float(max(baseRadius * aspect, 1.8))
            cursorKind = 1
            nibRotation = Float(0.733 + hover.rollAngle)
            let c = state.toolSettings.resolvedStrokeSIMD(for: effectiveSurface)
            ringColor = SIMD4<Float>(c.x, c.y, c.z, 0.92)
            fillColor = SIMD4<Float>(c.x, c.y, c.z, 0.42)

        case .pen where state.toolSettings.penTip == .brush:
            let r = Float(max(baseRadius * 1.15, 3.2))
            rx = r
            ry = r
            cursorKind = 0
            nibRotation = 0
            let c = state.toolSettings.resolvedStrokeSIMD(for: effectiveSurface)
            ringColor = SIMD4<Float>(c.x, c.y, c.z, 0.90)
            fillColor = SIMD4<Float>(c.x, c.y, c.z, 0.45)

        case .pencil:
            // Match graphite_shade at nominal force, with a visible minimum for fine leads.
            let t = min(max((0.91 - Float(hover.altitude)) / 0.61, 0), 1)
            let shade = state.toolSettings.pencilTiltToShade ? t * t * (3 - 2 * t) : 0
            let tip = Float(baseRadius) * (0.954 + 0.10 * state.toolSettings.pencilSoftness)
            rx = max(tip * (1 + 2.2 * shade), 2.8)
            ry = max(tip * (1 + 0.30 * shade), 2.8)
            cursorKind = 2
            nibRotation = Float(hover.azimuth)
            let c = state.toolSettings.resolvedStrokeSIMD(for: effectiveSurface)
            ringColor = SIMD4<Float>(c.x, c.y, c.z, 0.80)
            fillColor = SIMD4<Float>(c.x, c.y, c.z, 0.30)

        default:
            let r = Float(max(baseRadius, 2.8))
            rx = r
            ry = r
            cursorKind = 0
            nibRotation = 0
            let c = state.toolSettings.resolvedStrokeSIMD(for: effectiveSurface)
            ringColor = SIMD4<Float>(c.x, c.y, c.z, 0.90)
            fillColor = SIMD4<Float>(c.x, c.y, c.z, 0.48)
        }

        // Physical 3D elevation drop shadow offset driven by Pencil height (`zOffset`) + tilt (`azimuth`, `altitude`).
        let z = Float(min(max(hover.zOffset, 0.0), 1.0))
        let tiltLean = Float(max(0.0, cos(hover.altitude)))
        let shadowDist = (1.4 + z * 9.0) * (0.55 + 0.65 * tiltLean)
        let shadowDirX = Float(cos(hover.azimuth)) * 0.55 + 0.38
        let shadowDirY = Float(sin(hover.azimuth)) * 0.55 + 0.72
        let shadowOffset = SIMD2<Float>(shadowDirX * shadowDist, shadowDirY * shadowDist)

        encoder.setRenderPipelineState(shaders.hoverCursorPipeline)
        var uniforms = HoverCursorUniforms(
            viewportSize: SIMD2<Float>(Float(state.viewSize.width), Float(state.viewSize.height)),
            centerScreen: SIMD2<Float>(Float(hover.viewPosition.x), Float(hover.viewPosition.y)),
            radiiScreen: SIMD2<Float>(rx, ry),
            shadowOffsetScreen: hover.isEraserContact ? .zero : shadowOffset,
            rotationRad: nibRotation,
            cursorKind: cursorKind,
            zOffset: z,
            paperIsDark: paperIsDark ? 1 : 0,
            ringColor: ringColor,
            fillColor: fillColor,
            contrastRingColor: contrastRingColor
        )
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<HoverCursorUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<HoverCursorUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    // MARK: - Orthographic Projections (Top-Left Page Origin -> Metal NDC)

    static func makeViewportProjection(
        camera: CanvasCamera,
        viewSize: CGSize,
        pageOrigin: CGPoint = .zero
    ) -> simd_float4x4 {
        let w = Float(max(viewSize.width, 1))
        let h = Float(max(viewSize.height, 1))
        let z = Float(camera.zoom)
        let ox = Float(camera.offset.x + pageOrigin.x * camera.zoom)
        let oy = Float(camera.offset.y + pageOrigin.y * camera.zoom)

        let sx = (2.0 * z) / w
        let sy = (-2.0 * z) / h
        let tx = (2.0 * ox) / w - 1.0
        let ty = 1.0 - (2.0 * oy) / h

        return simd_float4x4(columns: (
            SIMD4<Float>(sx, 0, 0, 0),
            SIMD4<Float>(0, sy, 0, 0),
            SIMD4<Float>(0, 0, 1, 0),
            SIMD4<Float>(tx, ty, 0, 1)
        ))
    }

    private static func makeTileProjection(tileRect: CGRect) -> simd_float4x4 {
        let w = Float(tileRect.width)
        let h = Float(tileRect.height)
        let ox = Float(tileRect.minX)
        let oy = Float(tileRect.minY)

        let sx = 2.0 / w
        let sy = -2.0 / h
        let tx = -1.0 - ox * sx
        let ty = 1.0 - oy * sy

        return simd_float4x4(columns: (
            SIMD4<Float>(sx, 0, 0, 0),
            SIMD4<Float>(0, sy, 0, 0),
            SIMD4<Float>(0, 0, 1, 0),
            SIMD4<Float>(tx, ty, 0, 1)
        ))
    }
}
