import CNotatorCore
import CoreGraphics
import Foundation
import Metal
import QuartzCore
import UIKit
import XCTest
@testable import NotatorApp

@MainActor
final class PDFRendererRegressionTests: XCTestCase {
    private struct RGBA8: Equatable {
        let r: UInt8
        let g: UInt8
        let b: UInt8
        let a: UInt8

        func maxChannelDelta(from other: RGBA8) -> Int {
            max(
                abs(Int(r) - Int(other.r)),
                max(abs(Int(g) - Int(other.g)), abs(Int(b) - Int(other.b)))
            )
        }
    }

    #if NOTATOR_PEN_PREVIEW
    func testPenPreviewRejectsStaleInputAndDetachesWithPendingWork() throws {
        let fixture = try makeFixture(device: requireMetalDevice())
        defer { fixture.cleanup() }
        let canvas = UIView(frame: CGRect(x: 0, y: 0, width: 512, height: 512))
        let preview = try XCTUnwrap(PenTipPreview(canvas: canvas, renderer: fixture.renderer))
        let point = CGPoint(x: 100, y: 100)
        let layer = try XCTUnwrap(canvas.layer.sublayers?.first as? CAMetalLayer)
        preview.begin(at: point, timestamp: 1)
        XCTAssertTrue(layer.isHidden)
        let camera = CanvasCamera(offset: .zero, zoom: 1)
        preview.prepare(camera: camera, page: fixture.page0, origin: .zero, recorder: nil)
        for (time, arrival) in [(1.01, 1.017), (1.009, 1.019), (1.03, 1.02)] {
            preview.draw(
                at: point, contact: .init(point: [100, 100], time: time, force: 0.5),
                arrival: arrival, camera: camera, page: fixture.page0,
                origin: .zero, predict: true
            )
        }
        XCTAssertEqual(preview.sampleTime, 1.01)
        XCTAssertEqual(preview.arrivalTime, 1.017)
        preview.finishDispatch()
        preview.prepare(camera: camera, page: fixture.page0, origin: .zero, recorder: nil)
        preview.end()
        XCTAssertFalse(preview.isActive)
        XCTAssertTrue(layer.isHidden)
        XCTAssertEqual(preview.arrivalTime, 0)
        preview.begin(at: point, timestamp: 2)
        preview.prepare(camera: camera, page: fixture.page0, origin: .zero, recorder: nil)
        preview.detach()
        XCTAssertNil(layer.superlayer)
        // Detach stops acquisition, giving a deterministic miss with no GPU contention.
        preview.begin(at: point, timestamp: 3)
        layer.isHidden = false
        let recorder = PencilLatencyRecorder(requestedInputMode: .uiUpdateLinkLowLatency, activeFrameLoopLabel: "test")
        preview.prepare(camera: camera, page: fixture.page0, origin: .zero, recorder: recorder)
        XCTAssertTrue(layer.isHidden)
        preview.end()
    }
    #endif

    func testShadowBandsCoverEdgesOnceAndSkipOpaqueInterior() {
        var shadow = PaperShadowUniforms(
            viewportSize: [100, 100], pageOriginScreen: [10.25, 10.25], pageSizeScreen: [80, 80],
            shadowColor: .zero, borderColor: .zero, shadowRadius: 22, shadowOffsetY: 4,
            cornerRadius: 0, borderWidth: 1
        )
        func bands() -> [CGRect] {
            var result: [CGRect] = []
            shadow.forEachShadowBand(width: 200, height: 200) { band in
                result.append(CGRect(x: band.x, y: band.y, width: band.width, height: band.height))
            }
            return result
        }
        let viewport = CGRect(x: 0, y: 0, width: 200, height: 200)
        let edges = bands()
        XCTAssertEqual(edges.count, 4)
        for (index, edge) in edges.enumerated() {
            XCTAssertTrue(viewport.contains(edge))
            XCTAssertFalse(edge.isEmpty)
            XCTAssertFalse(edge.contains(CGPoint(x: 100, y: 100)))
            for other in edges.prefix(index) {
                XCTAssertFalse(other.intersects(edge))
            }
        }
        for point in [CGPoint(x: 21, y: 100), CGPoint(x: 180, y: 100),
                      CGPoint(x: 100, y: 21), CGPoint(x: 100, y: 180)] {
            XCTAssertTrue(edges.contains { $0.contains(point) })
        }
        shadow.pageOriginScreen = [-50, -50]
        shadow.pageSizeScreen = [200, 200]
        XCTAssertTrue(bands().isEmpty)
        shadow.pageOriginScreen = [10, 10]
        shadow.pageSizeScreen = [5, 5]
        XCTAssertEqual(bands(), [viewport])
    }

    func testLongPageStackFindsVisibleRowsAndKeepsGapTiesOnPreviousPage() throws {
        let fixture = try makeFixture(device: requireMetalDevice())
        defer { fixture.cleanup() }
        let layouts = (0..<2000).map { index in
            PageLayoutFrame(page: fixture.page0, docFrame: CGRect(
                x: 0, y: index * 816, width: 612, height: 792
            ), index: index)
        }
        XCTAssertEqual(layouts.nearestPageIndex(toY: -120), 0)
        XCTAssertEqual(layouts.firstPageEnding(atOrAfter: 792), 0)
        XCTAssertEqual(layouts.nearestPageIndex(toY: 804), 0)
        XCTAssertEqual(layouts.nearestPageIndex(toY: 805), 1)
        XCTAssertEqual(layouts.firstPageEnding(atOrAfter: 816 * 1700 + 100), 1700)
        XCTAssertEqual(layouts.nearestPageIndex(toY: 816 * 3000), 1999)
        XCTAssertEqual(layouts.firstPageEnding(atOrAfter: 816 * 3000), layouts.endIndex)
    }

    func testBusyGPUDefersCanvasWithoutConsumingTheNextDrawable() async throws {
        let device = try requireMetalDevice()
        let fixture = try makeFixture(device: device)
        defer { fixture.cleanup() }
        let renderer = fixture.renderer
        let event = try XCTUnwrap(device.makeSharedEvent())
        let blocker = try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
        let frame = makeFrameState(page: fixture.page0, bridge: fixture.bridge)
        let layer = CAMetalLayer()
        var acquisitions = 0
        blocker.encodeWaitForEvent(event, value: 1)
        blocker.commit()
        defer { event.signaledValue = 1 }
        // Safety release if a regression reintroduces a blocking main-thread wait.
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { event.signaledValue = 1 }
        for id in 0..<3 {
            let result = renderer.render(into: layer, acquireDrawable: {
                acquisitions += 1
                return nil
            }, state: frame)
            XCTAssertEqual(result.deferredForGPU, id == 2)
        }
        XCTAssertEqual(acquisitions, 2)
        event.signaledValue = 1
        let target = makeOffscreenTexture(device: device, width: 612, height: 792)
        let recovered = renderer.renderOffscreen(into: target, state: frame)
        XCTAssertFalse(recovered.deferredForGPU)
    }

    func testPaperChangeRefreshesAllTilesWhenInterruptedBeforePresentation() throws {
        let device = try requireMetalDevice()
        let fixture = try makeFixture(device: device)
        defer { fixture.cleanup() }
        let renderer = fixture.renderer
        var paper = fixture.page0
        paper.pdfAssetId = nil
        paper.pdfPageIndex = nil
        paper.template = .blank
        paper.paperSurface = .warmAlabaster
        let target = makeOffscreenTexture(device: device, width: 1224, height: 1584)
        var state = makeFrameState(page: paper, bridge: fixture.bridge)
        state.contentScale = 2
        renderer.renderOffscreen(into: target, state: state)
        XCTAssertGreaterThan(readPixel(target, x: 1190, y: 1550).r, 240)

        // The first frame after a touch may have no reveal mask left to hide old tiles.
        state.page.paperSurface = .warmCharcoalDark
        renderer.tileCache.invalidatePage(paper.id, requiresImmediateRefresh: true)
        let frame = renderer.renderOffscreen(into: target, state: state)
        XCTAssertGreaterThan(frame.dirtyTileCount, 2)
        XCTAssertFalse(frame.hasRemainingDirtyTiles)
        for y in [30, 600, 1100, 1550] {
            for x in [30, 600, 1190] {
                XCTAssertLessThan(readPixel(target, x: x, y: y).r, 40)
            }
        }
    }

    func testPaperRevealPreservesRetinaHandwritingOutsideTheBloom() throws {
        let device = try requireMetalDevice()
        let fixture = try makeFixture(device: device)
        defer { fixture.cleanup() }
        let renderer = fixture.renderer
        let bridge = fixture.bridge
        var paper = fixture.page0
        paper.pdfAssetId = nil
        paper.pdfPageIndex = nil
        paper.template = .ruledStandard
        paper.paperSurface = .warmAlabaster
        bridge.setBrush(ToolSettings().toCBrushConfig(for: paper.paperSurface))
        for stroke in HandwritingReplay().strokes {
            _ = bridge.strokeBegin(stroke.samples[0])
            _ = bridge.strokeAppend(Array(stroke.samples.dropFirst()))
            _ = bridge.strokeEnd()
        }
        let width = 1224, height = 1584
        let target = makeOffscreenTexture(device: device, width: width, height: height)
        var state = makeFrameState(page: paper, bridge: bridge)
        state.contentScale = 2
        renderer.renderOffscreen(into: target, state: state)
        func fineDetail() -> [RGBA8] {
            stride(from: 880, through: 1160, by: 2).map { readPixel(target, x: 320, y: $0) }
        }
        let original = fineDetail()
        XCTAssertTrue(original.contains { $0.r < 100 })
        let capture = try XCTUnwrap(renderer.capturePaper(in: state, pages: [paper.id],
                                                        destination: .warmCharcoalDark, reduceMotion: false))
        XCTAssertEqual(NotatorTokens.Motion.paperBloom, 0.84, accuracy: 0.001)
        XCTAssertEqual(capture.progress(at: capture.started + NotatorTokens.Motion.paperBloom / 2), 0.5, accuracy: 0.01)
        XCTAssertEqual(capture.previous.width, width)
        XCTAssertEqual(capture.previous.height, height)
        state.paperReveal = capture
        state.page.paperSurface = .warmCharcoalDark
        renderer.tileCache.invalidatePage(paper.id)
        for frame in [0, 7, 30, Int(ceil(NotatorTokens.Motion.paperBloom * 60))] {
            state.currentTime = capture.started + Double(frame) / 60
            let metrics = renderer.renderOffscreen(into: target, state: state)
            if frame > 0 { XCTAssertEqual(metrics.dirtyTileCount, 0) }
            if frame == 7 {
                let differences = zip(original, fineDetail()).map { $0.maxChannelDelta(from: $1) }
                XCTAssertLessThanOrEqual(try XCTUnwrap(differences.max()), 1)
            }
            guard frame == 30 else { continue }
            let context = try XCTUnwrap(CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            ))
            target.getBytes(try XCTUnwrap(context.data), bytesPerRow: width * 4,
                            from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            let proof = XCTAttachment(image: UIImage(cgImage: try XCTUnwrap(context.makeImage())))
            proof.name = "Paper-\(frame)"
            proof.lifetime = .keepAlways
            add(proof)
        }
    }

