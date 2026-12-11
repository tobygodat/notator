import CoreGraphics
import Foundation
import UIKit
import XCTest
@testable import NotatorApp

final class WritingStripTests: XCTestCase {
    // MARK: - Pure Geometry, Template Metrics & Auto-Advance

    func testTemplateAndPDFPageMetricsMatchPaperGeometry() {
        let ruledNarrow = WritingStripPageMetrics.metrics(
            pageSize: CGSize(width: 612, height: 792),
            template: .ruledNarrow,
            hasPDFBackground: false
        )
        XCTAssertEqual(ruledNarrow.lineHeight, 18.425, accuracy: 0.01)
        XCTAssertEqual(ruledNarrow.leftMargin, 68.0, accuracy: 0.01)
        XCTAssertEqual(ruledNarrow.topStart, 64.0, accuracy: 0.01)

        let ruledStandard = WritingStripPageMetrics.metrics(
            pageSize: CGSize(width: 612, height: 792),
            template: .ruledStandard,
            hasPDFBackground: false
        )
        XCTAssertEqual(ruledStandard.lineHeight, 22.677, accuracy: 0.01)

        let blank = WritingStripPageMetrics.metrics(
            pageSize: CGSize(width: 612, height: 792),
            template: .blank,
            hasPDFBackground: false
        )
        XCTAssertEqual(blank.lineHeight, 28.0, accuracy: 0.01)
        XCTAssertFalse(blank.preservesTemplateLeftMargin)

        let cornell = WritingStripPageMetrics.metrics(
            pageSize: CGSize(width: 612, height: 792),
            template: .cornell,
            hasPDFBackground: false
        )
        XCTAssertNotNil(cornell.cueColumnX)
        XCTAssertNotNil(cornell.summaryDividerY)
        XCTAssertGreaterThan(cornell.leftMargin, cornell.cueColumnX ?? 0)

        let pdf = WritingStripPageMetrics.metrics(
            pageSize: CGSize(width: 792, height: 612),
            template: .blank,
            hasPDFBackground: true
        )
        XCTAssertGreaterThanOrEqual(pdf.lineHeight, 22)
        XCTAssertLessThanOrEqual(pdf.lineHeight, 32)
        XCTAssertGreaterThan(pdf.rightMargin, pdf.leftMargin)
    }

    func testStripCameraCoordinateRoundTripAcrossZoomAndCenteredNarrowPage() {
        let stripSizes: [CGSize] = [
            CGSize(width: 1160, height: 200),
            CGSize(width: 788, height: 180),
            CGSize(width: 340, height: 124),
        ]
        let zooms: [CGFloat] = [1.5, 2.6, 4.0]

        for size in stripSizes {
            for zoom in zooms {
                var state = WritingStripState(
                    pageSize: CGSize(width: 612, height: 792),
                    template: .ruledStandard,
                    hasPDFBackground: false,
                    windowOrigin: CGPoint(x: 90, y: 140),
                    zoom: zoom
                )
                state.clampOrigin(for: size)
                let cam = state.camera(for: size)

                let sampleViewPt = CGPoint(x: size.width * 0.42, y: size.height * 0.58)
                let pagePt = cam.screenToPage(sampleViewPt)
                let backViewPt = cam.pageToScreen(pagePt)
                XCTAssertEqual(backViewPt.x, sampleViewPt.x, accuracy: 0.001)
                XCTAssertEqual(backViewPt.y, sampleViewPt.y, accuracy: 0.001)

                let target = state.targetRectInPage(for: size)
                XCTAssertGreaterThanOrEqual(target.minX, -0.01)
                XCTAssertGreaterThanOrEqual(target.minY, -0.01)
                XCTAssertLessThanOrEqual(target.maxX, 612.01)
                XCTAssertLessThanOrEqual(target.maxY, 792.01)
            }
        }
    }

