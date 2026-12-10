import CNotatorCore
import CoreGraphics
import Foundation
import Metal
import QuartzCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
import os
import simd

/// Layout frame of a single page inside the continuous vertical multi-page document stack.
struct PageLayoutFrame: Equatable, Sendable {
    let page: PageSummary
    let docFrame: CGRect
    let index: Int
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
    let pdfStore: PDFDocumentStore

    // Double-buffered per-frame linear bump arena so every draw call in flight reads an
    // immutable (MTLBuffer, offset) slice until GPU completion (zero intra/inter-frame races)
    // while keeping queue depth <= 2 frames (eliminating 3-frame CAMetalLayer FIFO stall).
    private let inFlightSemaphore = DispatchSemaphore(value: maxFramesInFlight)
    private var frameRingIndex: Int = 0
    private var frameArenas: [MTLBuffer?] = Array(repeating: nil, count: maxFramesInFlight)

    private struct VisiblePageTiles {
        let layout: PageLayoutFrame
        let tileStart: Int
        let tileCount: Int
    }

    private struct VisibleTileDraw {
        let texture: MTLTexture
        let pageRect: CGRect
    }

    // Pre-allocated per-frame scratch buffers to keep the 120Hz render loop allocation-free.
    private var visiblePageTilesScratch: [VisiblePageTiles] = []
    private var visibleTilesScratch: [VisibleTileDraw] = []
    private var keepPageIdsScratch: Set<String> = []
    private var lastKeptPageIds: Set<String> = []
    private var lassoPointsScratch: [SIMD2<Float>] = []

    // Dedicated 512x512 private scratch texture for non-compounding max-alpha highlighter tiles.
    private let highlighterAccumTexture: MTLTexture

    /// Lightweight per-frame telemetry returned to the optional on-device 120Hz benchmark harness.
    struct RenderMetrics: Sendable {
        var tileRasterCpuUs: Double = 0
        var dirtyTileCount: Int = 0
        var pdfTileRasterCount: Int = 0
        var pdfTileCacheHitCount: Int = 0
        var nextDrawableWaitUs: Double = 0
        var encodeSubmitUs: Double = 0
        var frameId: Int = 0
    }

    /// Optional GPU completion and presentation callbacks for synthetic benchmark or opt-in
    /// physical Pencil latency diagnostics (nil during normal drawing).
    /// `presentedTime > 0` = hardware presentation host time; `0` = skipped/unavailable;
    /// `< 0` = frame aborted before command buffer commit.
    var onFrameGPUCompleted: (@Sendable (_ frameId: Int, _ gpuDurationMs: Double) -> Void)?
    var onFramePresented: (@Sendable (_ frameId: Int, _ presentedTime: CFTimeInterval) -> Void)?

    /// Per-frame linear bump allocator over a bounded reusable MTLBuffer slot (`<= 1 MB`).
    /// Burst frames (e.g. full-page dirty tile rasterization) spill into transient overflow chunks
    /// freed automatically on GPU completion instead of pinning multi-MB buffers forever.
    private struct FrameVertexArena {
        var reusableBuffer: MTLBuffer?
        private var activeBuffer: MTLBuffer?
        private var usingReusableBuffer: Bool = true
        var offset: Int = 0
        var totalBytesWritten: Int = 0

        init(reusableBuffer: MTLBuffer?) {
            self.reusableBuffer = reusableBuffer
            self.activeBuffer = reusableBuffer
            self.usingReusableBuffer = true
        }

