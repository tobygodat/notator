import CNotatorCore
import UIKit
import XCTest
@testable import NotatorApp

final class PDFSaveIntegrationTests: XCTestCase {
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

        let exported = try XCTUnwrap(store.exportNotebookPDF())
        defer { try? FileManager.default.removeItem(at: exported) }
        let pdf = try XCTUnwrap(CGPDFDocument(exported as CFURL))
        XCTAssertEqual(pdf.numberOfPages, 2)
        let reader = NotatorBridge(databaseURL: database)
        defer { reader.close() }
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
            XCTAssertLessThan(pixels[120 * 240 + 20], 60, "Original PDF mark")
            XCTAssertLessThan(pixels[120 * 240 + 120], 160, "Exported ink")
            XCTAssertGreaterThan(pixels[80 * 240 + 120], 235, "Untouched paper")

            let request = PageThumbnailCache.Request(
                pageID: sourcePage.id, size: pageBounds.size, scale: 1, revision: store.thumbnailRevision
            )
            defer { PageThumbnailCache.shared.invalidate(pageId: sourcePage.id) }
            let preview = await PageThumbnailCache.shared.thumbnail(bridge: storeBridge, request: request)
            bitmap.setFillColor(gray: 1, alpha: 1)
            bitmap.fill(pageBounds)
            bitmap.draw(try XCTUnwrap(preview?.cgImage), in: pageBounds)
            XCTAssertLessThan(pixels[120 * 240 + 20], 60, "PDF mark in preview")
            XCTAssertLessThan(pixels[120 * 240 + 120], 160, "Ink in preview")
            XCTAssertGreaterThan(pixels[80 * 240 + 120], 235, "Untouched paper in preview")
        }
    }
}