    func testAutoAdvanceSlidesAcrossAndWrapsDownRuledPage() {
        let page = PageSummary(
            id: "p-ruled",
            notebookId: "nb-1",
            pageIndex: 0,
            paperSurface: .warmAlabaster,
            template: .ruledStandard,
            widthPoints: 612,
            heightPoints: 792
        )
        let stripSize = CGSize(width: 780, height: 180)
        var state = WritingStripState.initial(for: page, stripViewSize: stripSize, zoom: 2.6)
        let startOrigin = state.windowOrigin

        // Stroke entirely in left half -> no auto-advance
        let leftRect = state.targetRectInPage(for: stripSize)
        let noAdvance = state.evaluateAutoAdvance(
            strokeMinPageX: leftRect.minX + 10,
            strokeMaxPageX: leftRect.minX + leftRect.width * 0.45,
            stripViewSize: stripSize
        )
        XCTAssertEqual(noAdvance, .none)

        // Stroke entering right advance zone -> slides right with context overlap
        let triggerX = state.advanceZoneStartPageX(for: stripSize) + 12
        let slideDecision = state.evaluateAutoAdvance(
            strokeMinPageX: triggerX - 30,
            strokeMaxPageX: triggerX,
            stripViewSize: stripSize
        )
        guard case .slideRight(let slidOrigin) = slideDecision else {
            return XCTFail("Expected .slideRight, got \(slideDecision)")
        }
        XCTAssertGreaterThan(slidOrigin.x, startOrigin.x + 40)
        XCTAssertEqual(slidOrigin.y, startOrigin.y, accuracy: 0.01)
        // Trailing stroke edge should remain visible in the left overlap zone
        XCTAssertGreaterThan(triggerX, slidOrigin.x)

        // Advance to right edge of page, then trigger line wrap
        state.windowOrigin = CGPoint(x: state.maxOrigin(for: stripSize).x, y: startOrigin.y)
        let rightEdgeTrigger = state.advanceZoneStartPageX(for: stripSize) + 15
        let wrapDecision = state.evaluateAutoAdvance(
            strokeMinPageX: rightEdgeTrigger - 20,
            strokeMaxPageX: rightEdgeTrigger,
            stripViewSize: stripSize
        )
        guard case .nextLine(let nextLineOrigin) = wrapDecision else {
            return XCTFail("Expected .nextLine, got \(wrapDecision)")
        }
        XCTAssertEqual(nextLineOrigin.x, startOrigin.x, accuracy: 0.5)
        XCTAssertEqual(nextLineOrigin.y, startOrigin.y + CGFloat(page.template.spacingPoints), accuracy: 0.1)
    }

    func testLastWindowUsesRemainingPaperAndNeverWrapsOntoWrittenLine() {
        var state = WritingStripState(
            pageSize: CGSize(width: 612, height: 792), template: .ruledStandard,
            hasPDFBackground: false, windowOrigin: .zero
        )
        for size in [CGSize(width: 780, height: 180), CGSize(width: 1700, height: 180)] {
            let end = state.maxOrigin(for: size)
            state.windowOrigin = CGPoint(x: end.x, y: 80)
            let trigger = state.advanceZoneStartPageX(for: size)
            XCTAssertGreaterThan(trigger, 560)
            XCTAssertEqual(state.evaluateAutoAdvance(
                strokeMinPageX: 500, strokeMaxPageX: 540, stripViewSize: size
            ), .none)
            guard case .nextLine = state.evaluateAutoAdvance(
                strokeMinPageX: 560, strokeMaxPageX: trigger, stripViewSize: size
            ) else { return XCTFail("Expected return near the ruled margin") }
            for y in [end.y - 2, end.y] {
                state.windowOrigin.y = y
                XCTAssertEqual(state.evaluateAutoAdvance(
                    strokeMinPageX: 560, strokeMaxPageX: 590, stripViewSize: size
                ), .none)
            }
        }
    }