    func testPaperRevealMovesAsOneSheetAndRetargetsWithoutFlashing() async throws {
        let device = try requireMetalDevice()
        let fixture = try makeFixture(device: device)
        defer { fixture.cleanup() }
        let renderer = fixture.renderer
        let target = makeOffscreenTexture(device: device, width: 640, height: 800)
        var page = fixture.page0
        _ = try await loadBaseTexture(page: page, renderer: renderer)
        var state = makeFrameState(page: page, viewSize: CGSize(width: 640, height: 800), bridge: fixture.bridge)
        renderer.renderOffscreen(into: target, state: state)
        let oldDesk = readPixel(target, x: 630, y: 420)
        func red(_ y: Int) -> UInt8 { readPixel(target, x: 370, y: y).r }
        XCTAssertGreaterThan(red(120), 248)
        let first = try XCTUnwrap(renderer.capturePaper(in: state, pages: [page.id],
                                                        destination: .warmCharcoalDark, reduceMotion: false))
        page.paperSurface = .warmCharcoalDark
        state.page = page
        state.paperReveal = first
        renderer.tileCache.invalidatePage(page.id)
        renderer.renderOffscreen(into: target, state: state)
        XCTAssertGreaterThan(red(120), 248)
        state.currentTime += NotatorTokens.Motion.paperBloom / 2
        let mid = renderer.renderOffscreen(into: target, state: state)
        XCTAssertEqual(mid.dirtyTileCount, 0)
        XCTAssertLessThan(red(120), 40)
        XCTAssertGreaterThan(readPixel(target, x: 160, y: 125).r, 245, "PDF text must invert with its paper")
        XCTAssertGreaterThan(red(690), 248)
        XCTAssertEqual(readPixel(target, x: 630, y: 420), oldDesk)
        // A second choice must preserve the whole composite, including the feathered edge.
        let points = stride(from: 1, to: 792, by: 9).flatMap { y in
            stride(from: 1, to: 612, by: 9).map { x in (x, y) }
        }
        let front = points.map { readPixel(target, x: $0.0, y: $0.1) }
        XCTAssertGreaterThan(front.filter { $0.r < 80 }.count, points.count / 5)
        XCTAssertGreaterThan(front.filter { $0.r > 210 }.count, points.count / 5)

        let next = try XCTUnwrap(renderer.capturePaper(in: state, pages: [page.id],
                                                       destination: .sepia, reduceMotion: false))
        state.paperReveal = next
        state.page.paperSurface = .sepia
        renderer.tileCache.invalidatePage(page.id)
        renderer.renderOffscreen(into: target, state: state)
        let delta = zip(points, front).map { point, pixel in
            readPixel(target, x: point.0, y: point.1).maxChannelDelta(from: pixel)
        }
        XCTAssertLessThanOrEqual(try XCTUnwrap(delta.max()), 2)
        state.currentTime += NotatorTokens.Motion.paperBloom
        renderer.renderOffscreen(into: target, state: state)
        XCTAssertEqual(Int(red(120)), 242, accuracy: 2)
        XCTAssertEqual(red(120), red(690))

        state.paperReveal = try XCTUnwrap(renderer.capturePaper(in: state, pages: [page.id],
                                                               destination: .warmCharcoalDark, reduceMotion: true))
        state.page.paperSurface = .warmCharcoalDark
        state.currentTime += 0.07
        renderer.renderOffscreen(into: target, state: state)
        XCTAssertEqual(Int(red(120)), 136, accuracy: 3)
        XCTAssertEqual(red(120), red(690))
    }

    func testPaperBloomCrossesVisibleStackOnceAndLeavesGutterUntouched() throws {
        let device = try requireMetalDevice()
        let fixture = try makeFixture(device: device)
        defer { fixture.cleanup() }
        let renderer = fixture.renderer
        let target = makeOffscreenTexture(device: device, width: 612, height: 840)
        var pages = [fixture.page0, PageSummary(id: "next", notebookId: fixture.notebookId, pageIndex: 1)]
        for i in pages.indices {
            pages[i].pdfAssetId = nil
            pages[i].pdfPageIndex = nil
            pages[i].template = .blank
            pages[i].paperSurface = .warmAlabaster
        }
        func layouts() -> [PageLayoutFrame] {
            pages.indices.map { i in
                PageLayoutFrame(page: pages[i], docFrame: CGRect(x: 0, y: i * 816, width: 612, height: 792), index: i)
            }
        }
        var state = makeFrameState(page: pages[0], camera: CanvasCamera(offset: CGPoint(x: 0, y: -384)),
                                   viewSize: CGSize(width: 612, height: 840), bridge: fixture.bridge)
        state.pageLayouts = layouts()
        renderer.renderOffscreen(into: target, state: state)
        func pixel(_ y: Int) -> RGBA8 { readPixel(target, x: 282, y: y) }
        let gutter = pixel(420)
        let capture = try XCTUnwrap(renderer.capturePaper(in: state, pages: Set(pages.map(\.id)),
                                                        destination: .warmCharcoalDark, reduceMotion: false))
        for i in pages.indices {
            pages[i].paperSurface = .warmCharcoalDark
            renderer.tileCache.invalidatePage(pages[i].id, requiresImmediateRefresh: true)
        }
        state.page = pages[0]
        state.pageLayouts = layouts()
        state.paperReveal = capture
        state.currentTime = capture.started + NotatorTokens.Motion.paperBloom * 0.22
        renderer.renderOffscreen(into: target, state: state)
        XCTAssertLessThan(pixel(225).r, 40)
        XCTAssertGreaterThan(pixel(540).r, 240, "The lower page must not spawn a second bloom")
        XCTAssertEqual(pixel(420), gutter)
        state.currentTime = capture.started + NotatorTokens.Motion.paperBloom * 0.65
        renderer.renderOffscreen(into: target, state: state)
        XCTAssertLessThan(pixel(540).r, 40)
        XCTAssertEqual(pixel(420), gutter)
    }

    // MARK: - Cold vs Warm Edit PDF Rasterization & Blend Tests

    func testGridOnOpaquePDFKeepsTextAndSpansMarginWithoutRerasterizing() async throws {
        let device = try requireMetalDevice()
        let fixture = try makeFixture(device: device)
        defer { fixture.cleanup() }
        var page = fixture.page0
        page.rightMarginPoints = 100
        let target = makeOffscreenTexture(device: device, width: 712, height: 792)
        let base = try await loadBaseTexture(page: page, renderer: fixture.renderer)
        for surface in NotatorTokens.PaperSurface.allCases {
            page.paperSurface = surface
            page.template = .grid
            let state = makeFrameState(page: page, viewSize: CGSize(width: 712, height: 792), bridge: fixture.bridge)
            fixture.renderer.renderOffscreen(into: target, state: state)
            for x in [350, 650] {
                let values = (300...320).map { Int(readPixel(target, x: x, y: $0).r) }
                XCTAssertGreaterThan(try XCTUnwrap(values.max()) - XCTUnwrap(values.min()), 7, "Grid at x=\(x)")
            }
            let mark = readPixel(target, x: 160, y: 125)
            XCTAssertTrue(surface.isDark ? mark.r > 250 : mark.r < 5)
            XCTAssertTrue(fixture.renderer.pdfTextureCache.baseTexture(for: page, priority: 0) === base)
        }
        page.paperSurface = .purePaper
        page.template = .blank
        fixture.renderer.renderOffscreen(into: target, state: makeFrameState(page: page, bridge: fixture.bridge))
        XCTAssertGreaterThan(readPixel(target, x: 350, y: 311).r, 250)
        XCTAssertEqual(fixture.pdfStore.tileRasterizationCount, 0)
    }

