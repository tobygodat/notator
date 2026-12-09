import CNotatorCore
import CoreGraphics
import Foundation
import Metal
import QuartzCore
import UIKit
import os
import simd

/// Demand-driven 3-layer Metal Ink Renderer streaming zero-copy `NotatorInkVertex` buffers
/// straight from Rust `notator-core`:
/// - Layer 1: Paper template + Committed 512x512 LRU Tile Cache (dirty-rect re-rasterized only on change)
/// - Layer 2: Active in-progress stroke layer (highlighter composited behind ink)
/// - Layer 3: Ephemeral predicted tail overlay (cleared every frame) + Scribble-to-Erase terracotta wash +
///            140ms dissolve overlay + Lasso marquee + 120Hz hover cursor & stroke highlight
@MainActor
final class MetalInkRenderer {
    private static let logger = Logger(subsystem: "com.tobygodat.notator", category: "MetalInkRenderer")

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let shaders: InkShaderLibrary
    let tileCache: TileCache

    // Reusable dynamic GPU buffers for zero-allocation 120Hz rendering
    private var tileVertexBuffer: MTLBuffer?
    private var activeVertexBuffer: MTLBuffer?
    private var predictedVertexBuffer: MTLBuffer?
    private var overlayVertexBuffer: MTLBuffer?
    private var lassoPointBuffer: MTLBuffer?

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue()
        else {
            Self.logger.error("Metal device or command queue unavailable.")
            return nil
        }