    func testAutoAdvanceDisabledAndPDFCustomColumnPreserved() {
        let pdfPage = PageSummary(
            id: "p-pdf",
            notebookId: "nb-pdf",
            pageIndex: 0,
            paperSurface: .purePaper,
            template: .blank,
            widthPoints: 612,
            heightPoints: 792,
            pdfAssetId: "pdf_demo",
            pdfPageIndex: 0
        )
        let stripSize = CGSize(width: 640, height: 170)
        var state = WritingStripState.initial(for: pdfPage, stripViewSize: stripSize, zoom: 2.6)

        // User drags target box to column X=210 on PDF form
        state.moveOrigin(to: CGPoint(x: 210, y: 120), stripViewSize: stripSize, updateReturnMargin: true)
        XCTAssertEqual(state.returnMarginX, 210, accuracy: 0.1)

        // Wrapping at right edge returns to column X=210 and advances by PDF lineHeight
        state.windowOrigin.x = state.maxOrigin(for: stripSize).x
        let wrap = state.evaluateAutoAdvance(
            strokeMinPageX: 540,
            strokeMaxPageX: 580,
            stripViewSize: stripSize
        )
        guard case .nextLine(let nextOrigin) = wrap else {
            return XCTFail("Expected PDF .nextLine, got \(wrap)")
        }
        XCTAssertEqual(nextOrigin.x, 210, accuracy: 0.5)
        XCTAssertEqual(nextOrigin.y, 120 + state.pageMetrics.lineHeight, accuracy: 0.1)

        // Disabling auto-advance suppresses all triggers
        state.isAutoAdvanceEnabled = false
        XCTAssertEqual(
            state.evaluateAutoAdvance(strokeMinPageX: 540, strokeMaxPageX: 590, stripViewSize: stripSize),
            .none
        )
    }

    func testRotationNarrowResizeAndZoomAnchorStayClamped() {
        let page = PageSummary(id: "p-1", notebookId: "nb-1", template: .blank, widthPoints: 612, heightPoints: 792)
        let landscapeStrip = CGSize(width: 1120, height: 200)
        let narrowStrip = CGSize(width: 330, height: 124)

        var state = WritingStripState.initial(for: page, stripViewSize: landscapeStrip, zoom: 2.6)
        state.moveOrigin(to: CGPoint(x: 150, y: 300), stripViewSize: landscapeStrip, updateReturnMargin: false)

        // Zoom anchor pins the exact page coordinate under the pinch midpoint
        let anchor = CGPoint(x: 420, y: 90)
        let beforePage = state.camera(for: landscapeStrip).screenToPage(anchor)
        state.setZoom(3.6, anchorViewPoint: anchor, stripViewSize: landscapeStrip)
        let afterPage = state.camera(for: landscapeStrip).screenToPage(anchor)
        XCTAssertEqual(afterPage.x, beforePage.x, accuracy: 0.5)
        XCTAssertEqual(afterPage.y, beforePage.y, accuracy: 0.5)

        // Adapt to narrow Slide Over size without losing focus or going out of bounds
        state.adaptToLayoutChange(oldStripViewSize: landscapeStrip, newStripViewSize: narrowStrip)
        let target = state.targetRectInPage(for: narrowStrip)
        XCTAssertGreaterThanOrEqual(target.minX, 0)
        XCTAssertGreaterThanOrEqual(target.minY, 0)
        XCTAssertLessThanOrEqual(target.maxX, 612.01)
        XCTAssertLessThanOrEqual(target.maxY, 792.01)
        XCTAssertGreaterThan(WritingStripState.panelHeight(for: CGSize(width: 375, height: 640)), 160)
        XCTAssertEqual(WritingStripState.reservedBottomHeight(for: CGSize(width: 1024, height: 768), isVisible: false), 0)
    }

    // MARK: - Real Drawing Path (Strip View -> Shared Rust Engine -> Undo/Storage/Viewport)

    @MainActor
    func testStripStrokeEntersSharedInkUndoStorageAndAutoAdvancePipeline() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        let dbURL = directory.appendingPathComponent("strip-test.sqlite3")
        let bridge = NotatorBridge(databaseURL: dbURL)
        defer { bridge.close() }
        let store = NotatorStore(bridge: bridge, defaults: defaults)
        let page = try XCTUnwrap(store.activePage)

        // Mount main canvas with reserved bottom height for the Writing Strip
        let mainCanvas = MetalInkCanvasUIView(store: store, page: page)
        store.attachCanvasView(mainCanvas)
        mainCanvas.frame = CGRect(x: 0, y: 0, width: 1024, height: 768)
        mainCanvas.setNeedsLayout()
        mainCanvas.layoutIfNeeded()