    func testWarmPDFEditsNeverRerasterizePDFAndPreserveOpticalMultiplyBlend() async throws {
        let device = try requireMetalDevice()
        let fixture = try makeFixture(device: device)
        defer { fixture.cleanup() }

        let targetTex = makeOffscreenTexture(device: device, width: 612, height: 792)

        let base = try await loadBaseTexture(page: fixture.page0, renderer: fixture.renderer)
        fixture.renderer.renderOffscreen(
            into: targetTex,
            state: makeFrameState(page: fixture.page0, bridge: fixture.bridge)
        )
        XCTAssertEqual(fixture.renderer.tileCache.tileCount, 0)
        XCTAssertEqual(fixture.renderer.pdfTextureCache.currentMemoryBytes, base.byteCost)
        XCTAssertEqual(fixture.pdfStore.tileRasterizationCount, 0)

        // Verify cold PDF pixels: white paper, pure black bar, red TL, blue BR.
        let whitePx = readPixel(targetTex, x: 350, y: 125)
        let blackBarPx = readPixel(targetTex, x: 160, y: 125)
        XCTAssertGreaterThan(whitePx.r, 250)
        XCTAssertLessThan(blackBarPx.r, 5)
        XCTAssertLessThan(blackBarPx.g, 5)
        XCTAssertLessThan(blackBarPx.b, 5)

        // 3. Warm Pen write -> 0 PDF rasterizations, only touched tile allocates composite.
        var penSettings = ToolSettings()
        penSettings.activeTool = .pen
        penSettings.penTip = .fineliner
        penSettings.penInkSwatchIndex = 1 // Terracotta #C96442
        penSettings.penSizePresetsMm = [2.5, 2.5, 2.5]
        penSettings.penQuickSizeSlot = 1
        fixture.bridge.setBrush(penSettings.toCBrushConfig(for: .purePaper))
        let penDirty = drawStroke(
            bridge: fixture.bridge,
            points: [(280, 125), (320, 125), (360, 125), (400, 125)],
            tStart: 1.0
        )
        fixture.renderer.tileCache.invalidate(
            pageId: fixture.page0.id,
            dirtyPageRect: penDirty.cgRect.insetBy(dx: -8, dy: -8)
        )
        let penMetrics = fixture.renderer.renderOffscreen(
            into: targetTex,
            state: makeFrameState(page: fixture.page0, bridge: fixture.bridge, toolSettings: penSettings)
        )
        XCTAssertEqual(fixture.pdfStore.tileRasterizationCount, 0)
        XCTAssertTrue(fixture.renderer.pdfTextureCache.baseTexture(for: fixture.page0, priority: 0) === base)
        XCTAssertEqual(penMetrics.dirtyTileCount, 1)
        XCTAssertEqual(fixture.renderer.tileCache.tileCount, 1)
        XCTAssertGreaterThan(penMetrics.annotationQueries, 1)
        let repeated = fixture.renderer.renderOffscreen(
            into: targetTex,
            state: makeFrameState(page: fixture.page0, bridge: fixture.bridge, toolSettings: penSettings)
        )
        XCTAssertEqual(repeated.annotationQueries, 0)
        XCTAssertEqual(repeated.dirtyTileCount, 0)

        // 4. Warm overlapping Yellow Highlighters -> 0 PDF rasterizations, non-compounding + black text preserved.
        var hlSettings = ToolSettings()
        hlSettings.activeTool = .highlighter
        hlSettings.selectedHighlighterIndex = 0 // Warm Sun #F4D35E
        hlSettings.highlighterOpacity = 0.32
        hlSettings.highlighterSizePresetsMm = [8.0, 8.0, 8.0]
        hlSettings.highlighterQuickSizeSlot = 1
        fixture.bridge.setBrush(hlSettings.toCBrushConfig(for: .purePaper))

        let hlDirty1 = drawStroke(
            bridge: fixture.bridge,
            points: [(90, 125), (160, 125), (255, 125), (340, 125)],
            tStart: 2.0
        )
        fixture.renderer.tileCache.invalidate(
            pageId: fixture.page0.id,
            dirtyPageRect: hlDirty1.cgRect.insetBy(dx: -8, dy: -8)
        )
        _ = fixture.renderer.renderOffscreen(
            into: targetTex,
            state: makeFrameState(page: fixture.page0, bridge: fixture.bridge, toolSettings: hlSettings)
        )
        XCTAssertEqual(fixture.pdfStore.tileRasterizationCount, 0)
        XCTAssertTrue(fixture.renderer.pdfTextureCache.baseTexture(for: fixture.page0, priority: 0) === base)
        let singleHLWhite = readPixel(targetTex, x: 255, y: 125)
        let singleHLBlack = readPixel(targetTex, x: 160, y: 125)
        XCTAssertLessThanOrEqual(singleHLBlack.r, 4)
        XCTAssertLessThanOrEqual(singleHLBlack.g, 4)
        XCTAssertLessThanOrEqual(singleHLBlack.b, 4)
        XCTAssertGreaterThan(singleHLWhite.r, 240)
        XCTAssertLessThan(singleHLWhite.b, 215)

        // Second overlapping highlighter stroke over same region must NOT self-darken.
        let hlDirty2 = drawStroke(
            bridge: fixture.bridge,
            points: [(90, 125), (160, 125), (255, 125), (340, 125)],
            tStart: 3.0
        )
        fixture.renderer.tileCache.invalidate(
            pageId: fixture.page0.id,
            dirtyPageRect: hlDirty2.cgRect.insetBy(dx: -8, dy: -8)
        )
        _ = fixture.renderer.renderOffscreen(
            into: targetTex,
            state: makeFrameState(page: fixture.page0, bridge: fixture.bridge, toolSettings: hlSettings)
        )
        XCTAssertEqual(fixture.pdfStore.tileRasterizationCount, 0)
        XCTAssertTrue(fixture.renderer.pdfTextureCache.baseTexture(for: fixture.page0, priority: 0) === base)
        let doubleHLWhite = readPixel(targetTex, x: 255, y: 125)
        let doubleHLBlack = readPixel(targetTex, x: 160, y: 125)
        XCTAssertLessThanOrEqual(doubleHLWhite.maxChannelDelta(from: singleHLWhite), 2)
        XCTAssertLessThanOrEqual(doubleHLBlack.r, 4)

        // 5. Warm Precision Erase -> 0 PDF rasterizations.
        var eraserSettings = ToolSettings()
        eraserSettings.activeTool = .eraser
        eraserSettings.eraserMode = .precision
        eraserSettings.eraserSizePresetsMm = [5.0, 5.0, 5.0]
        fixture.bridge.setBrush(eraserSettings.toCBrushConfig(for: .purePaper))
        let eraseDirty = drawStroke(bridge: fixture.bridge, points: [(355, 115), (365, 135)], tStart: 4.0)
        fixture.renderer.tileCache.invalidate(
            pageId: fixture.page0.id,
            dirtyPageRect: eraseDirty.cgRect.insetBy(dx: -8, dy: -8)
        )
        _ = fixture.renderer.renderOffscreen(
            into: targetTex,
            state: makeFrameState(page: fixture.page0, bridge: fixture.bridge, toolSettings: eraserSettings)
        )
        XCTAssertEqual(fixture.pdfStore.tileRasterizationCount, 0)
        XCTAssertTrue(fixture.renderer.pdfTextureCache.baseTexture(for: fixture.page0, priority: 0) === base)

        // 6. Warm Lasso edit -> 0 PDF rasterizations.
        var lassoSettings = ToolSettings()
        lassoSettings.activeTool = .lasso
        fixture.bridge.setBrush(lassoSettings.toCBrushConfig(for: .purePaper))
        _ = drawStroke(
            bridge: fixture.bridge,
            points: [(260, 90), (420, 90), (420, 160), (260, 160), (260, 90)],
            tStart: 5.0
        )
        if fixture.bridge.lassoSelectedCount() > 0 {
            _ = fixture.bridge.lassoTranslate(dx: 10, dy: 6)
            _ = fixture.bridge.lassoCommitTransform()
            fixture.bridge.lassoClear()
        }
        fixture.renderer.tileCache.invalidatePage(fixture.page0.id)
        _ = fixture.renderer.renderOffscreen(
            into: targetTex,
            state: makeFrameState(page: fixture.page0, bridge: fixture.bridge)
        )
        XCTAssertEqual(fixture.pdfStore.tileRasterizationCount, 0)
        XCTAssertTrue(fixture.renderer.pdfTextureCache.baseTexture(for: fixture.page0, priority: 0) === base)

        // 7. A paper edit reuses the warm PDF, including on opaque white source pages.
        var darkAppearancePage = fixture.page0
        darkAppearancePage.paperSurface = .warmCharcoalDark
        darkAppearancePage.template = .grid
        fixture.renderer.tileCache.invalidatePage(darkAppearancePage.id)
        _ = fixture.renderer.renderOffscreen(
            into: targetTex,
            state: makeFrameState(page: darkAppearancePage, bridge: fixture.bridge, isDarkAppearance: true)
        )
        XCTAssertEqual(fixture.pdfStore.tileRasterizationCount, 0)
        XCTAssertTrue(fixture.renderer.pdfTextureCache.baseTexture(for: fixture.page0, priority: 0) === base)
        let pdfBgInDark = readPixel(targetTex, x: 450, y: 400)
        XCTAssertLessThan(pdfBgInDark.r, 45)
        XCTAssertGreaterThan(readPixel(targetTex, x: 160, y: 125).r, 245)

        // 8. Warm Undo all the way to empty + Redo -> 0 PDF rasterizations & composite tiles reclaimed.
        var undoCount = 0
        while fixture.bridge.canUndo() && undoCount < 12 {
            _ = fixture.bridge.undo()
            fixture.renderer.tileCache.invalidatePage(fixture.page0.id)
            _ = fixture.renderer.renderOffscreen(
                into: targetTex,
                state: makeFrameState(page: fixture.page0, bridge: fixture.bridge)
            )
            undoCount += 1
        }
        XCTAssertGreaterThanOrEqual(undoCount, 3)
        XCTAssertEqual(fixture.pdfStore.tileRasterizationCount, 0)
        XCTAssertTrue(fixture.renderer.pdfTextureCache.baseTexture(for: fixture.page0, priority: 0) === base)
        XCTAssertEqual(fixture.renderer.tileCache.tileCount, 0)

        var redoCount = 0
        while fixture.bridge.canRedo() && redoCount < 12 {
            _ = fixture.bridge.redo()
            fixture.renderer.tileCache.invalidatePage(fixture.page0.id)
            _ = fixture.renderer.renderOffscreen(
                into: targetTex,
                state: makeFrameState(page: fixture.page0, bridge: fixture.bridge)
            )
            redoCount += 1
        }
        XCTAssertEqual(redoCount, undoCount)
        XCTAssertEqual(fixture.pdfStore.tileRasterizationCount, 0)
        XCTAssertTrue(fixture.renderer.pdfTextureCache.baseTexture(for: fixture.page0, priority: 0) === base)
    }

    // MARK: - Live vs Committed Highlighting of Already-Inked Text & PDF Text

    func testLiveHighlightingMatchesCommittedAppearanceOnPDFAndDarkPaper() async throws {
        let device = try requireMetalDevice()
        let fixture = try makeFixture(device: device)
        defer { fixture.cleanup() }

        let targetTex = makeOffscreenTexture(device: device, width: 612, height: 792)
        let liveTex = makeOffscreenTexture(device: device, width: 612, height: 792)
        let committedTex = makeOffscreenTexture(device: device, width: 612, height: 792)

        let base = try await loadBaseTexture(page: fixture.page0, renderer: fixture.renderer)
        // Commit a Terracotta pen stroke on PDF page 0
        var penSettings = ToolSettings()
        penSettings.activeTool = .pen
        penSettings.penTip = .fineliner
        penSettings.penInkSwatchIndex = 1 // Terracotta
        penSettings.penSizePresetsMm = [2.5, 2.5, 2.5]
        penSettings.penQuickSizeSlot = 1
        fixture.bridge.setBrush(penSettings.toCBrushConfig(for: .purePaper))
        let inkDirty = drawStroke(bridge: fixture.bridge, points: [(280, 125), (340, 125), (400, 125)], tStart: 1.0)
        fixture.renderer.tileCache.invalidate(
            pageId: fixture.page0.id,
            dirtyPageRect: inkDirty.cgRect.insetBy(dx: -8, dy: -8)
        )
        _ = fixture.renderer.renderOffscreen(into: targetTex, state: makeFrameState(page: fixture.page0, bridge: fixture.bridge))
        let terracottaBaseline = readPixel(targetTex, x: 340, y: 125)

        // Begin LIVE highlighter over black PDF bar (x=160), white PDF (x=255), and Terracotta ink (x=340)
        var hlSettings = ToolSettings()
        hlSettings.activeTool = .highlighter
        hlSettings.selectedHighlighterIndex = 0
        hlSettings.highlighterOpacity = 0.32
        hlSettings.highlighterSizePresetsMm = [8.0, 8.0, 8.0]
        hlSettings.highlighterQuickSizeSlot = 1
        fixture.bridge.setBrush(hlSettings.toCBrushConfig(for: .purePaper))
        _ = drawStroke(
            bridge: fixture.bridge,
            points: [(90, 125), (160, 125), (255, 125), (340, 125), (390, 125)],
            tStart: 2.0,
            commit: false
        )
        XCTAssertTrue(fixture.bridge.activeStrokeIsHighlighter())

        _ = fixture.renderer.renderOffscreen(
            into: liveTex,
            state: makeFrameState(page: fixture.page0, bridge: fixture.bridge, toolSettings: hlSettings)
        )
        let liveBlackBar = readPixel(liveTex, x: 160, y: 125)
        let liveWhiteHL = readPixel(liveTex, x: 255, y: 125)
        let liveTerracotta = readPixel(liveTex, x: 340, y: 125)

        var charcoal = fixture.page0
        charcoal.paperSurface = .warmCharcoalDark
        let darkState = makeFrameState(page: charcoal, bridge: fixture.bridge, toolSettings: hlSettings)
        fixture.renderer.renderOffscreen(into: liveTex, state: darkState)
        let liveText = readPixel(liveTex, x: 160, y: 125)
        XCTAssertGreaterThan(min(liveText.r, liveText.g, liveText.b), 250)

        let hlDirty = fixture.bridge.strokeEnd().dirty_rect
        fixture.renderer.tileCache.invalidate(
            pageId: fixture.page0.id,
            dirtyPageRect: hlDirty.cgRect.insetBy(dx: -8, dy: -8)
        )
        _ = fixture.renderer.renderOffscreen(
            into: committedTex,
            state: makeFrameState(page: fixture.page0, bridge: fixture.bridge, toolSettings: hlSettings)
        )
        XCTAssertEqual(fixture.pdfStore.tileRasterizationCount, 0)
        XCTAssertTrue(fixture.renderer.pdfTextureCache.baseTexture(for: fixture.page0, priority: 0) === base)

        let committedBlackBar = readPixel(committedTex, x: 160, y: 125)
        let committedWhiteHL = readPixel(committedTex, x: 255, y: 125)
        let committedTerracotta = readPixel(committedTex, x: 340, y: 125)

        XCTAssertLessThanOrEqual(liveBlackBar.r, 4)
        XCTAssertLessThanOrEqual(liveBlackBar.g, 4)
        XCTAssertLessThanOrEqual(liveBlackBar.b, 4)
        XCTAssertLessThanOrEqual(liveBlackBar.maxChannelDelta(from: committedBlackBar), 2)
        XCTAssertLessThanOrEqual(liveWhiteHL.maxChannelDelta(from: committedWhiteHL), 3)
        XCTAssertLessThanOrEqual(liveTerracotta.maxChannelDelta(from: committedTerracotta), 3)
        XCTAssertLessThanOrEqual(liveTerracotta.maxChannelDelta(from: terracottaBaseline), 3)

        fixture.renderer.renderOffscreen(into: committedTex, state: darkState)
        let highlightedText = readPixel(committedTex, x: 160, y: 125)
        XCTAssertGreaterThan(min(highlightedText.r, highlightedText.g, highlightedText.b), 250)

        // Dark Charcoal procedural paper with Warm Ivory ink + live Yellow highlighter
        let darkPageId = try XCTUnwrap(fixture.bridge.addPage(
            notebookId: fixture.notebookId,
            surface: .warmCharcoalDark,
            template: .blank,
            widthPt: 612,
            heightPt: 792
        ))
        let darkPage = try XCTUnwrap(fixture.bridge.pageInfo(id: darkPageId))
        XCTAssertTrue(fixture.bridge.openPage(id: darkPage.id))

        var darkPen = ToolSettings()
        darkPen.activeTool = .pen
        darkPen.penTip = .fineliner
        darkPen.penInkSwatchIndex = 0
        darkPen.penSizePresetsMm = [2.8, 2.8, 2.8]
        darkPen.penQuickSizeSlot = 1
        fixture.bridge.setBrush(darkPen.toCBrushConfig(for: .warmCharcoalDark))
        let darkDirty = drawStroke(bridge: fixture.bridge, points: [(160, 200), (220, 200), (280, 200)], tStart: 3.0)
        fixture.renderer.tileCache.invalidate(pageId: darkPage.id, dirtyPageRect: darkDirty.cgRect.insetBy(dx: -8, dy: -8))
        _ = fixture.renderer.renderOffscreen(
            into: targetTex,
            state: makeFrameState(page: darkPage, bridge: fixture.bridge, isDarkAppearance: true)
        )
        let ivoryBaseline = readPixel(targetTex, x: 220, y: 200)

        fixture.bridge.setBrush(hlSettings.toCBrushConfig(for: .warmCharcoalDark))
        _ = drawStroke(bridge: fixture.bridge, points: [(100, 200), (220, 200), (320, 200), (330, 200),
            (340, 200), (340, 210), (340, 220), (340, 240), (340, 260),
            (340, 280), (340, 300), (340, 280), (340, 260), (340, 240)],
            tStart: 4.0, commit: false)
        var liveFrame = makeFrameState(page: darkPage, bridge: fixture.bridge,
                                       isDarkAppearance: true, toolSettings: hlSettings)
        liveFrame.benchmarkFrameId = 0
        fixture.renderer.onFrameGPUCompleted = { _, _ in }
        _ = fixture.renderer.renderOffscreen(into: liveTex, state: liveFrame)
        let repeated = fixture.renderer.renderOffscreen(into: liveTex, state: liveFrame)
        var markerBytes = 0
        fixture.bridge.withActiveVertices { markerBytes = $0.count * MemoryLayout<NotatorInkVertex>.stride }
        XCTAssertGreaterThan(markerBytes, 0)
        XCTAssertEqual(repeated.vertexUploadBytes, markerBytes)
        let liveDarkPaper = readPixel(liveTex, x: 130, y: 200)
        let liveIvory = readPixel(liveTex, x: 220, y: 200)

        let darkHlDirty = fixture.bridge.strokeEnd().dirty_rect
        fixture.renderer.tileCache.invalidate(pageId: darkPage.id, dirtyPageRect: darkHlDirty.cgRect.insetBy(dx: -8, dy: -8))
        _ = fixture.renderer.renderOffscreen(
            into: committedTex,
            state: makeFrameState(page: darkPage, bridge: fixture.bridge, isDarkAppearance: true, toolSettings: hlSettings)
        )
        let committedDarkPaper = readPixel(committedTex, x: 130, y: 200)
        let committedIvory = readPixel(committedTex, x: 220, y: 200)

        // A corner and a retraced stem must have the same opacity as the straight run.
        for (x, y) in [(336, 204), (340, 260)] {
            let live = readPixel(liveTex, x: x, y: y)
            let committed = readPixel(committedTex, x: x, y: y)
            XCTAssertLessThanOrEqual(live.maxChannelDelta(from: liveDarkPaper), 5)
            XCTAssertLessThanOrEqual(committed.maxChannelDelta(from: committedDarkPaper), 5)
        }
        XCTAssertLessThanOrEqual(liveDarkPaper.maxChannelDelta(from: committedDarkPaper), 3)
        XCTAssertLessThanOrEqual(liveIvory.maxChannelDelta(from: committedIvory), 3)
        XCTAssertLessThanOrEqual(liveIvory.maxChannelDelta(from: ivoryBaseline), 3)
    }

