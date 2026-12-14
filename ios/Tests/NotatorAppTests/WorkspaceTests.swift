import SwiftUI
import UIKit
import XCTest
@testable import NotatorApp

final class WorkspaceTests: XCTestCase {
    @MainActor
    func testPenDockFitsSplitViewAndLeavesRoomForTheWritingStrip() throws {
        let id = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: directory)
        }
        let bridge = NotatorBridge(databaseURL: directory.appendingPathComponent("test.sqlite3"))
        defer { bridge.close() }
        let store = NotatorStore(bridge: bridge, defaults: defaults)
        store.toolSettings.penCustomInkRGBA8 = 0xAA5511FF
        store.toolSettings.selectedHighlighterIndex = 4
        store.renameNotebook(id: try XCTUnwrap(store.activeNotebook?.id), newTitle: "Differential equations and their applications")
        for width: CGFloat in [320, 390, 520, 834] {
            let size = CGSize(width: width, height: 1024)
            let dock = FloatingPenDock(store: store, containerSize: size)
            let fitted = UIHostingController(rootView: dock).sizeThatFits(in: size)
            let insets = dock.edgePadding
            XCTAssertLessThanOrEqual(fitted.width + insets.leading + insets.trailing, width, "Editor width \(width)")
            XCTAssertGreaterThanOrEqual(fitted.width, (width >= 520 ? 11 : 7) * 44)
            XCTAssertEqual(fitted.height, 58)
            let topBar = FloatingTopBar(store: store, availableWidth: width, reservesSidebarToggle: true)
            XCTAssertLessThanOrEqual(UIHostingController(rootView: topBar).sizeThatFits(in: size).width, width)
            if width == 834 { XCTAssertEqual(fitted.width, 570) }
        }

        XCTAssertEqual(store.toolSettings.penCustomInkRGBA8, 0xAA5511FF)
        store.dockEdge = .right
        store.selectTool(.highlighter)
        store.setWritingStripVisible(true)
        for height: CGFloat in [480, 600, 1024] {
            let size = CGSize(width: 834, height: height)
            let strip = WritingStripState.reservedBottomHeight(for: size, isVisible: true)
            let available = height - strip - 3 * NotatorTokens.Layout.chromeInset - NotatorTokens.Layout.topPillHeight
            let dock = FloatingPenDock(store: store, containerSize: size)
            let fitted = UIHostingController(rootView: dock).sizeThatFits(in: size)
            XCTAssertLessThanOrEqual(fitted.height, available)
            XCTAssertGreaterThanOrEqual(max(fitted.width, fitted.height), 7 * 44)
            XCTAssertEqual(dock.edge, height >= 600 ? .right : .bottom)
            XCTAssertEqual(dock.edgePadding.bottom, strip + NotatorTokens.Layout.chromeInset)
            XCTAssertLessThanOrEqual(fitted.height + dock.edgePadding.top + dock.edgePadding.bottom, height)
            XCTAssertEqual(fitted.width == 58, height >= 600)
            XCTAssertEqual(store.dockEdge, .right, "A transient resize must preserve the preferred edge")
            XCTAssertEqual(store.toolSettings.selectedHighlighterIndex, 4)
        }
    }

    @MainActor
    func testNotebookAndPenSetupSurviveReopen() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let database = directory.appendingPathComponent("notator.sqlite3")
        let bridge = NotatorBridge(databaseURL: database)
        defer { bridge.close() }
        let store = NotatorStore(bridge: bridge, defaults: defaults)
        store.dockEdge = .left
        store.toolSettings.cleanInk = false
        store.toolSettings.penCustomInkRGBA8 = 0xAA5511FF
        store.saveCurrentAsPenPreset(at: 0)
        store.selectTool(.pencil)
        store.addPageToActiveNotebook()

        let page = try XCTUnwrap(store.activePage)
        let original = canvas(for: store, page: page)
        original.fitToWidth(animated: false)
        let expected = try XCTUnwrap(original.position(in: page.notebookId))
        store.saveWorkspacePreferences()

        let reopenedBridge = NotatorBridge(databaseURL: database)
        defer { reopenedBridge.close() }
        let reopened = NotatorStore(bridge: reopenedBridge, defaults: defaults)
        XCTAssertEqual(reopened.dockEdge, .left)
        XCTAssertEqual(reopened.toolSettings, store.toolSettings)
        let restored = try XCTUnwrap(reopened.activePage)
        XCTAssertEqual(restored.id, page.id)
        let reloadedCanvas = canvas(for: reopened, page: restored)
        let actual = try XCTUnwrap(reloadedCanvas.position(in: restored.notebookId))
        XCTAssertEqual(actual.relativeZoom, expected.relativeZoom, accuracy: 0.001)
        XCTAssertEqual(actual.pageCenter.x, expected.pageCenter.x, accuracy: 0.1)
        XCTAssertEqual(actual.pageCenter.y, expected.pageCenter.y, accuracy: 0.1)
        reopened.applyPenPreset(at: 0)
        XCTAssertEqual(reopened.toolSettings.penCustomInkRGBA8, 0xAA5511FF)
        XCTAssertFalse(reopened.toolSettings.cleanInk)
    }

    @MainActor
    func testSystemPencilActionsUseSelectedToolsAndPalettes() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let bridge = NotatorBridge(databaseURL: directory.appendingPathComponent("notator.sqlite3"))
        defer { bridge.close() }
        let store = NotatorStore(bridge: bridge, defaults: defaults)
        let view = canvas(for: store, page: try XCTUnwrap(store.activePage))
        store.selectTool(.pencil)
        view.performPencilAction(.switchEraser, location: nil)
        XCTAssertEqual(store.toolSettings.activeTool, .eraser)
        view.performPencilAction(.switchEraser, location: nil)
        XCTAssertEqual(store.toolSettings.activeTool, .pencil)
        view.performPencilAction(.switchPrevious, location: nil)
        XCTAssertEqual(store.toolSettings.activeTool, .eraser)
        view.performPencilAction(.showInkAttributes, location: nil)
        XCTAssertEqual(store.activePopover, .toolSettings(.eraser))
        view.performPencilAction(.showColorPalette, location: nil)
        XCTAssertEqual(store.activePopover, .colorPalette(slotIndex: 0))
        view.performPencilAction(.ignore, location: nil)
        XCTAssertEqual(store.activePopover, .colorPalette(slotIndex: 0))
        if #available(iOS 17.5, *) {
            view.performPencilAction(.showContextualPalette, location: CGPoint(x: 200, y: 300))
            XCTAssertTrue(store.isSqueezePaletteVisible)
            XCTAssertEqual(store.squeezePaletteAnchor, CGPoint(x: 200, y: 300))
        }
    }

    @MainActor
    func testLowLatencyUIUpdateLinkActivationDoesNotTrap() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let bridge = NotatorBridge(databaseURL: directory.appendingPathComponent("notator.sqlite3"))
        defer { bridge.close() }
        let store = NotatorStore(bridge: bridge, defaults: defaults)
        let page = try XCTUnwrap(store.activePage)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 834, height: 1194))
        let view = canvas(for: store, page: page)
        window.addSubview(view)
        view.layoutIfNeeded()
        defer { view.removeFromSuperview() }

        XCTAssertEqual(view.metalLayer.maximumDrawableCount, 2)
        store.setInputLoopMode(.uiUpdateLinkLowLatency)
        view.requestRedraw()
        if #available(iOS 18.0, *) {
            XCTAssertEqual(store.inputLoopMode, .uiUpdateLinkLowLatency)
            XCTAssertEqual(view.metalLayer.maximumDrawableCount, 3)
            let replacement = MetalInkCanvasUIView(store: store, page: page)
            XCTAssertEqual(replacement.metalLayer.maximumDrawableCount, 3)
        }
        store.setInputLoopMode(.metalDisplayLink)
        XCTAssertEqual(store.inputLoopMode, .metalDisplayLink)
        XCTAssertEqual(view.metalLayer.maximumDrawableCount, 2)
    }

    @MainActor
    func testCancellingPDFBenchmarkRestoresWorkspaceAndRemovesItsFixture() throws {
        let id = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: directory)
        }
        let bridge = NotatorBridge(databaseURL: directory.appendingPathComponent("test.sqlite3"))
        defer { bridge.close() }
        let store = NotatorStore(bridge: bridge, defaults: defaults)
        store.selectTool(.pencil)
        let original = try XCTUnwrap(store.activePage)
        let settings = store.toolSettings
        let view = canvas(for: store, page: original)
        defer { withExtendedLifetime(view) {} }

        store.startBenchmark(iterations: 1, usePDF: true)
        let fixture = try XCTUnwrap(store.activePage)
        let asset = try XCTUnwrap(fixture.pdfAssetId)
        XCTAssertNotEqual(fixture.notebookId, original.notebookId)
        XCTAssertEqual(bridge.pageStrokeCount(), 200)
        let libraryCount = bridge.listNotebooks().count
        store.duplicateNotebook(id: fixture.notebookId)
        XCTAssertEqual(bridge.listNotebooks().count, libraryCount)
        XCTAssertNotNil(PDFDocumentStore.shared.pdfPage(assetId: asset, pageIndex: 0))

        store.cancelBenchmark()
        XCTAssertFalse(store.isBenchmarkRunning)
        XCTAssertEqual(store.activePage?.id, original.id)
        XCTAssertEqual(store.toolSettings, settings)
        XCTAssertNil(bridge.getNotebookDetail(id: fixture.notebookId))
        XCTAssertFalse(FileManager.default.fileExists(atPath: PDFDocumentStore.shared.assetURL(for: asset).path))

        store.startBenchmark(iterations: 1, usePDF: false)
        view.performPencilAction(.switchEraser, location: nil)
        XCTAssertEqual(store.toolSettings.activeTool, .pen)
        let replacement = canvas(for: store, page: try XCTUnwrap(store.activePage))
        defer { withExtendedLifetime(replacement) {} }
        XCTAssertFalse(store.isBenchmarkRunning)
        XCTAssertEqual(store.activePage?.id, original.id)
        store.startBenchmark(iterations: 1, usePDF: false)
        let interruptedFixture = try XCTUnwrap(store.activePage)
        store.closeActiveNotebookToLibrary()
        XCTAssertFalse(store.isBenchmarkRunning)
        XCTAssertNil(store.activeNotebook)
        XCTAssertNil(bridge.getNotebookDetail(id: interruptedFixture.notebookId))
        XCTAssertNotNil(bridge.getNotebookDetail(id: original.notebookId))
    }

    @MainActor
    private func canvas(for store: NotatorStore, page: PageSummary) -> MetalInkCanvasUIView {
        let view = MetalInkCanvasUIView(store: store, page: page)
        store.attachCanvasView(view)
        view.frame = CGRect(x: 0, y: 0, width: 834, height: 1194)
        view.setNeedsLayout()
        view.layoutIfNeeded()
        return view
    }
}
