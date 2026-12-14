import CNotatorCore
import UIKit
import XCTest
@testable import NotatorApp

final class PDFSaveIntegrationTests: XCTestCase {
    @MainActor
    func testExistingNotePreservesMixedTemplatesWhenRecoloringAllPages() throws {
        let id = UUID().uuidString
        let database = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        let bridge = NotatorBridge(databaseURL: database)
        defer {
            bridge.close()
            defaults.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: database)
        }
        let store = NotatorStore(bridge: bridge, defaults: defaults)
        let notebook = try XCTUnwrap(store.activeNotebook)
        store.addPageToActiveNotebook(template: .grid)
        store.updateActivePageAppearance(template: .blank)
        store.updateActivePageAppearance(surface: .sepia, allPages: true)
        let reopened = try XCTUnwrap(bridge.getNotebookDetail(id: notebook.id))
        XCTAssertEqual(reopened.pages.map(\.paperSurface), [.sepia, .sepia])
        XCTAssertEqual(reopened.pages.map(\.template), [.dotted, .blank])
    }

    @MainActor
    func testExportImmediatelyAfterEditingImportedPages() async throws {
        let id = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        defer {
            defaults.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: directory)
        }
        let fixture = directory.appendingPathComponent("\(id).pdf")
        let pageBounds = CGRect(x: 0, y: 0, width: 240, height: 240)
        try UIGraphicsPDFRenderer(bounds: pageBounds).writePDF(to: fixture) { renderer in
            for _ in 0..<2 {
                renderer.beginPage()
                renderer.cgContext.setFillColor(UIColor.white.cgColor)
                renderer.cgContext.fill(pageBounds)
                renderer.cgContext.setFillColor(UIColor.black.cgColor)
                renderer.cgContext.fill(CGRect(x: 16, y: 116, width: 8, height: 8))
            }
        }
        let database = directory.appendingPathComponent("notes.sqlite")
        let storeBridge = NotatorBridge(databaseURL: database)
        defer { storeBridge.close() }
        let store = NotatorStore(bridge: storeBridge, defaults: defaults)
        store.importPDFAsNewNotebook(from: fixture)
        let notebook = try XCTUnwrap(store.activeNotebook)
        let asset = try XCTUnwrap(notebook.pages.first?.pdfAssetId)
        defer { PDFDocumentStore.shared.deleteAsset(assetId: asset) }
        XCTAssertEqual(notebook.pages.count, 2)

        for index in notebook.pages.indices {
            store.selectPage(at: index)
            if index == 1 {
                var graphite = ToolSettings()
                graphite.activeTool = .pencil
                graphite.activeStrokeWidthMM = 2
                store.bridge.setBrush(graphite.toCBrushConfig(for: .purePaper))
            }
            var point = NotatorInputSample()
            point.x = 70
            point.y = 120
            point.force = 0.8
            point.altitude = .pi / 2
            point.timestamp = 1
            _ = store.bridge.strokeBegin(point)
            point.x = 170
            point.timestamp += 0.2
            _ = store.bridge.strokeAppend([point])
            _ = store.bridge.strokeEnd()
            store.scheduleDebouncedPageSave()
        }

        // A scroll can expose the previous page before the ink engine switches.
        store.updateVisiblePageIndexDuringScroll(index: 0)
        store.updateActivePageAppearance(template: .dotted)
        XCTAssertTrue(store.commitActivePageOpenIfNeeded())
        XCTAssertTrue(store.bridge.canUndo(), "Paper changes must retain page one’s undo history")
        store.selectPage(at: 1)
        store.updateActivePageAppearance(surface: .warmCharcoalDark)
        store.updateActivePageAppearance(template: .grid, allPages: true)
        XCTAssertEqual(store.activeNotebook?.pages.map(\.paperSurface), [.purePaper, .warmCharcoalDark])
        XCTAssertEqual(store.activeNotebook?.pages.map(\.template), [.grid, .grid])
        XCTAssertTrue(store.bridge.canUndo())

        let exported = try XCTUnwrap(store.exportNotebookPDF())
        defer { try? FileManager.default.removeItem(at: exported) }
        let pdf = try XCTUnwrap(CGPDFDocument(exported as CFURL))
        XCTAssertEqual(pdf.numberOfPages, 2)
        let reader = NotatorBridge(databaseURL: database)
        defer { reader.close() }
        let reopened = try XCTUnwrap(reader.getNotebookDetail(id: notebook.id))
        XCTAssertEqual(reopened.pages.map(\.paperSurface), [.purePaper, .warmCharcoalDark])
        XCTAssertEqual(reopened.pages.map(\.template), [.grid, .grid])
        XCTAssertEqual(reopened.pages.map(\.pdfAssetId), [asset, asset])
        XCTAssertEqual(reopened.pages.map(\.pdfPageIndex), [0, 1])
        for (index, sourcePage) in notebook.pages.enumerated() {
            XCTAssertTrue(reader.openPage(id: sourcePage.id))
            XCTAssertEqual(reader.pageStrokeCount(), 1)
            let page = try XCTUnwrap(pdf.page(at: index + 1))
            let bitmap = try XCTUnwrap(CGContext(
                data: nil, width: 240, height: 240, bitsPerComponent: 8, bytesPerRow: 240,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            ))
            bitmap.drawPDFPage(page)
            let pixels = try XCTUnwrap(bitmap.data).assumingMemoryBound(to: UInt8.self)
            let dark = index == 1
            let mark = pixels[120 * 240 + 20]
            let ink = pixels[120 * 240 + 120]
            let paper = (75...95).map { Int(pixels[$0 * 240 + 120]) }
            XCTAssertTrue(dark ? mark > 230 : mark < 60, "Original PDF mark: \(mark)")
            XCTAssertTrue(dark ? ink > 160 : ink < 160, "Exported ink: \(ink)")
            XCTAssertTrue(dark ? paper[0] < 60 : paper[0] > 230, "Paper: \(paper)")
            XCTAssertGreaterThan(try XCTUnwrap(paper.max()) - XCTUnwrap(paper.min()), 3, "Grid: \(paper)")
            if dark {
                XCTAssertLessThan(ink, 220, "Overlapping segments must retain graphite opacity on charcoal")
            }

            let request = PageThumbnailCache.Request(
                pageID: sourcePage.id, size: pageBounds.size, scale: 1, revision: store.thumbnailRevision
            )
            defer { PageThumbnailCache.shared.invalidate(pageId: sourcePage.id) }
            let preview = await PageThumbnailCache.shared.thumbnail(bridge: storeBridge, request: request)
            bitmap.setFillColor(gray: 1, alpha: 1)
            bitmap.fill(pageBounds)
            bitmap.draw(try XCTUnwrap(preview?.cgImage), in: pageBounds)
            let previewMark = pixels[120 * 240 + 20]
            let previewInk = pixels[120 * 240 + 120]
            XCTAssertTrue(dark ? previewMark > 230 : previewMark < 60, "PDF mark in preview")
            XCTAssertTrue(dark ? previewInk > 160 : previewInk < 160, "Ink in preview")
            XCTAssertTrue(dark ? pixels[80 * 240 + 120] < 60 : pixels[80 * 240 + 120] > 220)
        }
    }
}