    // MARK: - Rotated PDFs, Non-Zero CropBox, Zoom LOD & Identity Switching

    func testPDFRotationsCropBoxZoomLODAndIdentitySwitching() async throws {
        let device = try requireMetalDevice()
        let fixture = try makeFixture(device: device)
        defer { fixture.cleanup() }

        // All 4 rotations (0°, 90°, 180°, 270°) + page 4 with non-zero CropBox must land RED at visual TL, BLUE at BR.
        XCTAssertEqual(fixture.imported.pageSizes.count, 5)
        for idx in 0..<5 {
            let sz = fixture.imported.pageSizes[idx]
            let page = PageSummary(
                id: "rot-crop-\(idx)",
                notebookId: fixture.notebookId,
                pageIndex: idx,
                paperSurface: .purePaper,
                template: .blank,
                widthPoints: Float(sz.width),
                heightPoints: Float(sz.height),
                pdfAssetId: fixture.imported.assetId,
                pdfPageIndex: idx
            )
            _ = try await loadBaseTexture(page: page, renderer: fixture.renderer)
            let w = Int(sz.width)
            let h = Int(sz.height)
            let tex = makeOffscreenTexture(device: device, width: w, height: h)
            _ = fixture.renderer.renderOffscreen(
                into: tex,
                state: makeFrameState(page: page, viewSize: sz, bridge: fixture.bridge)
            )
            let tl = readPixel(tex, x: 45, y: 45)
            let br = readPixel(tex, x: w - 45, y: h - 45)
            XCTAssertGreaterThan(tl.r, 200, "Page \(idx) visual TL should be RED, got \(tl)")
            XCTAssertLessThan(tl.g, 50, "Page \(idx) visual TL should be RED, got \(tl)")
            XCTAssertGreaterThan(br.b, 200, "Page \(idx) visual BR should be BLUE, got \(br)")
            XCTAssertLessThan(br.r, 50, "Page \(idx) visual BR should be BLUE, got \(br)")
        }

        // Crossing ink LOD buckets while pinching reuses the PDF base.
        let tex = makeOffscreenTexture(device: device, width: 612, height: 792)
        let base = try await loadBaseTexture(page: fixture.page0, renderer: fixture.renderer)
        for zoom: CGFloat in [1.0, 0.95, 3.0, 1.0] {
            var frame = makeFrameState(
                page: fixture.page0, camera: CanvasCamera(offset: .zero, zoom: zoom), bridge: fixture.bridge
            )
            frame.allowPDFDetailUpgrade = false
            fixture.renderer.renderOffscreen(into: tex, state: frame)
            XCTAssertEqual(fixture.renderer.pdfTextureCache.currentMemoryBytes, base.byteCost)
            XCTAssertTrue(fixture.renderer.pdfTextureCache.baseTexture(for: fixture.page0, priority: 0) === base)
        }
        XCTAssertEqual(fixture.pdfStore.tileRasterizationCount, 0)

        // Missing PDF asset fallback on dark paper adapts properly
        let missingPage = PageSummary(
            id: "missing-pdf-page",
            notebookId: fixture.notebookId,
            pageIndex: 0,
            paperSurface: .warmCharcoalDark,
            template: .blank,
            widthPoints: 612,
            heightPoints: 792,
            pdfAssetId: "pdf_missing_file",
            pdfPageIndex: 0
        )
        _ = fixture.renderer.renderOffscreen(
            into: tex,
            state: makeFrameState(page: missingPage, bridge: fixture.bridge, isDarkAppearance: true)
        )
        _ = try await waitForTexture {
            fixture.renderer.pdfTextureCache.isBaseUnavailable(for: missingPage) ? true : nil
        }
        fixture.renderer.renderOffscreen(
            into: tex,
            state: makeFrameState(page: missingPage, bridge: fixture.bridge, isDarkAppearance: true)
        )
        let fallbackBg = readPixel(tex, x: 300, y: 300)
        XCTAssertLessThan(fallbackBg.r, 45)
        XCTAssertLessThan(fallbackBg.g, 45)
        XCTAssertLessThan(fallbackBg.b, 45)
    }

    // MARK: - Shared Budget Eviction Priority, Deduplication & In-Flight Safety

    func testInkCacheEvictionKeepsWarmPDFAndStaysSafeInFlight() async throws {
        let device = try requireMetalDevice()
        let fixture = try makeFixture(device: device, tileCacheMaxBytes: 2 * TileCache.bytesPerTile)
        defer { fixture.cleanup() }

        let targetTex = makeOffscreenTexture(device: device, width: 612, height: 792)

        // Annotate all four cells, then force eviction with full-size paper tiles.
        var penSettings = ToolSettings()
        penSettings.activeTool = .pen
        penSettings.penTip = .fineliner
        fixture.bridge.setBrush(penSettings.toCBrushConfig(for: .purePaper))
        let tileCenters: [(Float, Float)] = [(120, 120), (560, 120), (120, 620), (560, 620)]
        for (i, c) in tileCenters.enumerated() {
            _ = drawStroke(bridge: fixture.bridge, points: [(c.0 - 20, c.1), (c.0 + 20, c.1)], tStart: Double(i + 1))
        }

        let base = try await loadBaseTexture(page: fixture.page0, renderer: fixture.renderer)
        fixture.renderer.renderOffscreen(
            into: targetTex,
            state: makeFrameState(page: fixture.page0, bridge: fixture.bridge)
        )
        fixture.renderer.tileCache.beginFrame()
        for x in 0..<2 {
            let key = TileKey(pageId: "pressure", tileX: x, tileY: 0, lodBucket: 0)
            _ = try XCTUnwrap(fixture.renderer.tileCache.tile(for: key, pageRect: CGRect(x: x * 512, y: 0, width: 512, height: 512)))
            fixture.renderer.tileCache.beginFrame()
        }
        XCTAssertFalse(fixture.renderer.tileCache.hasTiles(forPageId: fixture.page0.id))
        XCTAssertEqual(fixture.renderer.tileCache.tileCount, 2)
        XCTAssertTrue(fixture.renderer.pdfTextureCache.baseTexture(for: fixture.page0, priority: 0) === base)

        // Subsequent warm edit across all 4 tiles still causes ZERO PDF re-rasterizations!
        fixture.renderer.tileCache.invalidatePage(fixture.page0.id)
        _ = fixture.renderer.renderOffscreen(
            into: targetTex,
            state: makeFrameState(page: fixture.page0, bridge: fixture.bridge)
        )
        XCTAssertEqual(fixture.pdfStore.tileRasterizationCount, 0)
        XCTAssertTrue(fixture.renderer.pdfTextureCache.baseTexture(for: fixture.page0, priority: 0) === base)
        XCTAssertLessThanOrEqual(fixture.renderer.tileCache.currentMemoryBytes, fixture.renderer.tileCache.capacityBytes)

        // Mid-flight async render + immediate evictAll() + recovery render must remain safe and clean.
        _ = fixture.renderer.renderOffscreen(
            into: targetTex,
            state: makeFrameState(page: fixture.page0, bridge: fixture.bridge),
            waitUntilCompleted: false
        )
        fixture.renderer.tileCache.evictAll()
        fixture.renderer.trimIdleMemory()
        XCTAssertEqual(fixture.renderer.tileCache.currentMemoryBytes, 0)
        XCTAssertEqual(fixture.renderer.tileCache.tileCount, 0)

        _ = fixture.renderer.renderOffscreen(
            into: targetTex,
            state: makeFrameState(page: fixture.page0, bridge: fixture.bridge),
            waitUntilCompleted: true
        )
        XCTAssertLessThanOrEqual(fixture.renderer.tileCache.currentMemoryBytes, fixture.renderer.tileCache.capacityBytes)
        let recoveredTL = readPixel(targetTex, x: 45, y: 45)
        XCTAssertGreaterThan(recoveredTL.r, 200)
        XCTAssertLessThan(recoveredTL.g, 50)
    }

    private func loadBaseTexture(page: PageSummary, renderer: MetalInkRenderer) async throws -> PDFBasePageTexture {
        // Match the visible-page state set by the canvas before the worker installs the result.
        renderer.pdfTextureCache.prunePages(keeping: [page.id])
        renderer.pdfTextureCache.updateVisiblePages([page.id])
        return try await waitForTexture {
            renderer.pdfTextureCache.baseTexture(for: page, priority: 0)
        }
    }

    private func waitForTexture<T>(_ ready: () -> T?) async throws -> T {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(4)
        while clock.now < deadline {
            if let value = ready() { return value }
            try await Task.sleep(for: .milliseconds(10))
        }
        return try XCTUnwrap(ready(), "PDF worker did not finish before the deadline")
    }