        mutating func write(
            bytes: UnsafeRawPointer,
            count: Int,
            device: MTLDevice
        ) -> (MTLBuffer, Int)? {
            guard count > 0 else { return nil }
            let alignedOffset = (offset + 15) & ~15
            if let existing = activeBuffer, alignedOffset + count <= existing.length {
                existing.contents().advanced(by: alignedOffset).copyMemory(from: bytes, byteCount: count)
                offset = alignedOffset + count
                totalBytesWritten += count
                return (existing, alignedOffset)
            }

            // Earlier draw calls in this command buffer remain backed by the previous
            // MTLBuffer (retained by MTLRenderCommandEncoder until commandBuffer finishes).
            let reusableLen = reusableBuffer?.length ?? 0
            if usingReusableBuffer &&
                reusableLen < MetalInkRenderer.maxRetainedArenaBytes &&
                count <= MetalInkRenderer.maxRetainedArenaBytes
            {
                let grownLen = min(
                    max(count, max(reusableLen * 2, MetalInkRenderer.defaultArenaBytes)),
                    MetalInkRenderer.maxRetainedArenaBytes
                )
                guard let newBuf = device.makeBuffer(length: grownLen, options: .storageModeShared) else {
                    return nil
                }
                newBuf.contents().copyMemory(from: bytes, byteCount: count)
                reusableBuffer = newBuf
                activeBuffer = newBuf
                offset = count
                totalBytesWritten += count
                return (newBuf, 0)
            }

            // Transient burst overflow chunk: never doubles exponentially and never replaces `reusableBuffer`.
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

        func nextReusableBuffer(device: MTLDevice) -> MTLBuffer? {
            guard let buf = reusableBuffer else { return nil }
            if buf.length > MetalInkRenderer.maxRetainedArenaBytes {
                return totalBytesWritten <= MetalInkRenderer.defaultArenaBytes
                    ? device.makeBuffer(length: MetalInkRenderer.defaultArenaBytes, options: .storageModeShared)
                    : nil
            }
            return buf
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

        do {
            let shaders = try InkShaderLibrary(device: device, pixelFormat: .bgra8Unorm)
            guard let hlTex = device.makeTexture(descriptor: hlDesc) else {
                Self.logger.error("Failed to allocate highlighter accumulation scratch texture.")
                return nil
            }
            self.device = device
            self.commandQueue = queue
            self.shaders = shaders
            self.tileCache = TileCache(device: device, maxMemoryBytes: tileCacheMaxBytes)
            self.pdfStore = pdfStore
            self.highlighterAccumTexture = hlTex
            self.visiblePageTilesScratch.reserveCapacity(8)
            self.visibleTilesScratch.reserveCapacity(48)
            self.keepPageIdsScratch.reserveCapacity(8)
            self.lassoPointsScratch.reserveCapacity(256)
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
        visibleTilesScratch.removeAll(keepingCapacity: false)
        visiblePageTilesScratch.removeAll(keepingCapacity: false)
        for i in 0..<frameArenas.count {
            if let buf = frameArenas[i], buf.length > Self.defaultArenaBytes {
                frameArenas[i] = nil
            }
        }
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
        var lockedTileZoom: CGFloat? = nil
        var allowTilePrefetch: Bool = false
        var pruneCache: Bool = true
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
                    guard let acquired = metalLayer.nextDrawable() else { return nil }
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
    /// immutable PDF background cache, and 3-layer composite pipeline (for headless verification).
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

        inFlightSemaphore.wait()
        let ringSlot = frameRingIndex
        frameRingIndex = (frameRingIndex + 1) % Self.maxFramesInFlight
        var arena = FrameVertexArena(reusableBuffer: frameArenas[ringSlot])
        var committed = false
        var offscreenCommandBufferToCommitOnAbort: MTLCommandBuffer? = nil
        defer {
            visibleTilesScratch.removeAll(keepingCapacity: true)
            visiblePageTilesScratch.removeAll(keepingCapacity: true)
            frameArenas[ringSlot] = arena.nextReusableBuffer(device: device)
            if !committed {
                if let offscreenCB = offscreenCommandBufferToCommitOnAbort {
                    let sem = inFlightSemaphore
                    offscreenCB.addCompletedHandler { _ in
                        sem.signal()
                    }
                    offscreenCB.commit()
                } else {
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

        let layouts: [PageLayoutFrame] = if !state.pageLayouts.isEmpty {
            state.pageLayouts
        } else {
            [
                PageLayoutFrame(
                    page: state.page,
                    docFrame: CGRect(
                        x: 0,
                        y: 0,
                        width: CGFloat(max(state.page.widthPoints, 100)),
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
        let (lodBucket, tileWorldPts) = TileCache.lodBucket(
            for: state.lockedTileZoom ?? state.camera.zoom,
            screenScale: state.contentScale
        )

        // Identify visible pages & prune TileCache keeping visible ± 1 neighbor (strictly within shared budget).
        var minVisibleIdx = Int.max
        var maxVisibleIdx = -1
        for i in 0..<layouts.count {
            if layouts[i].docFrame.intersects(visibleDocRect) {
                if i < minVisibleIdx { minVisibleIdx = i }
                if i > maxVisibleIdx { maxVisibleIdx = i }
            }
        }

        keepPageIdsScratch.removeAll(keepingCapacity: true)
        keepPageIdsScratch.insert(activePage.id)
        if maxVisibleIdx >= minVisibleIdx {
            let keepStart = max(0, minVisibleIdx - 1)
            let keepEnd = min(layouts.count - 1, maxVisibleIdx + 1)
            for idx in keepStart...keepEnd {
                keepPageIdsScratch.insert(layouts[idx].page.id)
            }
        }
        if state.pruneCache && keepPageIdsScratch != lastKeptPageIds {
            tileCache.prunePages(keeping: keepPageIdsScratch)
            lastKeptPageIds = keepPageIdsScratch
        }

        let tileStart = CACurrentMediaTime()
        visiblePageTilesScratch.removeAll(keepingCapacity: true)
        visibleTilesScratch.removeAll(keepingCapacity: true)
        var dirtyCount = 0
        var totalEncodedDirtyTiles = 0
        var pdfRasterCount = 0
        var pdfCacheHitCount = 0
        var activePageObservedPDF: Bool? = nil

        if maxVisibleIdx >= minVisibleIdx {
            // 1. Update dirty tiles for all visible pages BEFORE acquiring nextDrawable()
            for idx in minVisibleIdx...maxVisibleIdx {
                let layout = layouts[idx]
                let visibleDocClipped = visibleDocRect.intersection(layout.docFrame)
                guard !visibleDocClipped.isNull && !visibleDocClipped.isEmpty else { continue }

                let pdfIdentity = PDFPageIdentity(page: layout.page)
                tileCache.syncPDFIdentity(for: layout.page.id, identity: pdfIdentity)
                if state.pruneCache {
                    tileCache.pruneOtherLodBuckets(for: layout.page.id, keeping: lodBucket)
                }

                let visibleLocal = CGRect(
                    x: visibleDocClipped.minX - layout.docFrame.minX,
                    y: visibleDocClipped.minY - layout.docFrame.minY,
                    width: visibleDocClipped.width,
                    height: visibleDocClipped.height
                )
                let minTX = max(0, Int(floor(visibleLocal.minX / tileWorldPts)))
                let maxTX = Int(floor(max(visibleLocal.maxX - 0.001, 0) / tileWorldPts))
                let minTY = max(0, Int(floor(visibleLocal.minY / tileWorldPts)))
                let maxTY = Int(floor(max(visibleLocal.maxY - 0.001, 0) / tileWorldPts))
                guard minTX <= maxTX && minTY <= maxTY else { continue }

                let tileStartIdx = visibleTilesScratch.count
                for ty in minTY...maxTY {
                    for tx in minTX...maxTX {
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
                            lodBucket: lodBucket
                        )
                        let pdfKey = pdfIdentity.map {
                            PDFTileKey(identity: $0, tileX: tx, tileY: ty, lodBucket: lodBucket)
                        }
                        guard let resolved = resolveTileForRender(
                            key: key,
                            pdfKey: pdfKey,
                            tileRect: tileRect,
                            commandBuffer: commandBuffer,
                            page: layout.page,
                            bridge: state.bridge,
                            arena: &arena,
                            dirtyCount: &dirtyCount,
                            pdfRasterCount: &pdfRasterCount,
                            pdfCacheHitCount: &pdfCacheHitCount
                        ) else {
                            continue
                        }
                        if layout.page.id == activePage.id {
                            activePageObservedPDF = (activePageObservedPDF ?? false) || resolved.hasRenderedPDF
                        }
                        visibleTilesScratch.append(VisibleTileDraw(texture: resolved.texture, pageRect: tileRect))
                    }
                }
                let count = visibleTilesScratch.count - tileStartIdx
                if count > 0 {
                    visiblePageTilesScratch.append(
                        VisiblePageTiles(layout: layout, tileStart: tileStartIdx, tileCount: count)
                    )
                }
            }

            // On clean frames (0 visible dirty tiles and 0 cold PDF uploads) outside active strokes/pinches,
            // opportunistically pre-warm up to 2 adjacent offscreen tiles without evicting current-frame tiles.
            if dirtyCount == 0 && pdfRasterCount == 0 && state.allowTilePrefetch {
                var prefetched = 0
                let prefetchStart = max(0, minVisibleIdx - 1)
                let prefetchEnd = min(layouts.count - 1, maxVisibleIdx + 1)

                prefetchPages: for idx in prefetchStart...prefetchEnd {
                    let layout = layouts[idx]
                    let pdfIdentity = PDFPageIdentity(page: layout.page)
                    tileCache.syncPDFIdentity(for: layout.page.id, identity: pdfIdentity)
                    if state.pruneCache {
                        tileCache.pruneOtherLodBuckets(for: layout.page.id, keeping: lodBucket)
                    }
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
                                lodBucket: lodBucket
                            )
                            let pdfKey = pdfIdentity.map {
                                PDFTileKey(identity: $0, tileX: tx, tileY: ty, lodBucket: lodBucket)
                            }
                            if tileCache.isCachedAndClean(for: key, pdfKey: pdfKey) {
                                continue
                            }
                            let requiredBudget = pdfKey != nil ? TileCache.bytesPerTile * 2 : TileCache.bytesPerTile
                            guard tileCache.hasBudgetWithoutEvictingCurrentFrame(incomingBytes: requiredBudget) else {
                                break prefetchPages
                            }
                            let tileRect = CGRect(
                                x: CGFloat(tx) * tileWorldPts,
                                y: CGFloat(ty) * tileWorldPts,
                                width: tileWorldPts,
                                height: tileWorldPts
                            )
                            var prefetchDirty = 0
                            var prefetchPDFRaster = 0
                            var prefetchPDFHit = 0
                            if resolveTileForRender(
                                key: key,
                                pdfKey: pdfKey,
                                tileRect: tileRect,
                                commandBuffer: commandBuffer,
                                page: layout.page,
                                bridge: state.bridge,
                                arena: &arena,
                                dirtyCount: &prefetchDirty,
                                pdfRasterCount: &prefetchPDFRaster,
                                pdfCacheHitCount: &prefetchPDFHit
                            ) != nil {
                                totalEncodedDirtyTiles += prefetchDirty
                                pdfRasterCount += prefetchPDFRaster
                                pdfCacheHitCount += prefetchPDFHit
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

        totalEncodedDirtyTiles += dirtyCount
        if totalEncodedDirtyTiles > 0 || pdfRasterCount > 0 {
            offscreenCommandBufferToCommitOnAbort = commandBuffer
        }

        let activePageHasRenderedPDF: Bool = if let observed = activePageObservedPDF {
            observed
        } else if let assetId = activePage.pdfAssetId, let pdfIdx = activePage.pdfPageIndex {
            pdfStore.pdfPage(assetId: assetId, pageIndex: pdfIdx) != nil
        } else {
            false
        }

        metrics.tileRasterCpuUs = (CACurrentMediaTime() - tileStart) * 1_000_000.0
        metrics.dirtyTileCount = dirtyCount
        metrics.pdfTileRasterCount = pdfRasterCount
        metrics.pdfTileCacheHitCount = pdfCacheHitCount

        // 2. Acquire target texture (drawable acquired AFTER dirty tile rasterization on onscreen path)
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

        // Layer 1: Blit cached opaque tiles for every visible page clipped cleanly to each page's exact scissor rect
        encoder.setRenderPipelineState(shaders.opaqueTileBlitPipeline)
        encoder.setFragmentSamplerState(shaders.tileSampler, index: 0)

        let vw = Float(state.viewSize.width)
        let vh = Float(state.viewSize.height)
        let scale = state.contentScale

        for entry in visiblePageTilesScratch {
            let docFrame = entry.layout.docFrame
            guard let pageScissor = Self.pageScissorRect(
                docFrame: docFrame,
                camera: state.camera,
                contentScale: scale,
                targetWidth: targetTexture.width,
                targetHeight: targetTexture.height
            ) else { continue }
            encoder.setScissorRect(pageScissor)

            let tileEnd = entry.tileStart + entry.tileCount
            for i in entry.tileStart..<tileEnd {
                let tile = visibleTilesScratch[i]
                let tileDocOrigin = CGPoint(
                    x: docFrame.minX + tile.pageRect.minX,
                    y: docFrame.minY + tile.pageRect.minY
                )
                let screenTL = state.camera.pageToScreen(tileDocOrigin)
                let screenW = tile.pageRect.width * state.camera.zoom
                let screenH = tile.pageRect.height * state.camera.zoom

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
                encoder.setFragmentTexture(tile.texture, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
        }

        // Reset scissor to full viewport for live overlays
        let fullScissor = MTLScissorRect(x: 0, y: 0, width: targetTexture.width, height: targetTexture.height)
        encoder.setScissorRect(fullScissor)

        let viewProj = Self.makeViewportProjection(
            camera: state.camera,
            viewSize: state.viewSize,
            pageOrigin: activePageOrigin
        )
        let zoomF = Float(state.camera.zoom)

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
                    hasRenderedPDF: activePageHasRenderedPDF,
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

        // Layer 2 & 3A: Active in-progress stroke + Ephemeral Predicted Tail Overlay.
        // Non-highlighter handwriting stays on the zero-overhead single-pass ink path.
        // Live highlighting uses optical multiply on PDF pages (preserving crisp black PDF text)
        // and re-draws intersecting committed ink on top so already-inked text matches committed appearance.
        let activeIsHL = state.bridge.activeStrokeIsHighlighter()
        let activePipeline: MTLRenderPipelineState = if activeIsHL {
            activePageHasRenderedPDF ? shaders.pdfLiveHighlighterPipeline : shaders.highlighterPipeline
        } else {
            shaders.inkPipeline
        }

        var activeHLMinX = Float.greatestFiniteMagnitude
        var activeHLMinY = Float.greatestFiniteMagnitude
        var activeHLMaxX = -Float.greatestFiniteMagnitude
        var activeHLMaxY = -Float.greatestFiniteMagnitude

        state.bridge.withActiveVertices { activeBuf in
            guard !activeBuf.isEmpty else { return }
            if activeIsHL {
                for v in activeBuf {
                    if v.x < activeHLMinX { activeHLMinX = v.x }
                    if v.y < activeHLMinY { activeHLMinY = v.y }
                    if v.x > activeHLMaxX { activeHLMaxX = v.x }
                    if v.y > activeHLMaxY { activeHLMaxY = v.y }
                }
            }
            encodeVertices(
                activeBuf,
                pipeline: activePipeline,
                encoder: encoder,
                viewProj: viewProj,
                page: activePage,
                hasRenderedPDF: activePageHasRenderedPDF,
                zoom: zoomF,
                opacityScale: 1.0,
                overrideColor: .zero,
                arena: &arena
            )
        }

        // Layer 3A: Ephemeral Predicted Tail Overlay (non-overlapping tail -> full 1.0 opacity, zero nib seam)
        state.bridge.withPredictedVertices { predBuf in
            guard !predBuf.isEmpty else { return }
            if activeIsHL {
                for v in predBuf {
                    if v.x < activeHLMinX { activeHLMinX = v.x }
                    if v.y < activeHLMinY { activeHLMinY = v.y }
                    if v.x > activeHLMaxX { activeHLMaxX = v.x }
                    if v.y > activeHLMaxY { activeHLMaxY = v.y }
                }
            }
            encodeVertices(
                predBuf,
                pipeline: activePipeline,
                encoder: encoder,
                viewProj: viewProj,
                page: activePage,
                hasRenderedPDF: activePageHasRenderedPDF,
                zoom: zoomF,
                opacityScale: 1.0,
                overrideColor: .zero,
                arena: &arena
            )
        }

        if activeIsHL && activeHLMaxX >= activeHLMinX && activeHLMaxY >= activeHLMinY {
            let activeHLRect = CGRect(
                x: CGFloat(activeHLMinX),
                y: CGFloat(activeHLMinY),
                width: CGFloat(activeHLMaxX - activeHLMinX),
                height: CGFloat(activeHLMaxY - activeHLMinY)
            ).insetBy(dx: -8, dy: -8)

            let visibleActiveDoc = visibleDocRect.intersection(activeLayout.docFrame)
            if !visibleActiveDoc.isNull && !visibleActiveDoc.isEmpty,
               let activeScissor = Self.pageScissorRect(
                   docFrame: activeLayout.docFrame,
                   camera: state.camera,
                   contentScale: scale,
                   targetWidth: targetTexture.width,
                   targetHeight: targetTexture.height
               )
            {
                let visibleLocal = CGRect(
                    x: visibleActiveDoc.minX - activeLayout.docFrame.minX,
                    y: visibleActiveDoc.minY - activeLayout.docFrame.minY,
                    width: visibleActiveDoc.width,
                    height: visibleActiveDoc.height
                )
                let queryLocal = activeHLRect.intersection(visibleLocal)
                if !queryLocal.isNull && !queryLocal.isEmpty {
                    state.bridge.withPageRectVertices(
                        pageId: activePage.id,
                        rect: NotatorRect.from(queryLocal),
                        pass: NOTATOR_PASS_INK
                    ) { inkBuf in
                        guard inkBuf.count >= 3 else { return }
                        encoder.setScissorRect(activeScissor)
                        encodeVertices(
                            inkBuf,
                            pipeline: shaders.inkPipeline,
                            encoder: encoder,
                            viewProj: viewProj,
                            page: activePage,
                            hasRenderedPDF: activePageHasRenderedPDF,
                            zoom: zoomF,
                            opacityScale: 1.0,
                            overrideColor: .zero,
                            arena: &arena
                        )
                        encoder.setScissorRect(fullScissor)
                    }
                }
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
                hasRenderedPDF: activePageHasRenderedPDF,
                zoom: zoomF,
                opacityScale: 1.0,
                overrideColor: NotatorTokens.scribbleWashRGBA,
                arena: &arena
            )
        }

        // Layer 3C: Stroke Eraser hover target highlight
        if state.hoverState.isVisible &&
            state.toolSettings.activeTool == .eraser &&
            state.toolSettings.eraserMode == .stroke
        {
            let radiusPt = max(state.toolSettings.activeStrokeWidthPoints * 0.65, 10.0)
            state.bridge.withHoverHitVertices(
                x: Float(state.hoverState.pagePosition.x),
                y: Float(state.hoverState.pagePosition.y),
                radiusPt: radiusPt
            ) { hitBuf in
                guard !hitBuf.isEmpty else { return }
                encodeVertices(
                    hitBuf,
                    pipeline: shaders.inkPipeline,
                    encoder: encoder,
                    viewProj: viewProj,
                    page: activePage,
                    hasRenderedPDF: activePageHasRenderedPDF,
                    zoom: zoomF,
                    opacityScale: 1.0,
                    overrideColor: SIMD4<Float>(0xD9 / 255.0, 0x77 / 255.0, 0x57 / 255.0, 0.30),
                    arena: &arena
                )
            }
        }

        // Layer 3D: Lasso outline / selected bounds marquee + scale/rotate handles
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

        // Layer 3E: 120Hz Translucent Architectural Straightedge / Ruler
        if state.straightedge.isVisible {
            encodeStraightedge(encoder: encoder, state: state)
        }

        // Layer 3F: 120Hz Apple Pencil Hover Cursor / Tilted Nib Ellipse / Dashed Eraser Ring
        if state.hoverState.isVisible {
            encodeHoverCursor(
                encoder: encoder,
                state: state,
                activePage: activePage,
                hasRenderedPDF: activePageHasRenderedPDF
            )
        }

        encoder.endEncoding()
        let sem = inFlightSemaphore
        let frameId = state.benchmarkFrameId
        let gpuCallback = frameId >= 0 ? onFrameGPUCompleted : nil
        commandBuffer.addCompletedHandler { cb in
            sem.signal()
            if let gpuCallback {
                let start = cb.gpuStartTime
                let end = cb.gpuEndTime
                if end >= start && start > 0 {
                    gpuCallback(frameId, (end - start) * 1000.0)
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
        if let drawable {
            // Present immediately on the very next VSync instead of queueing drawables behind
            // `afterMinimumDuration`, eliminating the 3-frame CAMetalLayer FIFO stall.
            commandBuffer.present(drawable)
        }
        commandBuffer.commit()
        if waitUntilCompleted {
            commandBuffer.waitUntilCompleted()
        }
        metrics.encodeSubmitUs = (CACurrentMediaTime() - encodeStart) * 1_000_000.0
        return metrics
    }

    // MARK: - Tile Resolution & Rasterization (Immutable PDF Cache + Non-Compounding Highlighters + Ink)

    private func resolveTileForRender(
        key: TileKey,
        pdfKey: PDFTileKey?,
        tileRect: CGRect,
        commandBuffer: MTLCommandBuffer,
        page: PageSummary,
        bridge: NotatorBridge,
        arena: inout FrameVertexArena,
        dirtyCount: inout Int,
        pdfRasterCount: inout Int,
        pdfCacheHitCount: inout Int
    ) -> (texture: MTLTexture, hasRenderedPDF: Bool)? {
        if let pdfKey {
            // Fast path 1: clean annotated composite tile already cached.
            if let existing = tileCache.cachedCompositeTile(for: key), !existing.isDirty {
                // Keep the immutable PDF background hot in LRU alongside its visible composite tile.
                _ = tileCache.cachedPDFTile(for: pdfKey, pageId: page.id)
                return (existing.texture, existing.hasRenderedPDF)
            }

            // Fast path 2: clean unannotated PDF tile (zero composite VRAM, zero Rust query).
            if tileCache.isCleanPDFOnlyTile(for: key),
               let warmPDF = tileCache.cachedPDFTile(for: pdfKey, pageId: page.id)
            {
                pdfCacheHitCount += 1
                return (warmPDF.texture, true)
            }

            // Cold or dirty PDF tile: acquire immutable PDF background first (0 CPU raster on warm hit!).
            if let pdfTile = acquirePDFTile(
                for: pdfKey,
                page: page,
                tileRect: tileRect,
                commandBuffer: commandBuffer,
                protectedCompositeKey: key,
                pdfRasterCount: &pdfRasterCount,
                pdfCacheHitCount: &pdfCacheHitCount
            ) {
                let pixelsPerPoint = Float(TileCache.tilePixelSize) / Float(max(tileRect.width, 1.0))
                let tileProj = Self.makeTileProjection(tileRect: tileRect)
                let queryRect = NotatorRect.from(tileRect.insetBy(dx: -4, dy: -4))

                let hasHighlighters = accumulateTileHighlighters(
                    tileX: key.tileX,
                    tileY: key.tileY,
                    queryRect: queryRect,
                    tileProj: tileProj,
                    pixelsPerPoint: pixelsPerPoint,
                    commandBuffer: commandBuffer,
                    page: page,
                    hasRenderedPDF: true,
                    bridge: bridge,
                    arena: &arena
                )

                var resolvedTexture: MTLTexture = pdfTile.texture
                bridge.withPageRectVertices(pageId: page.id, rect: queryRect, pass: NOTATOR_PASS_INK) { inkBuf in
                    let hasInk = inkBuf.count >= 3
                    if !hasHighlighters && !hasInk {
                        // Unannotated PDF tile: drop any stale composite tile and blit immutable PDF directly.
                        tileCache.removeCompositeTile(for: key)
                        tileCache.markCleanPDFOnlyTile(for: key, pageRect: tileRect)
                        resolvedTexture = pdfTile.texture
                        return
                    }

                    tileCache.clearCleanPDFOnlyTile(for: key)
                    guard let compositeTile = tileCache.tile(
                        for: key,
                        pageRect: tileRect,
                        protectedPDFKey: pdfKey
                    ) else {
                        resolvedTexture = pdfTile.texture
                        return
                    }

                    encodeCompositeTilePass(
                        compositeTile,
                        pdfBackgroundTexture: pdfTile.texture,
                        hasHighlighters: hasHighlighters,
                        inkVertices: inkBuf,
                        tileProj: tileProj,
                        pixelsPerPoint: pixelsPerPoint,
                        commandBuffer: commandBuffer,
                        page: page,
                        arena: &arena
                    )
                    compositeTile.isDirty = false
                    compositeTile.hasRenderedPDF = true
                    dirtyCount += 1
                    resolvedTexture = compositeTile.texture
                }
                return (resolvedTexture, true)
            }
            // Fallback when PDF file is missing or unreadable: fall through to procedural paper below.
            tileCache.clearCleanPDFOnlyTile(for: key)
        }

        guard let tile = tileCache.tile(for: key, pageRect: tileRect) else { return nil }
        if tile.isDirty {
            let pixelsPerPoint = Float(TileCache.tilePixelSize) / Float(max(tile.pageRect.width, 1.0))
            let tileProj = Self.makeTileProjection(tileRect: tile.pageRect)
            let queryRect = NotatorRect.from(tile.pageRect.insetBy(dx: -4, dy: -4))

            let hasHighlighters = accumulateTileHighlighters(
                tileX: tile.key.tileX,
                tileY: tile.key.tileY,
                queryRect: queryRect,
                tileProj: tileProj,
                pixelsPerPoint: pixelsPerPoint,
                commandBuffer: commandBuffer,
                page: page,
                hasRenderedPDF: false,
                bridge: bridge,
                arena: &arena
            )

            bridge.withPageRectVertices(pageId: page.id, rect: queryRect, pass: NOTATOR_PASS_INK) { inkBuf in
                encodeCompositeTilePass(
                    tile,
                    pdfBackgroundTexture: nil,
                    hasHighlighters: hasHighlighters,
                    inkVertices: inkBuf,
                    tileProj: tileProj,
                    pixelsPerPoint: pixelsPerPoint,
                    commandBuffer: commandBuffer,
                    page: page,
                    arena: &arena
                )
            }
            tile.isDirty = false
            tile.hasRenderedPDF = false
            dirtyCount += 1
        }
        return (tile.texture, tile.hasRenderedPDF)
    }

    private func acquirePDFTile(
        for pdfKey: PDFTileKey,
        page: PageSummary,
        tileRect: CGRect,
        commandBuffer: MTLCommandBuffer,
        protectedCompositeKey: TileKey?,
        pdfRasterCount: inout Int,
        pdfCacheHitCount: inout Int
    ) -> CachedPDFTile? {
        if let cached = tileCache.cachedPDFTile(for: pdfKey, pageId: page.id) {
            pdfCacheHitCount += 1
            return cached
        }
        guard let assetId = page.pdfAssetId,
              let pdfIdx = page.pdfPageIndex,
              let pdfTexture = tileCache.makePDFTileTexture(for: pdfKey)
        else {
            return nil
        }

        let pageSize = CGSize(width: CGFloat(page.widthPoints), height: CGFloat(page.heightPoints))
        if pdfTexture.storageMode != .private {
            // Unified memory path (all iPads & Apple Silicon): populate the brand-new immutable
            // texture once via PDFDocumentStore's reusable scratch buffer (0 staging textures, 0 blits).
            guard pdfStore.uploadTile(
                assetId: assetId,
                pageIndex: pdfIdx,
                tileRectInPage: tileRect,
                pageSize: pageSize,
                into: pdfTexture
            ) else {
                return nil
            }
        } else {
            // Discrete GPU fallback: render directly into a .shared staging MTLBuffer and GPU-blit once.
            // Command buffer retains stagingBuffer until GPU completion.
            let width = pdfTexture.width
            let height = pdfTexture.height
            let bytesPerRow = width * 4
            let byteCount = bytesPerRow * height
            guard let stagingBuffer = device.makeBuffer(length: byteCount, options: .storageModeShared),
                  pdfStore.renderTile(
                      assetId: assetId,
                      pageIndex: pdfIdx,
                      tileRectInPage: tileRect,
                      pageSize: pageSize,
                      pixelWidth: width,
                      pixelHeight: height,
                      into: stagingBuffer.contents(),
                      bytesPerRow: bytesPerRow
                  ),
                  let blit = commandBuffer.makeBlitCommandEncoder()
            else {
                return nil
            }
            blit.label = "Notator.PDFTileUpload.\(pdfKey.tileX)_\(pdfKey.tileY)"
            blit.copy(
                from: stagingBuffer,
                sourceOffset: 0,
                sourceBytesPerRow: bytesPerRow,
                sourceBytesPerImage: byteCount,
                sourceSize: MTLSize(width: width, height: height, depth: 1),
                to: pdfTexture,
                destinationSlice: 0,
                destinationLevel: 0,
                destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
            )
            blit.endEncoding()
        }

        pdfRasterCount += 1
        return tileCache.storePDFTile(
            for: pdfKey,
            texture: pdfTexture,
            pageId: page.id,
            protectedCompositeKey: protectedCompositeKey
        )
    }

    private func accumulateTileHighlighters(
        tileX: Int,
        tileY: Int,
        queryRect: NotatorRect,
        tileProj: simd_float4x4,
        pixelsPerPoint: Float,
        commandBuffer: MTLCommandBuffer,
        page: PageSummary,
        hasRenderedPDF: Bool,
        bridge: NotatorBridge,
        arena: inout FrameVertexArena
    ) -> Bool {
        // Accumulate highlighters into cleared 512x512 scratch texture with premultiplied max-blend
        // so overlapping highlighter strokes never self-darken before compositing onto paper/PDF.
        var hasHighlighters = false
        bridge.withPageRectVertices(pageId: page.id, rect: queryRect, pass: NOTATOR_PASS_HIGHLIGHTER) { hlBuf in
            guard hlBuf.count >= 3 else { return }
            let hlRpd = MTLRenderPassDescriptor()
            hlRpd.colorAttachments[0].texture = highlighterAccumTexture
            hlRpd.colorAttachments[0].loadAction = .clear
            hlRpd.colorAttachments[0].storeAction = .store
            hlRpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

            guard let hlEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: hlRpd) else { return }
            hlEncoder.label = "Notator.TileHighlighterAccum.\(tileX)_\(tileY)"
            encodeVertices(
                hlBuf,
                pipeline: shaders.highlighterAccumPipeline,
                encoder: hlEncoder,
                viewProj: tileProj,
                page: page,
                hasRenderedPDF: hasRenderedPDF,
                zoom: pixelsPerPoint,
                opacityScale: 1.0,
                overrideColor: .zero,
                arena: &arena
            )
            hlEncoder.endEncoding()
            hasHighlighters = true
        }
        return hasHighlighters
    }

    private func encodeCompositeTilePass(
        _ tile: CachedTile,
        pdfBackgroundTexture: MTLTexture?,
        hasHighlighters: Bool,
        inkVertices: UnsafeBufferPointer<NotatorInkVertex>,
        tileProj: simd_float4x4,
        pixelsPerPoint: Float,
        commandBuffer: MTLCommandBuffer,
        page: PageSummary,
        arena: inout FrameVertexArena
    ) {
        let hasRenderedPDF = pdfBackgroundTexture != nil
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = tile.texture
        rpd.colorAttachments[0].loadAction = .dontCare
        rpd.colorAttachments[0].storeAction = .store

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else { return }
        encoder.label = "Notator.TileRaster.\(tile.key.tileX)_\(tile.key.tileY)"

        if let pdfBackgroundTexture {
            // Opaque non-blending copy from cached immutable PDF tile directly into TBDR tile memory.
            encoder.setRenderPipelineState(shaders.opaqueTileBlitPipeline)
            encoder.setFragmentSamplerState(shaders.tileSampler, index: 0)
            var blitU = TileBlitUniforms(
                clipOrigin: SIMD2<Float>(-1.0, 1.0),
                clipSize: SIMD2<Float>(2.0, 2.0),
                alpha: 1.0
            )
            encoder.setVertexBytes(&blitU, length: MemoryLayout<TileBlitUniforms>.stride, index: 0)
            encoder.setFragmentTexture(pdfBackgroundTexture, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        } else {
            // Procedural vector paper template
            encoder.setRenderPipelineState(shaders.paperPipeline)
            var paperU = PaperUniforms(
                fillColor: page.paperSurface.fillRGBA,
                ruleColor: page.paperSurface.ruleRGBA,
                marginColor: page.paperSurface.marginRGBA,
                tileOriginPage: SIMD2<Float>(Float(tile.pageRect.minX), Float(tile.pageRect.minY)),
                tileSizePage: SIMD2<Float>(Float(tile.pageRect.width), Float(tile.pageRect.height)),
                pageSize: SIMD2<Float>(page.widthPoints, page.heightPoints),
                spacing: page.template.spacingPoints,
                templateKind: UInt32(page.template.rawValue),
                pixelsPerPoint: pixelsPerPoint
            )
            encoder.setFragmentBytes(&paperU, length: MemoryLayout<PaperUniforms>.stride, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }

        // Composite accumulated highlighters ONCE onto paper/PDF (optical multiply on white PDF preserves black text)
        if hasHighlighters {
            encoder.setRenderPipelineState(hasRenderedPDF ? shaders.pdfHighlighterBlitPipeline : shaders.premulBlitPipeline)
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

        // Pen & Graphite Pencil ON TOP of highlighters
        if inkVertices.count >= 3 {
            encodeVertices(
                inkVertices,
                pipeline: shaders.inkPipeline,
                encoder: encoder,
                viewProj: tileProj,
                page: page,
                hasRenderedPDF: hasRenderedPDF,
                zoom: pixelsPerPoint,
                opacityScale: 1.0,
                overrideColor: .zero,
                arena: &arena
            )
        }

        encoder.endEncoding()
    }

    private func encodeVertices(
        _ buffer: UnsafeBufferPointer<NotatorInkVertex>,
        pipeline: MTLRenderPipelineState,
        encoder: MTLRenderCommandEncoder,
        viewProj: simd_float4x4,
        page: PageSummary,
        hasRenderedPDF: Bool,
        zoom: Float,
        opacityScale: Float,
        overrideColor: SIMD4<Float>,
        arena: inout FrameVertexArena
    ) {
        guard let base = buffer.baseAddress, buffer.count >= 3 else { return }
        let byteCount = buffer.count * MemoryLayout<NotatorInkVertex>.stride
        guard let (vb, offset) = arena.write(bytes: base, count: byteCount, device: device) else { return }

        encoder.setRenderPipelineState(pipeline)

        var uniforms = InkPassUniforms(
            viewProj: viewProj,
            paperSize: SIMD2<Float>(page.widthPoints, page.heightPoints),
            zoomScale: zoom,
            opacityScale: opacityScale,
            overrideColor: overrideColor,
            paperIsDark: (!hasRenderedPDF && page.paperSurface.isDark) ? 1 : 0
        )
        encoder.setVertexBuffer(vb, offset: offset, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<InkPassUniforms>.stride, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<InkPassUniforms>.stride, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: buffer.count)
    }

    private static func pageScissorRect(
        docFrame: CGRect,
        camera: CanvasCamera,
        contentScale: CGFloat,
        targetWidth: Int,
        targetHeight: Int
    ) -> MTLScissorRect? {
        let pageTL = camera.pageToScreen(docFrame.origin)
        let pageBR = camera.pageToScreen(CGPoint(x: docFrame.maxX, y: docFrame.maxY))
        let sx = max(0, Int(floor(pageTL.x * contentScale)))
        let sy = max(0, Int(floor(pageTL.y * contentScale)))
        let ex = min(targetWidth, Int(ceil(pageBR.x * contentScale)))
        let ey = min(targetHeight, Int(ceil(pageBR.y * contentScale)))
        guard ex > sx && ey > sy else { return nil }
        return MTLScissorRect(x: sx, y: sy, width: ex - sx, height: ey - sy)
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
        hasRenderedPDF: Bool
    ) {
        let hover = state.hoverState
        let baseRadius = max(CGFloat(state.toolSettings.activeStrokeWidthPoints) * 0.5 * state.camera.zoom, 3.0)
        let tiltFactor = max(0.28, sin(hover.altitude))
        let effectiveSurface: NotatorTokens.PaperSurface = hasRenderedPDF ? .purePaper : activePage.paperSurface

        let rx: Float
        let ry: Float
        let isEraser: UInt32
        let ringColor: SIMD4<Float>
        let fillColor: SIMD4<Float>

        switch state.toolSettings.activeTool {
        case .eraser:
            rx = Float(max(baseRadius, 8.0))
            ry = rx
            isEraser = 1
            ringColor = effectiveSurface.isDark
                ? SIMD4<Float>(0.95, 0.94, 0.91, 0.85)
                : SIMD4<Float>(0.25, 0.24, 0.22, 0.80)
            fillColor = SIMD4<Float>(0.85, 0.47, 0.34, hover.hasHoveredEraseTarget ? 0.22 : 0.06)
        case .highlighter:
            rx = Float(baseRadius * 1.15)
            ry = Float(max(baseRadius * 0.32, 2.5))
            isEraser = 0
            let c = state.toolSettings.resolvedStrokeSIMD(for: effectiveSurface)
            ringColor = SIMD4<Float>(c.x, c.y, c.z, 0.9)
            fillColor = SIMD4<Float>(c.x, c.y, c.z, 0.28)
        case .pen where state.toolSettings.penTip == .fountain:
            rx = Float(max(baseRadius * 1.25, 3.5))
            ry = Float(max(baseRadius * 0.45 * tiltFactor, 2.0))
            isEraser = 0
            let c = state.toolSettings.resolvedStrokeSIMD(for: effectiveSurface)
            ringColor = SIMD4<Float>(c.x, c.y, c.z, 0.88)
            fillColor = SIMD4<Float>(c.x, c.y, c.z, 0.18)
        case .pencil:
            let shadingStretch = state.toolSettings.pencilTiltToShade ? (1.0 + (1.0 - tiltFactor) * 1.4) : 1.0
            rx = Float(max(baseRadius * shadingStretch, 3.0))
            ry = Float(max(baseRadius, 3.0))
            isEraser = 0
            let c = state.toolSettings.resolvedStrokeSIMD(for: effectiveSurface)
            ringColor = SIMD4<Float>(c.x, c.y, c.z, 0.85)
            fillColor = SIMD4<Float>(c.x, c.y, c.z, 0.14)
        default:
            rx = Float(baseRadius)
            ry = Float(baseRadius)
            isEraser = 0
            let c = state.toolSettings.resolvedStrokeSIMD(for: effectiveSurface)
            ringColor = SIMD4<Float>(c.x, c.y, c.z, 0.85)
            fillColor = SIMD4<Float>(c.x, c.y, c.z, 0.16)
        }

        encoder.setRenderPipelineState(shaders.hoverCursorPipeline)
        var uniforms = HoverCursorUniforms(
            viewportSize: SIMD2<Float>(Float(state.viewSize.width), Float(state.viewSize.height)),
            centerScreen: SIMD2<Float>(Float(hover.viewPosition.x), Float(hover.viewPosition.y)),
            radiiScreen: SIMD2<Float>(rx, ry),
            rotationRad: Float(hover.azimuth + hover.rollAngle),
            isEraser: isEraser,
            zOffset: Float(hover.zOffset),
            ringColor: ringColor,
            fillColor: fillColor
        )
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<HoverCursorUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<HoverCursorUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    // MARK: - Orthographic Projections (Top-Left Page Origin -> Metal NDC)

    private static func makeViewportProjection(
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
        let w = Float(max(tileRect.width, 1))
        let h = Float(max(tileRect.height, 1))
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
