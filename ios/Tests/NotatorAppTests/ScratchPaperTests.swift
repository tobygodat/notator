import SwiftUI
import UIKit
import XCTest
@testable import NotatorApp

@MainActor
final class ScratchPaperTests: XCTestCase {
    private final class Pencil: UITouch {
        var point = CGPoint.zero
        override var type: TouchType { .pencil }
        override func location(in view: UIView?) -> CGPoint { point }
        override func preciseLocation(in view: UIView?) -> CGPoint { point }
    }

    private func withStore(_ body: (NotatorStore, URL, UserDefaults) throws -> Void) throws {
        let key = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(key)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        let bridge = NotatorBridge(databaseURL: directory.appendingPathComponent("notes.sqlite"))
        let store = NotatorStore(bridge: bridge, defaults: defaults)
        defer {
            store.closeScratchPaper()
            bridge.close()
            defaults.removePersistentDomain(forName: key)
            try? FileManager.default.removeItem(at: directory)
        }
        try body(store, directory, defaults)
    }

    private func canvas(_ store: NotatorStore, width: CGFloat = 980) throws -> MetalInkCanvasUIView {
        let view = MetalInkCanvasUIView(store: store, page: try XCTUnwrap(store.activePage))
        store.attachCanvasView(view)
        view.frame = CGRect(x: 0, y: 0, width: width, height: 780)
        view.setNeedsLayout()
        view.layoutIfNeeded()
        return view
    }

    private func write(_ view: MetalInkCanvasUIView, from start: CGPoint) throws {
        let frame = try XCTUnwrap(view.pageLayouts.first).docFrame
        let pencil = Pencil()
        for step in 0...6 {
            pencil.point = view.camera.pageToScreen(
                CGPoint(x: frame.minX + start.x + CGFloat(step) * 10, y: frame.minY + start.y)
            )
            XCTAssertTrue(view.bounds.contains(pencil.point))
            if step == 0 {
                view.touchesBegan([pencil], with: nil)
            } else if step == 6 {
                view.touchesEnded([pencil], with: nil)
            } else {
                view.touchesMoved([pencil], with: nil)
            }
        }
    }

    func testScratchSurvivesDismissalAndRelaunchWithoutChangingTheNotebook() throws {
        try withStore { store, _, defaults in
            let notebook = try XCTUnwrap(store.activeNotebook)
            store.openScratchPaper()
            let paper = try XCTUnwrap(store.scratchPaper)
            XCTAssertTrue(paper.renderer === store.renderer)
            store.toolSettings.penTip = .fineliner
            XCTAssertEqual(paper.toolSettings.penTip, .fineliner)
            paper.selectTool(.pencil)
            XCTAssertEqual(store.toolSettings.activeTool, .pencil)
            XCTAssertFalse(store.notebookShortcuts.contains { $0.id == paper.activeNotebook?.id })
            let pad = try canvas(paper, width: 380)
            try write(pad, from: CGPoint(x: 78, y: 120))
            XCTAssertEqual(paper.bridge.pageStrokeCount(), 1)
            XCTAssertEqual(store.bridge.pageStrokeCount(), 0)
            paper.performUndo()
            XCTAssertEqual(paper.bridge.pageStrokeCount(), 0)
            paper.performRedo()
            XCTAssertEqual(paper.bridge.pageStrokeCount(), 1)
            store.addPageToActiveNotebook()
            XCTAssertTrue(paper === store.scratchPaper)
            XCTAssertTrue(store.closeScratchPaper())
            XCTAssertNil(store.scratchPaper)
            paper.bridge.close()
            store.openScratchPaper()
            XCTAssertEqual(store.scratchPaper?.bridge.pageStrokeCount(), 1)
            store.closeActiveNotebookToLibrary()
            XCTAssertNil(store.scratchPaper)
            let reopened = NotatorStore(bridge: NotatorBridge(databaseURL: store.bridge.databaseURL), defaults: defaults)
            defer { reopened.bridge.close() }
            XCTAssertEqual(reopened.activeNotebook?.id, notebook.id)
            reopened.openScratchPaper()
            XCTAssertEqual(reopened.scratchPaper?.bridge.pageStrokeCount(), 1)
            reopened.createNotebook(title: "Another note")
            XCTAssertNil(reopened.scratchPaper)
            reopened.openScratchPaper()
            XCTAssertEqual(reopened.scratchPaper?.bridge.pageStrokeCount(), 0)
        }
    }

    func testTemporaryEraserFollowsTheSharedDockWithoutSavingIt() throws {
        try withStore { store, _, _ in
            let main = try canvas(store)
            store.selectTool(.pen)
            store.openScratchPaper()
            let paper = try XCTUnwrap(store.scratchPaper)
            let pad = try canvas(paper, width: 380)
            // Tapping the active pen opened its settings. A hold must not
            // change tools behind a popover, and must work after dismissal.
            XCTAssertEqual(store.activePopover, .toolSettings(.pen))
            store.beginTemporaryEraser()
            XCTAssertFalse(store.isUsingTemporaryEraser)
            store.dismissPopoverIfNeeded()
            store.beginTemporaryEraser()
            XCTAssertEqual(pad.toolSettings.activeTool, .eraser)
            XCTAssertEqual(main.toolSettings.activeTool, .eraser)
            store.endTemporaryEraser()
            XCTAssertEqual(paper.toolSettings.activeTool, .pen)
            XCTAssertEqual(store.toolSettings.activeTool, .pen)
        }
    }