    func testExtraMarginKeepsPDFAndInkAtTheirPageCoordinates() async throws {
        let device = try requireMetalDevice()
        let fixture = try makeFixture(device: device)
        defer { fixture.cleanup() }
        let base = try await loadBaseTexture(page: fixture.page0, renderer: fixture.renderer)
        let bridge = fixture.bridge
        XCTAssertTrue(bridge.extendRightMargin(pageId: fixture.page0.id, to: 288))
        let page = try XCTUnwrap(bridge.pageInfo(id: fixture.page0.id))
        var settings = ToolSettings()
        settings.penTip = .fineliner
        settings.activeStrokeWidthMM = 2
        bridge.setBrush(settings.toCBrushConfig(for: .purePaper))
        _ = drawStroke(bridge: bridge, points: [(710, 125), (760, 125), (820, 125)], tStart: 1)
        let target = makeOffscreenTexture(device: device, width: 900, height: 792)
        let frame = makeFrameState(page: page, viewSize: CGSize(width: 900, height: 792), bridge: bridge)
        fixture.renderer.renderOffscreen(into: target, state: frame)
        XCTAssertTrue(fixture.renderer.pdfTextureCache.baseTexture(for: page, priority: 0) === base)
        XCTAssertLessThan(readPixel(target, x: 92, y: 125).r, 10)
        XCTAssertGreaterThan(readPixel(target, x: 280, y: 125).r, 245)
        XCTAssertGreaterThan(readPixel(target, x: 690, y: 125).r, 245)
        XCTAssertLessThan(readPixel(target, x: 750, y: 125).r, 130)
    }

    func testCappedPDFDetailSettlesUntilPanLeavesItsCoverage() async throws {
        let device = try requireMetalDevice()
        let fixture = try makeFixture(device: device)
        defer { fixture.cleanup() }
        let cache = fixture.renderer.pdfTextureCache
        let base = try await loadBaseTexture(page: fixture.page0, renderer: fixture.renderer)
        var installs = 0
        cache.onTextureReady = { installs += 1 }
        let visible = CGRect(x: 135.25, y: 268, width: 341.5, height: 256)
        func detail(_ rect: CGRect, upgrade: Bool = true) -> PDFDetailTexture? {
            cache.detailTexture(for: fixture.page0, visibleLocalRect: rect, requiredPixelsPerPoint: 8,
                                basePixelsPerPoint: base.pixelsPerPoint, allowRequest: upgrade)
        }

        XCTAssertNil(detail(visible, upgrade: false))
        XCTAssertEqual(cache.detailSubmissions, 0)
        for _ in 0..<3 { XCTAssertNil(detail(visible)) }
        XCTAssertEqual(cache.detailSubmissions, 1)
        let first = try await waitForTexture { detail(visible, upgrade: false) }
        XCTAssertGreaterThan(first.pixelsPerPoint, base.pixelsPerPoint)
        XCTAssertLessThan(first.pixelsPerPoint, 8 * 0.85)
        for _ in 0..<3 { XCTAssertTrue(detail(visible) === first) }
        XCTAssertEqual(cache.detailSubmissions, 1)
        XCTAssertEqual(installs, 1)

        let moved = visible.offsetBy(dx: 0, dy: 150)
        _ = detail(moved)
        XCTAssertEqual(cache.detailSubmissions, 2)
        let second = try await waitForTexture {
            detail(moved, upgrade: false).flatMap { $0.pageRect.contains(moved) ? $0 : nil }
        }
        XCTAssertTrue(detail(moved) === second)
        XCTAssertEqual(installs, 2)
        XCTAssertEqual(cache.detailSubmissions, 2)

        var replacement = fixture.page0
        replacement.pdfPageIndex = 2
        XCTAssertNil(cache.detailTexture(for: replacement, visibleLocalRect: moved, requiredPixelsPerPoint: 8,
                                         basePixelsPerPoint: base.pixelsPerPoint, allowRequest: false))
    }

    func testPDFDetailSettlesAcrossTwoVisiblePagesWithinBudget() async throws {
        let device = try requireMetalDevice()
        let fixture = try makeFixture(device: device)
        defer { fixture.cleanup() }
        let cache = fixture.renderer.pdfTextureCache
        let top = fixture.page0
        let bottom = PageSummary(id: "next", notebookId: fixture.notebookId, pageIndex: 1,
                                 pdfAssetId: fixture.imported.assetId, pdfPageIndex: 2)
        cache.prunePages(keeping: [top.id, bottom.id])
        cache.updateVisiblePages([top.id, bottom.id])
        let first = try await waitForTexture { cache.baseTexture(for: top, priority: 0) }
        let second = try await waitForTexture { cache.baseTexture(for: bottom, priority: 0) }
        var installs = 0
        cache.onTextureReady = { installs += 1 }
        // Center the 24 pt gap so each page shows exactly 612 × 228 page points.
        var frame = makeFrameState(page: top, camera: CanvasCamera(offset: CGPoint(x: 22.4, y: -902.4), zoom: 1.6),
                                   viewSize: CGSize(width: 1024, height: 768), bridge: fixture.bridge)
        frame.pageLayouts = [
            PageLayoutFrame(page: top, docFrame: CGRect(x: 0, y: 0, width: 612, height: 792), index: 0),
            PageLayoutFrame(page: bottom, docFrame: CGRect(x: 0, y: 816, width: 612, height: 792), index: 1)
        ]
        frame.contentScale = 2
        let target = makeOffscreenTexture(device: device, width: 2048, height: 1536)
        for _ in 0..<2 { fixture.renderer.renderOffscreen(into: target, state: frame) }
        XCTAssertEqual(cache.detailSubmissions, 2)
        _ = try await waitForTexture { installs >= 2 ? true : nil }
        for _ in 0..<3 { fixture.renderer.renderOffscreen(into: target, state: frame) }
        XCTAssertEqual(cache.detailSubmissions, 2)
        XCTAssertEqual(installs, 2)
        XCTAssertLessThanOrEqual(cache.currentMemoryBytes - first.byteCost - second.byteCost, PDFTextureCache.maxDetailMemoryBytes)

        // A memory warning clears cache membership without changing the renderer's viewport.
        cache.evictAll()
        fixture.renderer.renderOffscreen(into: target, state: frame)
        _ = try await waitForTexture { cache.detailCompletions == 4 ? true : nil }
        fixture.renderer.renderOffscreen(into: target, state: frame)
        XCTAssertEqual(cache.detailSubmissions, 4)
        XCTAssertEqual(installs, 6, "Two base pages and both details should recover")
    }

    func testPDFDetailCompletionAfterLeavingViewportIsIgnored() async throws {
        let device = try requireMetalDevice()
        let fixture = try makeFixture(device: device)
        defer { fixture.cleanup() }
        let cache = fixture.renderer.pdfTextureCache
        let base = try await loadBaseTexture(page: fixture.page0, renderer: fixture.renderer)
        var installs = 0
        cache.onTextureReady = { installs += 1 }
        let rect = CGRect(x: 100, y: 100, width: 100, height: 100)
        _ = cache.detailTexture(for: fixture.page0, visibleLocalRect: rect, requiredPixelsPerPoint: 4,
                                basePixelsPerPoint: base.pixelsPerPoint, allowRequest: true)
        cache.updateVisiblePages([])
        cache.updateVisiblePages([fixture.page0.id])
        _ = try await waitForTexture { cache.detailCompletions == 1 ? true : nil }
        XCTAssertEqual(installs, 0)
        XCTAssertEqual(cache.currentMemoryBytes, base.byteCost)
    }

    func testAnnotatedPDFReusesNativeDetailOnRepeatedPinchFrame() async throws {
        let device = try requireMetalDevice()
        let fixture = try makeFixture(device: device)
        defer { fixture.cleanup() }
        _ = try await loadBaseTexture(page: fixture.page0, renderer: fixture.renderer)

        var settings = ToolSettings()
        for tool in [ToolKind.pen, .highlighter] {
            settings.activeTool = tool
            settings.penTip = .fineliner
            settings.penSizePresetsMm = [2.5, 2.5, 2.5]
            fixture.bridge.setBrush(settings.toCBrushConfig(for: .purePaper))
            for (index, row) in stride(from: 60, through: 760, by: 100).enumerated() {
                let y = Float(row + (tool == .pen ? 0 : 22))
                _ = drawStroke(bridge: fixture.bridge, points: [(12, y), (600, y)], tStart: Double(index + (tool == .pen ? 1 : 11)))
            }
        }

        let zoom: CGFloat = 1.5
        let size = CGSize(width: 612 * zoom, height: 792 * zoom)
        let target = makeOffscreenTexture(device: device, width: Int(size.width) * 2, height: Int(size.height) * 2)
        var frame = makeFrameState(page: fixture.page0, camera: CanvasCamera(offset: .zero, zoom: zoom),
                                  viewSize: size, bridge: fixture.bridge)
        frame.contentScale = 2
        frame.allowPDFDetailUpgrade = false
        frame.lockedTileZoom = zoom
        _ = fixture.renderer.renderOffscreen(into: target, state: frame)
        let repeated = fixture.renderer.renderOffscreen(into: target, state: frame)

        let native = TileCache.lodBucket(for: zoom, screenScale: 2)
        let nativeTileIsResident = (0..<5).contains { y in
            (0..<4).contains { x in
                fixture.renderer.tileCache.existingTile(for: TileKey(
                    pageId: fixture.page0.id, tileX: x, tileY: y, lodBucket: native.bucket
                )) != nil
            }
        }
        XCTAssertTrue(nativeTileIsResident)
        XCTAssertLessThanOrEqual(fixture.renderer.tileCache.currentMemoryBytes, 24 * 1024 * 1024)
        for y in stride(from: 60, through: 760, by: 100) {
            let pen = readPixel(target, x: 900, y: y * 3)
            let highlight = readPixel(target, x: 900, y: (y + 22) * 3)
            XCTAssertLessThan(pen.b, 140)
            XCTAssertGreaterThan(highlight.r, 220)
            XCTAssertLessThan(highlight.b, 235)
        }
        // A new stroke outside the previous ink extent must appear on the lift frame.
        settings.activeTool = .pen
        fixture.bridge.setBrush(settings.toCBrushConfig(for: .purePaper))
        let dirty = drawStroke(bridge: fixture.bridge, points: [(42, 18), (122, 18)], tStart: 25)
        frame.fastStampPageId = fixture.page0.id
        frame.fastStampDirtyRect = dirty.cgRect
        _ = fixture.renderer.renderOffscreen(into: target, state: frame)
        XCTAssertLessThan(readPixel(target, x: 240, y: 54).b, 140)
        print("Annotated PDF repeated-frame redraws = \(repeated.dirtyTileCount)")
        XCTAssertEqual(repeated.dirtyTileCount, 0)
    }

    func testDensePDFAnnotationsReuseSpareTextureBudget() async throws {
        let device = try requireMetalDevice()
        let fixture = try makeFixture(device: device)
        defer { fixture.cleanup() }
        _ = try await loadBaseTexture(page: fixture.page0, renderer: fixture.renderer)
        for tool in [ToolKind.pen, .highlighter] {
            var settings = ToolSettings()
            settings.activeTool = tool
            fixture.bridge.setBrush(settings.toCBrushConfig(for: .purePaper))
            for row in stride(from: 5, through: 787, by: 14) {
                let y = Float(row)
                _ = drawStroke(bridge: fixture.bridge, points: [(4, y), (608, y)], tStart: Double(row))
            }
        }
        let size = CGSize(width: 918, height: 1188)
        var frame = makeFrameState(page: fixture.page0, camera: CanvasCamera(offset: .zero, zoom: 1.5),
                                   viewSize: size, bridge: fixture.bridge)
        frame.contentScale = 2
        frame.allowPDFDetailUpgrade = false
        let target = makeOffscreenTexture(device: device, width: 1836, height: 2376)
        _ = fixture.renderer.renderOffscreen(into: target, state: frame)
        let repeated = fixture.renderer.renderOffscreen(into: target, state: frame)
        let bytes = fixture.renderer.tileCache.currentMemoryBytes
        XCTAssertGreaterThan(bytes, 24 * 1024 * 1024)
        XCTAssertLessThanOrEqual(bytes, TileCache.maxMemoryBytes)
        XCTAssertLessThanOrEqual(bytes + fixture.renderer.pdfTextureCache.currentMemoryBytes, 72 * 1024 * 1024)
        XCTAssertEqual(repeated.dirtyTileCount, 0)
    }