        let fullUsable = mainCanvas.usableViewportRect(excludingWritingStrip: true)
        let posBeforeStrip = try XCTUnwrap(mainCanvas.position(in: page.notebookId))
        let reserved = WritingStripState.reservedBottomHeight(for: mainCanvas.bounds.size, isVisible: true)
        mainCanvas.writingStripReservedBottomHeight = reserved
        let stripAdjustedUsable = mainCanvas.usableViewportRect(excludingWritingStrip: false)
        XCTAssertEqual(fullUsable.height - stripAdjustedUsable.height, reserved, accuracy: 1.0)
        XCTAssertEqual(mainCanvas.usableViewportRect(excludingWritingStrip: true).height, fullUsable.height, accuracy: 0.5)
        let posWithStrip = try XCTUnwrap(mainCanvas.position(in: page.notebookId))
        XCTAssertEqual(posWithStrip.relativeZoom, posBeforeStrip.relativeZoom, accuracy: 0.001)

        // Fit-width zoom should also report identical relativeZoom with or without the strip open
        mainCanvas.writingStripReservedBottomHeight = 0
        mainCanvas.fitToWidth(animated: false)
        let fitWidthBeforeStrip = try XCTUnwrap(mainCanvas.position(in: page.notebookId))
        mainCanvas.writingStripReservedBottomHeight = reserved
        let fitWidthWithStrip = try XCTUnwrap(mainCanvas.position(in: page.notebookId))
        XCTAssertEqual(fitWidthWithStrip.relativeZoom, fitWidthBeforeStrip.relativeZoom, accuracy: 0.001)

        // Mount Writing Strip view
        store.setWritingStripVisible(true)
        let stripView = WritingStripCanvasUIView(store: store, page: page)
        store.attachWritingStripView(stripView)
        stripView.frame = CGRect(x: 0, y: 0, width: 780, height: 180)
        stripView.setNeedsLayout()
        stripView.layoutIfNeeded()

        let startOrigin = stripView.stripState.windowOrigin
        let cam = stripView.stripState.camera(for: stripView.bounds.size)

        // Draw a stroke in strip view coordinates extending into the right-hand auto-advance zone
        let viewPts: [CGPoint] = [
            CGPoint(x: 120, y: 80),
            CGPoint(x: 360, y: 84),
            CGPoint(x: 640, y: 82),
        ]
        let expectedStartPage = cam.screenToPage(viewPts[0])
        let expectedEndPage = cam.screenToPage(viewPts[2])

        XCTAssertEqual(store.bridge.pageStrokeCount(), 0)
        let decision = stripView.commitSyntheticStripStroke(
            viewPoints: viewPts,
            evaluateAutoAdvanceNow: true
        )

        // 1. Stroke entered the shared Rust document at exact page coordinates
        XCTAssertEqual(store.bridge.pageStrokeCount(), 1)
        let exported = try XCTUnwrap(store.bridge.exportPageStrokes(pageId: page.id))
        XCTAssertEqual(exported.strokes.count, 1)
        let firstPt = try XCTUnwrap(exported.strokes[0].points.first)
        let lastPt = try XCTUnwrap(exported.strokes[0].points.last)
        XCTAssertEqual(CGFloat(firstPt.x), expectedStartPage.x, accuracy: 4.0)
        XCTAssertEqual(CGFloat(firstPt.y), expectedStartPage.y, accuracy: 4.0)
        XCTAssertEqual(CGFloat(lastPt.x), expectedEndPage.x, accuracy: 4.0)
        XCTAssertEqual(CGFloat(lastPt.y), expectedEndPage.y, accuracy: 4.0)

        // 2. Auto-advance moved the writing window right
        if case .slideRight(let slid) = decision {
            XCTAssertGreaterThan(slid.x, startOrigin.x)
            XCTAssertEqual(stripView.stripState.windowOrigin.x, slid.x, accuracy: 0.5)
        } else {
            XCTFail("Expected .slideRight after writing into advance zone, got \(decision)")
        }