    func testMarginOnPaperIsWritableAfterRepeatedExtensionsAndReopen() throws {
        try withStore { store, _, _ in
            let original = try XCTUnwrap(store.activePage)
            let view = try canvas(store)
            defer { view.tearDownInputLoops() }
            store.extendRightMargin()
            store.extendRightMargin()
            let page = try XCTUnwrap(store.activePage)
            XCTAssertEqual(page.widthPoints, original.widthPoints)
            XCTAssertEqual(page.rightMarginPoints, 576)
            XCTAssertEqual(view.pageLayouts.first?.docFrame.width, CGFloat(page.canvasWidthPoints))
            let x = CGFloat(page.canvasWidthPoints) - 130
            try write(view, from: CGPoint(x: x, y: 300))
            store.flushPendingPageSave(force: true)
            let reader = NotatorBridge(databaseURL: store.bridge.databaseURL)
            defer { reader.close() }
            XCTAssertTrue(reader.openPage(id: page.id))
            XCTAssertEqual(reader.pageInfo(id: page.id)?.canvasWidthPoints, page.canvasWidthPoints)
            let strokes = try XCTUnwrap(reader.exportPageStrokes(pageId: page.id)).strokes
            XCTAssertEqual(strokes.count, 1)
            XCTAssertEqual(try XCTUnwrap(strokes.first?.points.first).x, Float(x), accuracy: 0.15)
        }
    }

    func testExportPreservesPDFScaleAndExtraInkButExcludesScratch() throws {
        try withStore { store, directory, _ in
            let file = directory.appendingPathComponent(UUID().uuidString + ".pdf")
            let rect = CGRect(x: 0, y: 0, width: 420, height: 480)
            try UIGraphicsPDFRenderer(bounds: rect).writePDF(to: file) { output in
                output.beginPage()
                output.cgContext.setFillColor(UIColor.black.cgColor)
                output.cgContext.fill(CGRect(x: 350, y: 230, width: 16, height: 20))
            }
            let originalBytes = try Data(contentsOf: file)
            store.importPDFAsNewNotebook(from: file)
            let original = try XCTUnwrap(store.activePage)
            let asset = try XCTUnwrap(original.pdfAssetId)
            defer { PDFDocumentStore.shared.deleteAsset(assetId: asset) }
            store.toolSettings.penTip = .fineliner
            store.toolSettings.activeStrokeWidthMM = 2
            let view = try canvas(store)
            defer { view.tearDownInputLoops() }
            store.extendRightMargin()
            try write(view, from: CGPoint(x: 510, y: 240))
            store.openScratchPaper()
            let pad = try canvas(XCTUnwrap(store.scratchPaper), width: 380)
            try write(pad, from: CGPoint(x: 90, y: 240))
            let url = try XCTUnwrap(store.exportNotebookPDF())
            defer { try? FileManager.default.removeItem(at: url) }
            XCTAssertEqual(try Data(contentsOf: file), originalBytes)
            let pdf = try XCTUnwrap(CGPDFDocument(url as CFURL))
            XCTAssertEqual(pdf.numberOfPages, 1)
            let page = try XCTUnwrap(pdf.page(at: 1))
            XCTAssertEqual(page.getBoxRect(.mediaBox).size, CGSize(width: 708, height: 480))
            let bitmap = try XCTUnwrap(CGContext(
                data: nil, width: 708, height: 480, bitsPerComponent: 8, bytesPerRow: 708,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            ))
            bitmap.drawPDFPage(page)
            let pixels = try XCTUnwrap(bitmap.data).assumingMemoryBound(to: UInt8.self)
            XCTAssertLessThan(pixels[240 * 708 + 358], 60, "Original PDF mark")
            XCTAssertLessThan(pixels[240 * 708 + 535], 160, "Writing in margin")
            XCTAssertGreaterThan(pixels[240 * 708 + 118], 235, "Private scratch excluded")
            XCTAssertGreaterThan(pixels[240 * 708 + 665], 235, "Unmarked margin")
        }
    }

    func testEditorShowsBothCanvasesSideBySideOrStacked() throws {
        try withStore { store, _, _ in
            store.openScratchPaper()
            let paper = try XCTUnwrap(store.scratchPaper)
            for size in [CGSize(width: 1024, height: 768), CGSize(width: 460, height: 820)] {
                let host = UIHostingController(rootView: EditorCanvasScreen(store: store, reservesSidebarToggle: true))
                let window = UIWindow(frame: CGRect(origin: .zero, size: size))
                window.rootViewController = host
                window.isHidden = false
                defer { window.isHidden = true }
                host.view.frame = window.bounds
                host.view.setNeedsLayout()
                host.view.layoutIfNeeded()
                let main = try XCTUnwrap(store.canvasView)
                let side = try XCTUnwrap(paper.canvasView)
                let mainFrame = main.convert(main.bounds, to: host.view)
                let sideFrame = side.convert(side.bounds, to: host.view)
                RunLoop.main.run(until: Date().addingTimeInterval(0.12))
                let image = UIGraphicsImageRenderer(size: size).image { context in
                    host.view.layer.render(in: context.cgContext)
                }
                let capture = XCTAttachment(image: image)
                capture.name = "Scratch paper at \(Int(size.width)) pt"
                capture.lifetime = .keepAlways
                add(capture)
                XCTAssertGreaterThan(sideFrame.width, 240)
                XCTAssertGreaterThan(sideFrame.height, 180)
                XCTAssertFalse(mainFrame.intersects(sideFrame))
                if size.width > 680 {
                    XCTAssertLessThanOrEqual(mainFrame.maxX, sideFrame.minX)
                } else {
                    XCTAssertLessThanOrEqual(mainFrame.maxY, sideFrame.minY)
                }
            }
        }
    }
}