    func testPinchZoomOutReusesVisibleTilesWithinCacheBudget() throws {
        let device = try requireMetalDevice()
        let fixture = try makeFixture(device: device, tileCacheMaxBytes: 4 * TileCache.bytesPerTile)
        defer { fixture.cleanup() }
        var paper = fixture.page0
        paper.pdfAssetId = nil
        paper.pdfPageIndex = nil
        let target = makeOffscreenTexture(device: device, width: 612, height: 792)
        var frame = makeFrameState(page: paper, bridge: fixture.bridge)
        _ = drawStroke(bridge: fixture.bridge, points: [(120, 600), (420, 600)], tStart: 1.0)
        frame.lockedTileZoom = 4.0

        fixture.renderer.renderOffscreen(into: target, state: frame)
        let nextFrame = fixture.renderer.renderOffscreen(into: target, state: frame)

        XCTAssertEqual(nextFrame.dirtyTileCount, 0, "A stationary pinch frame should reuse every visible tile")
        XCTAssertLessThan(readPixel(target, x: 300, y: 600).r, 100, "Committed ink remains visible")
        XCTAssertGreaterThan(readPixel(target, x: 590, y: 770).r, 240, "Paper remains visible at the far edge")
    }

    func testPenLiftShowsCommittedInkInFirstFrameWhenTilesAreAlreadyDirty() throws {
        let device = try requireMetalDevice()
        let fixture = try makeFixture(device: device)
        defer { fixture.cleanup() }
        var paper = fixture.page0
        paper.pdfAssetId = nil
        paper.pdfPageIndex = nil
        let target = makeOffscreenTexture(device: device, width: 612, height: 792)
        var frame = makeFrameState(page: paper, bridge: fixture.bridge)
        var settings = ToolSettings()
        settings.penTip = .fineliner
        settings.penSizePresetsMm = [2.5, 2.5, 2.5]
        fixture.bridge.setBrush(settings.toCBrushConfig(for: .purePaper))

        let points: [(Float, Float)] = [(120, 600), (200, 600), (320, 600), (420, 600)]
        _ = drawStroke(bridge: fixture.bridge, points: points, tStart: 1.0, commit: false)
        fixture.renderer.renderOffscreen(into: target, state: frame)
        XCTAssertLessThan(readPixel(target, x: 300, y: 600).r, 100, "Active ink must be visible")

        // Older estimate corrections can leave several cached tiles dirty on lift.
        fixture.renderer.tileCache.invalidatePage(paper.id)
        let commit = fixture.bridge.strokeEnd()
        XCTAssertEqual(commit.committed_changed, 1)
        frame.fastStampDirtyRect = commit.dirty_rect.cgRect
        frame.fastStampPageId = paper.id
        let metrics = fixture.renderer.renderOffscreen(into: target, state: frame)

        XCTAssertLessThan(readPixel(target, x: 300, y: 600).r, 100, "The stroke must stay visible when it commits")
        XCTAssertTrue(metrics.hasRemainingDirtyTiles, "Unrelated tile refreshes should remain budgeted")
    }

    func testSettledPaperReusesVisibleTilesBeyondTwoLayerBudget() throws {
        let device = try requireMetalDevice()
        let fixture = try makeFixture(device: device)
        defer { fixture.cleanup() }
        var paper = fixture.page0
        paper.pdfAssetId = nil
        paper.pdfPageIndex = nil
        var pen = ToolSettings()
        pen.penTip = .fineliner
        pen.penSizePresetsMm = [0.6, 0.6, 0.6]
        fixture.bridge.setBrush(pen.toCBrushConfig(for: .purePaper))
        for row in stride(from: 10, through: 782, by: 14) {
            let y = Float(row)
            let points = stride(from: 12, through: 600, by: 14).map { (Float($0), y) }
            _ = drawStroke(bridge: fixture.bridge, points: points, tStart: Double(row))
        }
        let size = CGSize(width: 1024, height: 1366)
        var frame = makeFrameState(
            page: paper,
            camera: CanvasCamera(offset: CGPoint(x: -201.6, y: -379.2), zoom: 2.4),
            viewSize: size,
            bridge: fixture.bridge,
            toolSettings: pen
        )
        frame.contentScale = 2
        let target = makeOffscreenTexture(device: device, width: 2048, height: 2732)
        _ = fixture.renderer.renderOffscreen(into: target, state: frame)
        XCTAssertEqual(fixture.renderer.renderOffscreen(into: target, state: frame).dirtyTileCount, 0)
    }

    func testMagnifiedRulesKeepTheirBaselineWithoutBecomingWideBands() throws {
        let device = try requireMetalDevice()
        let fixture = try makeFixture(device: device)
        defer { fixture.cleanup() }
        var page = fixture.page0
        page.pdfAssetId = nil
        page.pdfPageIndex = nil
        page.template = .ruledStandard
        let size = CGSize(width: 180, height: 120)
        let target = makeOffscreenTexture(device: device, width: 360, height: 240)
        var frame = makeFrameState(
            page: page, camera: CanvasCamera(offset: CGPoint(x: 0, y: -196), zoom: 4),
            viewSize: size, bridge: fixture.bridge
        )
        frame.contentScale = 2
        fixture.renderer.renderOffscreen(into: target, state: frame)
        // The first line sits at 64 page points, or y=120 pixels.
        let paper = readPixel(target, x: 180, y: 105)
        XCTAssertGreaterThan(readPixel(target, x: 180, y: 120).maxChannelDelta(from: paper), 12)
        XCTAssertLessThan(readPixel(target, x: 180, y: 123).maxChannelDelta(from: paper), 8)
    }

    func testFinePrecisionCursorNeverInflatesToAWholeStrokeEraser() throws {
        let device = try requireMetalDevice()
        let fixture = try makeFixture(device: device)
        defer { fixture.cleanup() }
        var paper = fixture.page0
        paper.pdfAssetId = nil
        paper.pdfPageIndex = nil
        paper.template = .blank
        var eraser = ToolSettings()
        eraser.activeTool = .eraser
        eraser.eraserMode = .precision
        eraser.activeStrokeWidthMM = 0.2
        let target = makeOffscreenTexture(device: device, width: 612, height: 792)
        var frame = makeFrameState(page: paper, bridge: fixture.bridge, toolSettings: eraser)
        fixture.renderer.renderOffscreen(into: target, state: frame)
        let paperPixel = readPixel(target, x: 300, y: 124)
        let near = readPixel(target, x: 302, y: 124)
        let far = readPixel(target, x: 308, y: 124)
        frame.hoverState = PencilHoverState(eraserContact: CGPoint(x: 300.5, y: 124.5))
        fixture.renderer.renderOffscreen(into: target, state: frame)
        XCTAssertGreaterThan(readPixel(target, x: 300, y: 124).maxChannelDelta(from: paperPixel), 50)
        XCTAssertLessThan(readPixel(target, x: 302, y: 124).maxChannelDelta(from: near), 16)
        XCTAssertEqual(readPixel(target, x: 308, y: 124), far)
    }

    func testStrokeEraserHoverHighlightsOnlyInkThatContactWouldErase() throws {
        let device = try requireMetalDevice()
        let fixture = try makeFixture(device: device)
        defer { fixture.cleanup() }
        var paper = fixture.page0
        paper.pdfAssetId = nil
        paper.pdfPageIndex = nil
        let bridge = fixture.bridge
        var pen = ToolSettings()
        pen.penTip = .fineliner
        pen.activeStrokeWidthMM = 0.8
        bridge.setBrush(pen.toCBrushConfig(for: .purePaper))
        _ = drawStroke(bridge: bridge, points: [(240, 125), (320, 125), (400, 125)], tStart: 1)

        var eraser = ToolSettings()
        eraser.activeTool = .eraser
        eraser.eraserMode = .stroke
        eraser.activeStrokeWidthMM = 2
        bridge.setBrush(eraser.toCBrushConfig(for: .purePaper))
        let target = makeOffscreenTexture(device: device, width: 612, height: 792)
        var frame = makeFrameState(page: paper, bridge: bridge, toolSettings: eraser)
        fixture.renderer.renderOffscreen(into: target, state: frame)
        let unmarked = readPixel(target, x: 350, y: 125)
        XCTAssertLessThan(unmarked.r, 180)

        for y in [133, 128] {
            let point = CGPoint(x: 300, y: y)
            frame.hoverState.isVisible = true
            frame.hoverState.viewPosition = point
            fixture.renderer.renderOffscreen(into: target, state: frame)
            // Sample well away from the cursor to isolate the whole-stroke highlight.
            let highlighted = readPixel(target, x: 350, y: 125).maxChannelDelta(from: unmarked) > 8
            let contact = bridge.strokeBegin(makeSample(x: 300, y: Float(y), t: 2))
            let erased = contact.committed_changed != 0
            _ = bridge.strokeCancel()
            XCTAssertEqual(erased, y == 128)
            XCTAssertEqual(highlighted, erased, "Eraser at y=\(y)")
        }

        // An overlapping contact must not highlight a stroke. A 2 mm eraser has a 4 pt
        // minimum radius, which should occupy 12 screen points here.
        frame.camera = CanvasCamera(offset: CGPoint(x: -600, y: -250), zoom: 3)
        frame.hoverState = .init()
        fixture.renderer.renderOffscreen(into: target, state: frame)
        let plainLine = readPixel(target, x: 450, y: 125)
        let plainPaper = readPixel(target, x: 300, y: 137)
        frame.hoverState = PencilHoverState(eraserContact: CGPoint(x: 300, y: 125))
        fixture.renderer.renderOffscreen(into: target, state: frame)
        XCTAssertEqual(readPixel(target, x: 450, y: 125), plainLine)
        XCTAssertGreaterThan(readPixel(target, x: 300, y: 137).maxChannelDelta(from: plainPaper), 40)
        XCTAssertEqual(readPixel(target, x: 300, y: 144), plainPaper)

        frame.hoverState = .init()
        fixture.renderer.renderOffscreen(into: target, state: frame)
        XCTAssertEqual(readPixel(target, x: 300, y: 137), plainPaper)
    }

    func testGraphiteLoopsPressureAndTiltOnLightAndDarkPaper() throws {
        let device = try requireMetalDevice()
        let fixture = try makeFixture(device: device)
        defer { fixture.cleanup() }
        var page = fixture.page0
        page.pdfAssetId = nil
        page.pdfPageIndex = nil
        let bridge = fixture.bridge
        var pencil = ToolSettings()
        pencil.activeTool = .pencil
        pencil.activeStrokeWidthMM = 1.2
        bridge.setBrush(pencil.toCBrushConfig(for: .purePaper))
        for row in 0..<3 {
            var samples: [NotatorInputSample] = []
            for i in 0...200 {
                let t = Float(i) / 200
                let phase = t * 30
                let x = 25 + 214 * t + (row == 0 ? 10 * sin(phase) : 0)
                let y = 32 + 37 * Float(row) + (row == 0 ? 14 * cos(phase) : 0)
                var s = makeSample(x: x, y: y, t: Double(row) + Double(i) / 240)
                s.force = row == 2 ? 0.5 : 0.06 + t
                s.altitude = row == 2 ? 1.25 - t : 1.1
                s.azimuth_x = 0
                s.azimuth_y = 1
                samples.append(s)
            }
            _ = bridge.strokeBegin(samples[0], zoom: 3)
            for start in stride(from: 1, through: 200, by: 4) {
                _ = bridge.strokeAppend(Array(samples[start..<(start + 4)]))
            }
            _ = bridge.strokeEnd()
        }
        XCTAssertEqual(bridge.pageStrokeCount(), 3)
        let width = 810, height = 390
        let target = makeOffscreenTexture(device: device, width: width, height: height)
        for surface in [NotatorTokens.PaperSurface.warmAlabaster, .warmCharcoalDark] {
            page.paperSurface = surface
            let renderer = try XCTUnwrap(MetalInkRenderer(device: device))
            let frame = makeFrameState(page: page, camera: CanvasCamera(offset: .zero, zoom: 3),
                                       viewSize: CGSize(width: width, height: height),
                                       bridge: bridge, toolSettings: pencil)
            _ = renderer.renderOffscreen(into: target, state: frame)
            func contrast(_ x: Int, _ y: Int) -> Int {
                let paper = Int(readPixel(target, x: x, y: 164).r)
                return (x..<(x + 40)).reduce(0) {
                    $0 + abs(paper - Int(readPixel(target, x: $1, y: y).r))
                } / 40
            }
            XCTAssertGreaterThan(contrast(635, 207), contrast(90, 207) + 40)
            XCTAssertGreaterThan(contrast(635, 325), contrast(90, 325) + 10)
            let context = try XCTUnwrap(CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            ))
            target.getBytes(try XCTUnwrap(context.data), bytesPerRow: width * 4,
                            from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            let proof = XCTAttachment(image: UIImage(cgImage: try XCTUnwrap(context.makeImage())))
            proof.name = "Graphite on \(surface)"
            proof.lifetime = .keepAlways
            add(proof)
        }
    }