        // 3. Shared Undo / Redo works identically
        XCTAssertTrue(store.canUndo)
        store.performUndo()
        XCTAssertEqual(store.bridge.pageStrokeCount(), 0)
        XCTAssertTrue(store.canRedo)
        store.performRedo()
        XCTAssertEqual(store.bridge.pageStrokeCount(), 1)

        // 4. Persists cleanly through SQLite storage
        store.flushPendingPageSave(force: true)
        let reopenedBridge = NotatorBridge(databaseURL: dbURL)
        defer { reopenedBridge.close() }
        XCTAssertTrue(reopenedBridge.openPage(id: page.id))
        XCTAssertEqual(reopenedBridge.pageStrokeCount(), 1)

        // 5. Page switch updates strip cleanly and restores saved origin when switching back
        let savedPage1Origin = stripView.stripState.windowOrigin
        store.addPageToActiveNotebook()
        let page2 = try XCTUnwrap(store.activePage)
        XCTAssertNotEqual(page2.id, page.id)
        stripView.syncFromStore(
            page: page2,
            toolSettings: store.toolSettings,
            isAutoAdvanceEnabled: store.writingStripAutoAdvance,
            targetZoom: store.writingStripZoom
        )
        XCTAssertEqual(stripView.currentPage.id, page2.id)

        store.selectPage(at: 0)
        stripView.syncFromStore(
            page: page,
            toolSettings: store.toolSettings,
            isAutoAdvanceEnabled: store.writingStripAutoAdvance,
            targetZoom: store.writingStripZoom
        )
        XCTAssertEqual(stripView.stripState.windowOrigin.x, savedPage1Origin.x, accuracy: 0.5)

        // A scroll updates the visible strip before the main canvas has settled on page 2.
        store.updateVisiblePageIndexDuringScroll(index: 1)
        stripView.syncFromStore(
            page: page2,
            toolSettings: store.toolSettings,
            isAutoAdvanceEnabled: false,
            targetZoom: store.writingStripZoom
        )
        XCTAssertEqual(bridge.pageStrokeCount(), 1, "Scrolling must leave page 1 open")
        stripView.commitSyntheticStripStroke(viewPoints: viewPts)
        XCTAssertEqual(try XCTUnwrap(bridge.exportPageStrokes(pageId: page.id)).strokes.count, 1)
        XCTAssertEqual(try XCTUnwrap(bridge.exportPageStrokes(pageId: page2.id)).strokes.count, 1)
        store.performUndo()
        XCTAssertEqual(bridge.pageStrokeCount(), 0)
        store.performRedo()
        XCTAssertEqual(bridge.pageStrokeCount(), 1)
        store.flushPendingPageSave(force: true)
        let reader = NotatorBridge(databaseURL: dbURL)
        defer { reader.close() }
        for id in [page.id, page2.id] {
            XCTAssertTrue(reader.openPage(id: id))
            XCTAssertEqual(reader.pageStrokeCount(), 1)
        }

        // A missing destination must never send an edit to the page still open in Rust.
        store.selectPage(at: 0)
        XCTAssertTrue(bridge.deletePage(id: page2.id))
        store.updateVisiblePageIndexDuringScroll(index: 1)
        store.whisperToastText = nil
        stripView.commitSyntheticStripStroke(viewPoints: viewPts)
        XCTAssertFalse(store.isWritingStripStrokeActive)
        XCTAssertNotNil(store.whisperToastText)
        XCTAssertEqual(bridge.pageStrokeCount(), 1)
        store.performUndo()
        XCTAssertEqual(bridge.pageStrokeCount(), 1)
        store.clearActivePage()
        XCTAssertEqual(bridge.pageStrokeCount(), 1)
        store.selectPage(at: 0)
        store.performUndo()
        XCTAssertEqual(bridge.pageStrokeCount(), 0)
        store.performRedo()
        XCTAssertEqual(bridge.pageStrokeCount(), 1)

        // 6. Clean dismissal and teardown
        stripView.tearDown()
        store.detachWritingStripView(stripView)
        store.setWritingStripVisible(false)
        XCTAssertFalse(store.isWritingStripVisible)
        XCTAssertFalse(store.isWritingStripStrokeActive)
    }
}