        do {
            let shaders = try InkShaderLibrary(device: device, pixelFormat: .bgra8Unorm)
            self.device = device
            self.commandQueue = queue
            self.shaders = shaders
            self.tileCache = TileCache(device: device)
        } catch {
            Self.logger.error("Failed to compile Notator Metal shaders: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    struct FrameState {
        var page: PageSummary
        var camera: CanvasCamera
        var viewSize: CGSize
        var contentScale: CGFloat
        var deskColor: SIMD4<Float>
        var bridge: NotatorBridge
        var dissolvingVertices: [DissolvingVertices]
        var hoverState: PencilHoverState
        var toolSettings: ToolSettings
        var currentTime: CFTimeInterval
    }

    /// Renders a single frame into `metalLayer`. Invoked strictly on demand (0% idle GPU).
    func render(into metalLayer: CAMetalLayer, state: FrameState) {
        guard state.viewSize.width > 1, state.viewSize.height > 1 else { return }
        guard let drawable = metalLayer.nextDrawable(),
              let commandBuffer = commandQueue.makeCommandBuffer()
        else { return }
        commandBuffer.label = "Notator.Frame"

        tileCache.beginFrame()

        let pageBounds = CGRect(
            x: 0,
            y: 0,
            width: CGFloat(state.page.widthPoints),
            height: CGFloat(state.page.heightPoints)
        )
        let visiblePage = state.camera.visiblePageRect(viewSize: state.viewSize)
        let visibleClipped = visiblePage.intersection(pageBounds)

        let (lodBucket, tileWorldPts) = TileCache.lodBucket(
            for: state.camera.zoom,
            screenScale: state.contentScale
        )

        var visibleTiles: [CachedTile] = []
        if !visibleClipped.isNull && !visibleClipped.isEmpty {
            let minTX = max(0, Int(floor(visibleClipped.minX / tileWorldPts)))
            let maxTX = Int(floor(max(visibleClipped.maxX - 0.001, 0) / tileWorldPts))
            let minTY = max(0, Int(floor(visibleClipped.minY / tileWorldPts)))
            let maxTY = Int(floor(max(visibleClipped.maxY - 0.001, 0) / tileWorldPts))

            // 1. Update dirty tiles intersecting the visible viewport
            for ty in minTY...maxTY {
                for tx in minTX...maxTX {
                    let tileRect = CGRect(
                        x: CGFloat(tx) * tileWorldPts,
                        y: CGFloat(ty) * tileWorldPts,
                        width: tileWorldPts,
                        height: tileWorldPts
                    )
                    let key = TileKey(
                        pageId: state.page.id,
                        tileX: tx,
                        tileY: ty,
                        lodBucket: lodBucket
                    )
                    guard let tile = tileCache.tile(for: key, pageRect: tileRect) else { continue }
                    if tile.isDirty {
                        rasterizeTile(
                            tile,
                            commandBuffer: commandBuffer,
                            page: state.page,
                            bridge: state.bridge
                        )
                        tile.isDirty = false
                    }
                    visibleTiles.append(tile)
                }
            }
        }

        // 2. Main drawable render pass
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = drawable.texture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(
            red: Double(state.deskColor.x),
            green: Double(state.deskColor.y),
            blue: Double(state.deskColor.z),
            alpha: 1.0
        )

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else {
            return
        }
        encoder.label = "Notator.CompositePass"

        // Layer 1: Blit cached tiles clipped cleanly to paper page bounds
        encoder.setRenderPipelineState(shaders.tileBlitPipeline)
        encoder.setFragmentSamplerState(shaders.tileSampler, index: 0)

        let vw = Float(state.viewSize.width)
        let vh = Float(state.viewSize.height)
        let pageTL = state.camera.pageToScreen(pageBounds.origin)
        let pageBR = state.camera.pageToScreen(CGPoint(x: pageBounds.maxX, y: pageBounds.maxY))
        let scale = state.contentScale
        let sx = max(0, Int(floor(pageTL.x * scale)))
        let sy = max(0, Int(floor(pageTL.y * scale)))
        let ex = min(drawable.texture.width, Int(ceil(pageBR.x * scale)))
        let ey = min(drawable.texture.height, Int(ceil(pageBR.y * scale)))

        if ex > sx && ey > sy {
            encoder.setScissorRect(MTLScissorRect(x: sx, y: sy, width: ex - sx, height: ey - sy))
            for tile in visibleTiles {
                let screenTL = state.camera.pageToScreen(tile.pageRect.origin)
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
                encoder.setFragmentBytes(&blitU, length: MemoryLayout<TileBlitUniforms>.stride, index: 0)
                encoder.setFragmentTexture(tile.texture, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
        }

        // Reset scissor to full viewport for live overlays
        encoder.setScissorRect(MTLScissorRect(x: 0, y: 0, width: drawable.texture.width, height: drawable.texture.height))

        let viewProj = Self.makeViewportProjection(camera: state.camera, viewSize: state.viewSize)
        let zoomF = Float(state.camera.zoom)

        // Dissolving Scribble-to-Erase strokes (140ms ease-out after lift)
        for group in state.dissolvingVertices where !group.vertices.isEmpty {
            let p = group.progress(at: state.currentTime)
            let eased = 1.0 - (1.0 - p) * (1.0 - p)
            let opacity = max(0, 1.0 - eased)
            group.vertices.withUnsafeBufferPointer { buf in
                encodeVertices(
                    buf,
                    isHighlighter: false,
                    encoder: encoder,
                    viewProj: viewProj,
                    page: state.page,
                    zoom: zoomF,
                    opacityScale: opacity,
                    overrideColor: SIMD4<Float>(
                        NotatorTokens.scribbleWashRGBA.x,
                        NotatorTokens.scribbleWashRGBA.y,
                        NotatorTokens.scribbleWashRGBA.z,
                        0.55 * opacity
                    ),
                    reusableBuffer: &overlayVertexBuffer
                )
            }
        }

        // Layer 2: Active in-progress stroke
        let activeIsHL = state.bridge.activeStrokeIsHighlighter()
        state.bridge.withActiveVertices { activeBuf in
            guard !activeBuf.isEmpty else { return }
            encodeVertices(
                activeBuf,
                isHighlighter: activeIsHL,
                encoder: encoder,
                viewProj: viewProj,
                page: state.page,
                zoom: zoomF,
                opacityScale: 1.0,
                overrideColor: .zero,
                reusableBuffer: &activeVertexBuffer
            )
        }

        // Layer 3A: Ephemeral Predicted Tail Overlay (cleared every frame)
        state.bridge.withPredictedVertices { predBuf in
            guard !predBuf.isEmpty else { return }
            encodeVertices(
                predBuf,
                isHighlighter: activeIsHL,
                encoder: encoder,
                viewProj: viewProj,
                page: state.page,
                zoom: zoomF,
                opacityScale: 0.94,
                overrideColor: .zero,
                reusableBuffer: &predictedVertexBuffer
            )
        }

        // Layer 3B: Scribble-to-Erase live terracotta highlight wash (#D97757 @ 35%)
        state.bridge.withScribbleHighlightVertices { scribbleBuf in
            guard !scribbleBuf.isEmpty else { return }
            encodeVertices(
                scribbleBuf,
                isHighlighter: false,
                encoder: encoder,
                viewProj: viewProj,
                page: state.page,
                zoom: zoomF,
                opacityScale: 1.0,
                overrideColor: NotatorTokens.scribbleWashRGBA,
                reusableBuffer: &overlayVertexBuffer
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
                    isHighlighter: false,
                    encoder: encoder,
                    viewProj: viewProj,
                    page: state.page,
                    zoom: zoomF,
                    opacityScale: 1.0,
                    overrideColor: SIMD4<Float>(0xD9 / 255.0, 0x77 / 255.0, 0x57 / 255.0, 0.30),
                    reusableBuffer: &overlayVertexBuffer
                )
            }
        }

        // Layer 3D: Lasso outline / selected bounds marquee
        encodeLassoOverlay(encoder: encoder, viewProj: viewProj, bridge: state.bridge, time: state.currentTime)

        // Layer 3E: 120Hz Apple Pencil Hover Cursor / Tilted Nib Ellipse / Dashed Eraser Ring
        if state.hoverState.isVisible {
            encodeHoverCursor(encoder: encoder, state: state)
        }

        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    // MARK: - Tile Rasterization (Paper + Behind-Ink Highlighters + Ink)

    private func rasterizeTile(
        _ tile: CachedTile,
        commandBuffer: MTLCommandBuffer,
        page: PageSummary,
        bridge: NotatorBridge
    ) {
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = tile.texture
        rpd.colorAttachments[0].loadAction = .dontCare
        rpd.colorAttachments[0].storeAction = .store

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else { return }
        encoder.label = "Notator.TileRaster.\(tile.key.tileX)_\(tile.key.tileY)"

        let pixelsPerPoint = Float(TileCache.tilePixelSize) / Float(max(tile.pageRect.width, 1.0))

        // 1. Procedural vector paper template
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

        let tileProj = Self.makeTileProjection(tileRect: tile.pageRect)
        let queryRect = NotatorRect.from(tile.pageRect.insetBy(dx: -4, dy: -4))

        // 2. Highlighters FIRST (behind ink)
        bridge.withRectVertices(rect: queryRect, pass: NOTATOR_PASS_HIGHLIGHTER) { hlBuf in
            guard !hlBuf.isEmpty else { return }
            encodeVertices(
                hlBuf,
                isHighlighter: true,
                encoder: encoder,
                viewProj: tileProj,
                page: page,
                zoom: pixelsPerPoint,
                opacityScale: 1.0,
                overrideColor: .zero,
                reusableBuffer: &tileVertexBuffer
            )
        }

        // 3. Pen & Graphite Pencil ON TOP of highlighters
        bridge.withRectVertices(rect: queryRect, pass: NOTATOR_PASS_INK) { inkBuf in
            guard !inkBuf.isEmpty else { return }
            encodeVertices(
                inkBuf,
                isHighlighter: false,
                encoder: encoder,
                viewProj: tileProj,
                page: page,
                zoom: pixelsPerPoint,
                opacityScale: 1.0,
                overrideColor: .zero,
                reusableBuffer: &tileVertexBuffer
            )
        }

        encoder.endEncoding()
    }

    private func encodeVertices(
        _ buffer: UnsafeBufferPointer<NotatorInkVertex>,
        isHighlighter: Bool,
        encoder: MTLRenderCommandEncoder,
        viewProj: simd_float4x4,
        page: PageSummary,
        zoom: Float,
        opacityScale: Float,
        overrideColor: SIMD4<Float>,
        reusableBuffer: inout MTLBuffer?
    ) {
        guard let base = buffer.baseAddress, buffer.count >= 3 else { return }
        let byteCount = buffer.count * MemoryLayout<NotatorInkVertex>.stride
        guard let vb = ensureBuffer(&reusableBuffer, minBytes: byteCount) else { return }
        vb.contents().copyMemory(from: base, byteCount: byteCount)

        encoder.setRenderPipelineState(isHighlighter ? shaders.highlighterPipeline : shaders.inkPipeline)

        var uniforms = InkPassUniforms(
            viewProj: viewProj,
            paperSize: SIMD2<Float>(page.widthPoints, page.heightPoints),
            zoomScale: zoom,
            opacityScale: opacityScale,
            overrideColor: overrideColor,
            paperIsDark: page.paperSurface.isDark ? 1 : 0
        )
        encoder.setVertexBuffer(vb, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<InkPassUniforms>.stride, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<InkPassUniforms>.stride, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: buffer.count)
    }

    private func encodeLassoOverlay(
        encoder: MTLRenderCommandEncoder,
        viewProj: simd_float4x4,
        bridge: NotatorBridge,
        time: CFTimeInterval
    ) {
        var pts: [SIMD2<Float>] = []
        bridge.withLassoOutlinePoints { buf in
            pts = buf.map { SIMD2<Float>($0.x, $0.y) }
        }
        if pts.isEmpty, bridge.lassoSelectedCount() > 0 {
            let bounds = bridge.lassoSelectedBounds()
            if !bounds.isEmpty {
                let r = bounds.cgRect.insetBy(dx: -6, dy: -6)
                let minX = Float(r.minX), maxX = Float(r.maxX)
                let minY = Float(r.minY), maxY = Float(r.maxY)
                pts = [
                    SIMD2(minX, minY), SIMD2(maxX, minY),
                    SIMD2(maxX, maxY), SIMD2(minX, maxY),
                    SIMD2(minX, minY),
                ]
            }
        }
        guard pts.count >= 2 else { return }
        let byteCount = pts.count * MemoryLayout<SIMD2<Float>>.stride
        guard let pb = ensureBuffer(&lassoPointBuffer, minBytes: byteCount) else { return }
        pts.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                pb.contents().copyMemory(from: base, byteCount: byteCount)
            }
        }

        encoder.setRenderPipelineState(shaders.lassoLinePipeline)
        var uniforms = LassoUniforms(
            viewProj: viewProj,
            color: SIMD4<Float>(0xD9 / 255.0, 0x77 / 255.0, 0x57 / 255.0, 0.90),
            phase: Float(time * 8.0)
        )
        encoder.setVertexBuffer(pb, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<LassoUniforms>.stride, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<LassoUniforms>.stride, index: 1)
        encoder.drawPrimitives(type: .lineStrip, vertexStart: 0, vertexCount: pts.count)
    }

    private func encodeHoverCursor(encoder: MTLRenderCommandEncoder, state: FrameState) {
        let hover = state.hoverState
        let baseRadius = max(CGFloat(state.toolSettings.activeStrokeWidthPoints) * 0.5 * state.camera.zoom, 3.0)
        let tiltFactor = max(0.28, sin(hover.altitude))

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
            ringColor = state.page.paperSurface.isDark
                ? SIMD4<Float>(0.95, 0.94, 0.91, 0.85)
                : SIMD4<Float>(0.25, 0.24, 0.22, 0.80)
            fillColor = SIMD4<Float>(0.85, 0.47, 0.34, hover.hasHoveredEraseTarget ? 0.22 : 0.06)
        case .highlighter:
            rx = Float(baseRadius * 1.15)
            ry = Float(max(baseRadius * 0.32, 2.5))
            isEraser = 0
            let c = state.toolSettings.resolvedStrokeSIMD(for: state.page.paperSurface)
            ringColor = SIMD4<Float>(c.x, c.y, c.z, 0.9)
            fillColor = SIMD4<Float>(c.x, c.y, c.z, 0.28)
        case .pen where state.toolSettings.penTip == .fountain:
            rx = Float(max(baseRadius * 1.25, 3.5))
            ry = Float(max(baseRadius * 0.45 * tiltFactor, 2.0))
            isEraser = 0
            let c = state.toolSettings.resolvedStrokeSIMD(for: state.page.paperSurface)
            ringColor = SIMD4<Float>(c.x, c.y, c.z, 0.88)
            fillColor = SIMD4<Float>(c.x, c.y, c.z, 0.18)
        case .pencil:
            let shadingStretch = state.toolSettings.pencilTiltToShade ? (1.0 + (1.0 - tiltFactor) * 1.4) : 1.0
            rx = Float(max(baseRadius * shadingStretch, 3.0))
            ry = Float(max(baseRadius, 3.0))
            isEraser = 0
            let c = state.toolSettings.resolvedStrokeSIMD(for: state.page.paperSurface)
            ringColor = SIMD4<Float>(c.x, c.y, c.z, 0.85)
            fillColor = SIMD4<Float>(c.x, c.y, c.z, 0.14)
        default:
            rx = Float(baseRadius)
            ry = Float(baseRadius)
            isEraser = 0
            let c = state.toolSettings.resolvedStrokeSIMD(for: state.page.paperSurface)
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

    private func ensureBuffer(_ existing: inout MTLBuffer?, minBytes: Int) -> MTLBuffer? {
        if let buf = existing, buf.length >= minBytes {
            return buf
        }
        let allocSize = max(minBytes, 32 * 1024)
        let nextPow2 = max(allocSize, (existing?.length ?? 0) * 2)
        let buf = device.makeBuffer(length: nextPow2, options: .storageModeShared)
        existing = buf
        return buf
    }

    // MARK: - Orthographic Projections (Top-Left Page Origin -> Metal NDC)

    private static func makeViewportProjection(camera: CanvasCamera, viewSize: CGSize) -> simd_float4x4 {
        let w = Float(max(viewSize.width, 1))
        let h = Float(max(viewSize.height, 1))
        let z = Float(camera.zoom)
        let ox = Float(camera.offset.x)
        let oy = Float(camera.offset.y)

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