    func testGraphitePredictionLiftReloadAndSecondPass() throws {
        let device = try requireMetalDevice()
        let fixture = try makeFixture(device: device)
        defer { fixture.cleanup() }
        var page = fixture.page0
        page.pdfAssetId = nil
        page.pdfPageIndex = nil
        let bridge = fixture.bridge
        var pencil = ToolSettings()
        pencil.activeTool = .pencil
        pencil.activeStrokeWidthMM = 3
        bridge.setBrush(pencil.toCBrushConfig(for: .purePaper))
        let target = makeOffscreenTexture(device: device, width: 612, height: 792)
        var frame = makeFrameState(page: page, bridge: bridge, toolSettings: pencil)
        func tone(_ range: Range<Int>) -> Double {
            range.reduce(0.0) { $0 + Double(readPixel(target, x: $1, y: 240).r) } / Double(range.count)
        }
        let points = stride(from: 100, through: 260, by: 4).map { (Float($0), Float(240)) }
        _ = drawStroke(bridge: bridge, points: points, tStart: 1, commit: false)
        var prediction = makeSample(x: 272, y: 240, t: 1.34)
        prediction.is_predicted = 1
        XCTAssertGreaterThan(bridge.strokeSetPredicted([prediction]).predicted_vertex_count, 0)
        frame.isWriting = true
        let first = fixture.renderer.renderOffscreen(into: target, state: frame)
        XCTAssertGreaterThan(first.annotationQueries, 0)
        let live = tone(120..<230)
        XCTAssertGreaterThan(live, 40)
        XCTAssertLessThan(live, 195)
        let seam = tone(257..<263)
        XCTAssertEqual(seam, live, accuracy: 26)
        let repeated = fixture.renderer.renderOffscreen(into: target, state: frame)
        XCTAssertEqual(repeated.annotationQueries, 0, "Live graphite should reuse empty committed ink layers")
        XCTAssertEqual(tone(120..<230), live, accuracy: 1)
        let commit = bridge.strokeEnd()
        frame.isWriting = false
        frame.fastStampPageId = page.id
        frame.fastStampDirtyRect = commit.dirty_rect.cgRect
        _ = fixture.renderer.renderOffscreen(into: target, state: frame)
        let stamped = tone(120..<230)
        XCTAssertEqual(stamped, live, accuracy: 10)
        XCTAssertGreaterThan(tone(268..<272), 230)
        XCTAssertTrue(bridge.saveActivePage())
        let export = try XCTUnwrap(bridge.exportPageStrokes(pageId: page.id))
        let line = try XCTUnwrap(export.strokes.first)
        XCTAssertGreaterThan(line.a, 0.35)
        XCTAssertLessThan(line.a, 0.9)
        bridge.close()

        let reopened = NotatorBridge(databaseURL: bridge.databaseURL)
        defer { reopened.close() }
        XCTAssertTrue(reopened.openPage(id: page.id))
        let fresh = try XCTUnwrap(MetalInkRenderer(device: device, pdfStore: fixture.pdfStore))
        frame = makeFrameState(page: page, bridge: reopened, toolSettings: pencil)
        _ = fresh.renderOffscreen(into: target, state: frame)
        XCTAssertEqual(tone(120..<230), stamped, accuracy: 5)
        reopened.setBrush(pencil.toCBrushConfig(for: .purePaper))
        frame.fastStampDirtyRect = drawStroke(bridge: reopened, points: points, tStart: 2).cgRect
        frame.fastStampPageId = page.id
        _ = fresh.renderOffscreen(into: target, state: frame)
        XCTAssertLessThan(tone(120..<230), stamped - 20)
    }

    func testStopHandwritingReplayMidStrokeRestoresExistingInk() throws {
        let fixture = try makeFixture(device: requireMetalDevice())
        defer { fixture.cleanup() }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let bridge = fixture.bridge
        let store = NotatorStore(bridge: bridge, defaults: defaults)
        store.openNotebook(id: fixture.notebookId)
        let original = try XCTUnwrap(store.activePage)
        store.selectTool(.pencil)
        store.toolSettings.reduceLatency = false
        let settings = store.toolSettings
        _ = bridge.strokeBegin(makeSample(x: 90, y: 92, t: 1))
        _ = bridge.strokeAppend([makeSample(x: 98, y: 92, t: 1.01)])
        _ = bridge.strokeEnd()
        XCTAssertTrue(bridge.saveActivePage())
        let view = MetalInkCanvasUIView(store: store, page: original)
        store.attachCanvasView(view)
        view.frame = CGRect(x: 0, y: 0, width: 834, height: 1194)
        view.layoutIfNeeded()

        store.startBenchmark(replayHandwriting: true)
        let page = try XCTUnwrap(store.activePage)
        view.updateDocument(pages: [page], activePage: page)
        let tick = try XCTUnwrap(view.benchmarkFrameTick)
        for i in 0..<90 {
            let time = 100 + Double(i) / 120
            _ = tick(time, time)
        }
        bridge.withActiveVertices { XCTAssertFalse($0.isEmpty) }
        bridge.withPredictedVertices { XCTAssertTrue($0.isEmpty) }
        store.cancelBenchmark()
        bridge.withActiveVertices { XCTAssertTrue($0.isEmpty) }
        XCTAssertNil(view.benchmarkFrameTick)
        XCTAssertNil(bridge.getNotebookDetail(id: page.notebookId))
        XCTAssertEqual(store.activePage?.id, original.id)
        XCTAssertEqual(store.toolSettings, settings)
        XCTAssertEqual(bridge.pageStrokeCount(), 1)
        let saved = try XCTUnwrap(bridge.exportPageStrokes(pageId: original.id))
        XCTAssertEqual(try XCTUnwrap(saved.strokes.first?.points.first?.x), 90, accuracy: 0.1)
    }

    func testHandwritingReplayThroughCanvasAtBothRefreshRates() throws {
        let device = try requireMetalDevice()
        let fixture = try makeFixture(device: device)
        defer { fixture.cleanup() }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let bridge = fixture.bridge
        let store = NotatorStore(bridge: bridge, defaults: defaults)
        store.openNotebook(id: fixture.notebookId)
        let original = try XCTUnwrap(store.activePage)
        let view = MetalInkCanvasUIView(store: store, page: original)
        store.attachCanvasView(view)
        view.frame = CGRect(x: 0, y: 0, width: 834, height: 1194)
        view.layoutIfNeeded()
        let trace = HandwritingReplay()
        for (tool, hz) in [(ToolKind.pen, 120), (.pencil, 60)] {
            store.selectTool(tool)
            let settings = store.toolSettings
            store.startBenchmark(replayHandwriting: true)
            let page = try XCTUnwrap(store.activePage)
            let tick = try XCTUnwrap(view.benchmarkFrameTick)
            XCTAssertNotEqual(page.id, original.id)
            XCTAssertNil(page.pdfAssetId)
            XCTAssertEqual(bridge.pageStrokeCount(), 0)
            view.updateDocument(pages: [page], activePage: page)
            for frame in 0..<(12 + trace.duration * hz / 240) {
                let time = 100 + Double(frame) / Double(hz)
                _ = tick(time, time)
                if frame == hz { XCTAssertEqual(bridge.pageStrokeCount(), 0) }
            }
            XCTAssertEqual(Int(bridge.pageStrokeCount()), trace.strokes.count)
            let data = try XCTUnwrap(bridge.exportPageStrokes(pageId: page.id))
            XCTAssertEqual(data.strokes.count, trace.strokes.count)
            let expectedTool = settings.toCBrushConfig(for: page.paperSurface).tool
            XCTAssertTrue(data.strokes.allSatisfy { $0.tool == expectedTool.rawValue })
            XCTAssertEqual(store.benchmarkProgressText, "Left hand")
            let width = 970, height = 980
            let target = makeOffscreenTexture(device: device, width: width, height: height)
            let state = makeFrameState(page: page, camera: CanvasCamera(offset: CGPoint(x: -130, y: -260), zoom: 2),
                                       viewSize: CGSize(width: width, height: height), bridge: bridge, toolSettings: settings)
            _ = fixture.renderer.renderOffscreen(into: target, state: state)
            let context = try XCTUnwrap(CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            ))
            target.getBytes(try XCTUnwrap(context.data), bytesPerRow: width * 4,
                            from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            for row in [0, height/2] {
                let indices = (row*width)..<((row+height/2)*width)
                XCTAssertGreaterThan(indices.filter { pixels[4*$0+2] < 160 }.count, 500)
            }
            let proof = XCTAttachment(image: UIImage(cgImage: try XCTUnwrap(context.makeImage())))
            proof.name = "Replay-\(tool.rawValue)"
            proof.lifetime = .keepAlways
            add(proof)
            store.cancelBenchmark()
            XCTAssertNil(bridge.getNotebookDetail(id: page.notebookId))
            XCTAssertEqual(store.activePage?.id, original.id)
            XCTAssertEqual(store.toolSettings, settings)
            XCTAssertEqual(bridge.pageStrokeCount(), 0)
        }
    }

    func testPenUploadsOnlyChangedTailAndMatchesColdRenderer() throws {
        let device = try requireMetalDevice()
        let fixture = try makeFixture(device: device)
        defer { fixture.cleanup() }
        var page = fixture.page0
        page.pdfAssetId = nil
        page.pdfPageIndex = nil
        let bridge = fixture.bridge
        let renderer = fixture.renderer
        renderer.onFrameGPUCompleted = { _, _ in }
        let target = makeOffscreenTexture(device: device, width: 612, height: 792)
        var frame = makeFrameState(page: page, bridge: bridge)
        frame.benchmarkFrameId = 1
        func render() throws -> Int {
            try XCTUnwrap(renderer.renderOffscreen(into: target, state: frame).vertexUploadBytes)
        }
        func pixels() -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: 612 * 792 * 4)
            target.getBytes(&bytes, bytesPerRow: 612 * 4, from: MTLRegionMake2D(0, 0, 612, 792), mipmapLevel: 0)
            return bytes
        }
        var pen = ToolSettings()
        pen.penTip = .fountain
        pen.scribbleToEraseEnabled = false
        bridge.setBrush(pen.toCBrushConfig(for: .purePaper))
        let samples = (0..<610).map { i in
            var point = makeSample(x: 40 + Float(i) * 0.8, y: 132 + sin(Float(i) * 0.23) * 14, t: Double(i) / 240)
            point.estimation_id = UInt64(i + 1)
            return point
        }
        _ = bridge.strokeBegin(samples[0])
        _ = bridge.strokeAppend(Array(samples[1..<600]))
        _ = try render()
        let full = try render()
        XCTAssertGreaterThan(full, 100_000)
        XCTAssertEqual(try render(), 0)
        _ = bridge.strokeAppend(Array(samples[600..<602]))
        _ = bridge.strokeAppend(Array(samples[602..<604]))
        let tail = try render()
        XCTAssertGreaterThan(tail, 0)
        XCTAssertLessThan(tail, full / 8)
        print("Measured active Pen upload in bytes, full \(full), tail \(tail)")
        let cold = try XCTUnwrap(MetalInkRenderer(device: device))
        _ = bridge.strokeSetPredicted(Array(samples[604..<606]))
        XCTAssertLessThan(try render(), full / 8)
        let predicted = pixels()
        _ = cold.renderOffscreen(into: target, state: frame)
        XCTAssertTrue(predicted == pixels(), "Predictions must follow the reused real geometry")
        var correction = samples[90]
        correction.force = 0.04
        _ = bridge.updateEstimatedSamples([correction])
        _ = bridge.strokeAppend(Array(samples[604...]))
        XCTAssertGreaterThan(try render(), full / 2)
        let patched = pixels()
        _ = cold.renderOffscreen(into: target, state: frame)
        XCTAssertTrue(patched == pixels(), "Late pressure update must reach both frame buffers")
        _ = try render()
        XCTAssertTrue(patched == pixels())
        renderer.trimIdleMemory()
        XCTAssertGreaterThan(try render(), full / 2)
        XCTAssertTrue(patched == pixels(), "An evicted buffer must start with a full upload")
        _ = bridge.strokeCancel()
        _ = drawStroke(bridge: bridge, points: [(130, 60), (210, 65)], tStart: 4, commit: false)
        XCTAssertGreaterThan(try render(), 0)
        let next = pixels()
        _ = cold.renderOffscreen(into: target, state: frame)
        XCTAssertTrue(next == pixels(), "New stroke must discard the previous prefix")
    }

    func testShortPencilLiftUploadsOnlyNewInkInWarmPaperTile() throws {
        let device = try requireMetalDevice()
        let fixture = try makeFixture(device: device)
        defer { fixture.cleanup() }
        var paper = fixture.page0
        paper.pdfAssetId = nil
        paper.pdfPageIndex = nil
        for row in stride(from: 44, through: 172, by: 2) {
            let y = Float(row)
            let points = stride(from: 96, through: 290, by: 6).map { (Float($0), y) }
            _ = drawStroke(bridge: fixture.bridge, points: points, tStart: Double(row))
        }
        var pencil = ToolSettings()
        pencil.activeTool = .pencil
        fixture.bridge.setBrush(pencil.toCBrushConfig(for: .purePaper))
        var frame = makeFrameState(page: paper, bridge: fixture.bridge, toolSettings: pencil)
        frame.benchmarkFrameId = 0
        fixture.renderer.onFrameGPUCompleted = { _, _ in }
        let target = makeOffscreenTexture(device: device, width: 612, height: 792)
        _ = fixture.renderer.renderOffscreen(into: target, state: frame)
        let steady = fixture.renderer.renderOffscreen(into: target, state: frame)
        XCTAssertEqual(steady.dirtyTileCount, 0)
        let commit = drawStroke(
            bridge: fixture.bridge,
            points: stride(from: 100, through: 156, by: 2).map { (Float($0), Float(240)) },
            tStart: 300
        )
        frame.fastStampDirtyRect = commit.cgRect
        frame.fastStampPageId = paper.id
        let lift = fixture.renderer.renderOffscreen(into: target, state: frame)
        let upload = try XCTUnwrap(lift.vertexUploadBytes)
        var strokeBytes = 0
        fixture.bridge.withLastCommittedStrokeVertices { strokeBytes = $0.count * MemoryLayout<NotatorInkVertex>.stride }
        XCTAssertGreaterThan(strokeBytes, 0)
        XCTAssertEqual(upload, strokeBytes)
    }

    // MARK: - Helpers

    private struct TestFixture {
        let tempDir: URL
        let pdfStore: PDFDocumentStore
        let imported: ImportedPDFInfo
        let bridge: NotatorBridge
        let notebookId: String
        let page0: PageSummary
        let renderer: MetalInkRenderer

        @MainActor
        func cleanup() {
            bridge.close()
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func requireMetalDevice() throws -> MTLDevice {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable in this test environment")
        }
        return device
    }

    private func makeFixture(
        device: MTLDevice,
        tileCacheMaxBytes: Int = TileCache.maxMemoryBytes
    ) throws -> TestFixture {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("notator-pdf-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let pdfURL = tempDir.appendingPathComponent("fixture.pdf")
        try writeFixturePDF(to: pdfURL)

        let pdfStore = PDFDocumentStore(storageDirectory: tempDir.appendingPathComponent("PDFs", isDirectory: true))
        let imported = try pdfStore.importPDF(from: pdfURL)
        let bridge = NotatorBridge(databaseURL: tempDir.appendingPathComponent("notator.sqlite"))
        XCTAssertTrue(bridge.isReady)

        let notebookId = try XCTUnwrap(bridge.createNotebookWithSize(
            title: "PDF Regression",
            folderId: nil,
            surface: .purePaper,
            template: .blank,
            widthPt: 612,
            heightPt: 792
        ))
        let detail = try XCTUnwrap(bridge.getNotebookDetail(id: notebookId))
        var page0 = try XCTUnwrap(detail.pages.first)
        XCTAssertTrue(bridge.setPagePDFBackground(pageId: page0.id, pdfAssetId: imported.assetId, pdfPageIndex: 0))
        page0.pdfAssetId = imported.assetId
        page0.pdfPageIndex = 0
        XCTAssertTrue(bridge.openPage(id: page0.id))

        let renderer = try XCTUnwrap(
            MetalInkRenderer(device: device, tileCacheMaxBytes: tileCacheMaxBytes, pdfStore: pdfStore)
        )
        return TestFixture(
            tempDir: tempDir,
            pdfStore: pdfStore,
            imported: imported,
            bridge: bridge,
            notebookId: notebookId,
            page0: page0,
            renderer: renderer
        )
    }

    private func makeOffscreenTexture(device: MTLDevice, width: Int, height: Int) -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .shared
        return device.makeTexture(descriptor: desc)!
    }

    private func readPixel(_ tex: MTLTexture, x: Int, y: Int) -> RGBA8 {
        var bgra: [UInt8] = [0, 0, 0, 0]
        tex.getBytes(&bgra, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
        return RGBA8(r: bgra[2], g: bgra[1], b: bgra[0], a: bgra[3])
    }

    private func makeSample(x: Float, y: Float, t: Double) -> NotatorInputSample {
        NotatorInputSample(
            x: x,
            y: y,
            timestamp: t,
            force: 0.6,
            altitude: Float.pi * 0.4,
            azimuth_x: 1,
            azimuth_y: 0,
            roll_angle: 0,
            estimation_id: 0,
            is_predicted: 0,
            _pad: (0, 0, 0, 0, 0, 0, 0)
        )
    }

    private func drawStroke(
        bridge: NotatorBridge,
        points: [(Float, Float)],
        tStart: Double,
        commit: Bool = true
    ) -> NotatorRect {
        var dirty = bridge.strokeBegin(makeSample(x: points[0].0, y: points[0].1, t: tStart)).dirty_rect
        var batch: [NotatorInputSample] = []
        for i in 1..<points.count {
            batch.append(makeSample(x: points[i].0, y: points[i].1, t: tStart + Double(i) * 0.008))
        }
        dirty = unionRect(dirty, bridge.strokeAppend(batch).dirty_rect)
        if commit {
            dirty = unionRect(dirty, bridge.strokeEnd().dirty_rect)
        }
        return dirty
    }

    private func unionRect(_ a: NotatorRect, _ b: NotatorRect) -> NotatorRect {
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        return NotatorRect(
            min_x: min(a.min_x, b.min_x),
            min_y: min(a.min_y, b.min_y),
            max_x: max(a.max_x, b.max_x),
            max_y: max(a.max_y, b.max_y)
        )
    }

    private func makeFrameState(
        page: PageSummary,
        camera: CanvasCamera = CanvasCamera(offset: .zero, zoom: 1.0),
        viewSize: CGSize = CGSize(width: 612, height: 792),
        bridge: NotatorBridge,
        isDarkAppearance: Bool = false,
        toolSettings: ToolSettings = ToolSettings()
    ) -> MetalInkRenderer.FrameState {
        MetalInkRenderer.FrameState(
            page: page,
            pageLayouts: [],
            activePageIndex: 0,
            camera: camera,
            viewSize: viewSize,
            contentScale: 1.0,
            deskColor: SIMD4<Float>(0.95, 0.94, 0.91, 1.0),
            bridge: bridge,
            dissolvingVertices: [],
            hoverState: PencilHoverState(),
            straightedge: StraightedgeState(),
            isDarkAppearance: isDarkAppearance,
            toolSettings: toolSettings,
            currentTime: 1.0,
            lockedTileZoom: nil,
            allowTilePrefetch: false,
            pruneCache: true,
            benchmarkFrameId: -1
        )
    }

    /// Writes a 5-page PDF: pages 0..3 cover `/Rotate` 0/90/180/270; page 4 tests a non-zero `/CropBox`.
    private func writeFixturePDF(to url: URL) throws {
        let w = 612
        let h = 792
        let pages: [(mediaBox: String, cropBox: String?, rotate: Int, content: String)] = [
            ("[0 0 \(w) \(h)]", nil, 0,
             "1 1 1 rg 0 0 \(w) \(h) re f 0 0 0 rg 80 \(h - 150) 160 50 re f 0.9 0.1 0.1 rg 20 \(h - 80) 60 60 re f 0.1 0.2 0.9 rg \(w - 80) 20 60 60 re f\n"),
            ("[0 0 \(w) \(h)]", nil, 90,
             "1 1 1 rg 0 0 \(w) \(h) re f 0.9 0.1 0.1 rg 10 10 90 90 re f 0.1 0.2 0.9 rg \(w - 100) \(h - 100) 90 90 re f\n"),
            ("[0 0 \(w) \(h)]", nil, 180,
             "1 1 1 rg 0 0 \(w) \(h) re f 0.9 0.1 0.1 rg \(w - 100) 10 90 90 re f 0.1 0.2 0.9 rg 10 \(h - 100) 90 90 re f\n"),
            ("[0 0 \(w) \(h)]", nil, 270,
             "1 1 1 rg 0 0 \(w) \(h) re f 0.9 0.1 0.1 rg \(w - 100) \(h - 100) 90 90 re f 0.1 0.2 0.9 rg 10 10 90 90 re f\n"),
            // Page 4: MediaBox [0 0 712 892], CropBox [50 60 662 852] (effective size 612x792)
            ("[0 0 712 892]", "[50 60 662 852]", 0,
             "1 1 1 rg 0 0 712 892 re f 0.9 0.1 0.1 rg 70 \(60 + h - 80) 60 60 re f 0.1 0.2 0.9 rg \(50 + w - 80) 80 60 60 re f\n"),
        ]

        var pdf = "%PDF-1.4\n"
        var offsets: [Int] = [0]

        func addObject(_ body: String) {
            let id = offsets.count
            offsets.append(pdf.utf8.count)
            pdf += "\(id) 0 obj\n\(body)\nendobj\n"
        }

        let pageIds = (0..<pages.count).map { 3 + $0 * 2 }
        let kidsStr = pageIds.map { "\($0) 0 R" }.joined(separator: " ")

        addObject("<< /Type /Catalog /Pages 2 0 R >>")
        addObject("<< /Type /Pages /Kids [ \(kidsStr) ] /Count \(pages.count) >>")

        for (idx, item) in pages.enumerated() {
            let contentObjId = 4 + idx * 2
            let cropEntry = item.cropBox.map { " /CropBox \($0)" } ?? ""
            addObject("<< /Type /Page /Parent 2 0 R /MediaBox \(item.mediaBox)\(cropEntry) /Rotate \(item.rotate) /Contents \(contentObjId) 0 R >>")
            addObject("<< /Length \(item.content.utf8.count) >>\nstream\n\(item.content)endstream")
        }

        let xrefOffset = pdf.utf8.count
        pdf += "xref\n0 \(offsets.count)\n"
        pdf += "0000000000 65535 f \n"
        for i in 1..<offsets.count {
            pdf += String(format: "%010d 00000 n \n", offsets[i])
        }
        pdf += "trailer\n<< /Size \(offsets.count) /Root 1 0 R >>\nstartxref\n\(xrefOffset)\n%%EOF\n"
        try pdf.write(to: url, atomically: true, encoding: .utf8)
    }
}
