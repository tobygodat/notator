import CNotatorCore
import SwiftUI
import XCTest
@testable import NotatorApp

final class NotebookSwitchingTests: XCTestCase {
    @MainActor
    func testNotebookZoomMapsAnOffCenterPageToTheSelectedThumbnail() throws {
        let bounds = CGRect(x: 0, y: 0, width: 1024, height: 1366)
        let page = CGRect(x: 48, y: 108, width: 900, height: 1120)
        let card = CGRect(x: 725, y: 450, width: 225, height: 280)
        let transform = try XCTUnwrap(NotebookZoom.transform(page: page, thumbnail: card, in: bounds))
        let centered = page.offsetBy(dx: -bounds.midX, dy: -bounds.midY)
        let result = centered.applying(transform).offsetBy(dx: bounds.midX, dy: bounds.midY)
        XCTAssertEqual(result, card)
    }

    @MainActor
    func testNotebookZoomPreservesAspectRatioForListAndCroppedPages() throws {
        let page = CGRect(x: 300, y: 120, width: 720, height: 720)
        let list = CGRect(x: 324, y: 350, width: 36, height: 46)
        let transform = try XCTUnwrap(NotebookZoom.transform(page: page, thumbnail: list, in: page))
        XCTAssertEqual(transform.a, transform.d)
        XCTAssertEqual(transform.a * page.width, list.width)
        XCTAssertEqual(page.midX + transform.tx, list.midX)
        XCTAssertEqual(page.midY + transform.ty, list.midY)
        XCTAssertNil(NotebookZoom.transform(page: .null, thumbnail: list, in: page))
        XCTAssertNil(NotebookZoom.transform(page: page, thumbnail: .zero, in: page))
    }

    @MainActor
    private func withWorkspace(_ body: @MainActor (NotatorStore, UserDefaults) async throws -> Void) async throws {
        let id = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        defer {
            defaults.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: folder)
        }
        let bridge = NotatorBridge(databaseURL: folder.appendingPathComponent("workspace.sqlite3"))
        defer { bridge.close() }
        try await body(NotatorStore(bridge: bridge, defaults: defaults), defaults)
    }

    @MainActor
    func testOneTapRestoresChromeAfterSustainedWritingInFocusMode() async throws {
        try await withWorkspace { store, _ in
            store.focusMode = true
            store.setChromeAutoFaded(true)
            store.wakeChromeFromTap()
            XCTAssertFalse(store.focusMode)
            XCTAssertFalse(store.isChromeAutoFaded)
        }
    }

    @MainActor
    func testNewNoteStylesFollowSuccessfulCreationsAndSurviveRelaunch() async throws {
        try await withWorkspace { store, defaults in
            XCTAssertEqual(store.newNoteStyles.presets.map(\.template), [.dotted, .ruledStandard, .blank])
            let grid = NewNotePreset(surface: .sepia, template: .grid)
            let wide = NewNotePreset(surface: .sepia, template: .grid, sizePreset: .a4, orientation: .landscape)
            let pure = NewNotePreset(surface: .purePaper, template: .grid)
            let cornell = NewNotePreset(template: .cornell)
            for preset in [grid, wide, pure, wide, cornell] {
                _ = try XCTUnwrap(store.createNotebook(preset: preset))
                let page = try XCTUnwrap(store.activePage)
                XCTAssertEqual(page.paperSurface, preset.surface)
                XCTAssertEqual(page.template, preset.template)
                XCTAssertEqual(page.widthPoints, preset.widthPoints, accuracy: 0.01)
                XCTAssertEqual(page.heightPoints, preset.heightPoints, accuracy: 0.01)
            }
            XCTAssertEqual(store.newNoteStyles.presets, [cornell, wide, pure])
            _ = try XCTUnwrap(store.createNotebook(title: "Outside the selector"))
            let reopened = NotatorStore(bridge: store.bridge, defaults: defaults)
            XCTAssertEqual(reopened.newNoteStyles.presets, [cornell, wide, pure])
        }
    }

    @MainActor
    func testRecentNotesFollowOpenOrderOutsideLibraryFilterAndSurviveRelaunch() async throws {
        try await withWorkspace { store, defaults in
            let first = try XCTUnwrap(store.activeNotebook?.id)
            let second = try XCTUnwrap(store.createNotebook(title: "Calculus"))
            let third = try XCTUnwrap(store.createNotebook(title: "Algorithms"))
            store.searchQuery = "Missing text"
            store.applyCurrentFilter()
            XCTAssertTrue(store.notebooks.isEmpty)
            XCTAssertEqual(store.notebookShortcuts.map(\.id), [second, first])
            store.switchNotebook(to: first)
            XCTAssertEqual(store.activeNotebook?.id, first)
            XCTAssertEqual(store.notebookShortcuts.map(\.id), [third, second])
            store.renameNotebook(id: third, newTitle: "Graph theory")
            XCTAssertEqual(store.notebookShortcuts.first?.title, "Graph theory")
            let reopened = NotatorStore(bridge: store.bridge, defaults: defaults)
            XCTAssertEqual(reopened.activeNotebook?.id, first)
            XCTAssertEqual(reopened.notebookShortcuts.map(\.id), [third, second])
            reopened.deleteNotebook(id: third)
            XCTAssertEqual(reopened.notebookShortcuts.map(\.id), [second])
            reopened.switchNotebook(to: third)
            XCTAssertEqual(reopened.activeNotebook?.id, first)
        }
    }

    @MainActor
    func testLibraryRoundTripReusesUnchangedPreviewsAndRefreshesAfterWriting() async throws {
        try await withWorkspace { store, _ in
            let id = try XCTUnwrap(store.activeNotebook?.id)
            let page = try XCTUnwrap(store.activePage)
            let cache = PageThumbnailCache.shared
            defer { cache.invalidate(pageId: page.id) }
            let request = PageThumbnailCache.Request(
                pageID: page.id, size: CGSize(width: 216, height: 280), scale: 2, revision: store.thumbnailRevision
            )
            store.closeActiveNotebookToLibrary()
            let preview = await cache.thumbnail(bridge: store.bridge, request: request)
            let original = try XCTUnwrap(preview)
            store.openNotebook(id: id)
            store.closeActiveNotebookToLibrary()
            XCTAssertTrue(cache.cached(request) === original)
            store.openNotebook(id: id)
            var sample = NotatorInputSample()
            sample.x = 120
            sample.y = 200
            sample.force = 0.6
            sample.altitude = .pi / 2
            _ = store.bridge.strokeBegin(sample)
            _ = store.bridge.strokeEnd()
            store.refreshUndoRedoState()
            store.scheduleDebouncedPageSave()
            store.closeActiveNotebookToLibrary()
            XCTAssertNil(cache.cached(request))
            let edited = await cache.thumbnail(bridge: store.bridge, request: request)
            XCTAssertNotEqual(try XCTUnwrap(edited).pngData(), original.pngData())
            store.openNotebook(id: id)
            XCTAssertTrue(store.canUndo)
            store.performUndo()
            XCTAssertNil(cache.cached(request))
        }
    }

    @MainActor
    func testReturningToLibraryAppliesSelectedFilterAndSearch() async throws {
        try await withWorkspace { store, _ in
            store.createFolder(name: "School")
            let folderID = try XCTUnwrap(store.folders.first?.id)
            let id = try XCTUnwrap(store.createNotebook(title: "Calculus", folderId: folderID))
            store.togglePinNotebook(id: id, currentlyPinned: false)
            store.createAndAttachTag(name: "math", toNotebookId: id)
            let tagID = try XCTUnwrap(store.tags.first?.id)
            for filter in [LibraryFilter.pinned, .folder(folderID), .tag(tagID), .allNotes, .recent] {
                store.openNotebook(id: id)
                store.activeFilter = filter
                store.searchQuery = ""
                XCTAssertNil(store.sidebarSelection)
                store.closeActiveNotebookToLibrary()
                XCTAssertEqual(store.sidebarSelection, filter)
                let expected = filter == .allNotes || filter == .recent ? 2 : 1
                XCTAssertEqual(store.notebooks.count, expected)
                XCTAssertEqual(store.notebooks.first?.id, id)
                store.searchQuery = "  untitled  "
                store.notebookZoom.closeToLibrary(store: store, reduceMotion: false)
                XCTAssertEqual(store.notebooks.count, expected - 1)
                store.openNotebook(id: id)
                XCTAssertNil(store.sidebarSelection)
                XCTAssertEqual(store.activeFilter, filter)
                store.searchQuery = "CALC"
                store.closeActiveNotebookToLibrary()
                XCTAssertEqual(store.notebooks.map(\.id), [id])
            }
        }
    }

    @MainActor
    func testSwitchDoesNotInterruptInkAndRestoresWorkingTools() async throws {
        try await withWorkspace { store, _ in
            let first = try XCTUnwrap(store.activeNotebook?.id)
            let second = try XCTUnwrap(store.createNotebook(title: "Other"))
            store.isWritingStripStrokeActive = true
            store.switchNotebook(to: first)
            XCTAssertEqual(store.activeNotebook?.id, second)
            store.isWritingStripStrokeActive = false
            store.setChromeAutoFaded(true)
            store.switchNotebook(to: first)
            XCTAssertEqual(store.activeNotebook?.id, first)
            XCTAssertFalse(store.isChromeAutoFaded)
            XCTAssertTrue(store.canPreviewEraser(on: try XCTUnwrap(store.activePage?.id)))
        }
    }

    @MainActor
    func testLongTitleAndSwitcherFitInSplitView() async throws {
        try await withWorkspace { store, _ in
            _ = try XCTUnwrap(store.createNotebook(title: "Introduction to matrix methods and linear transformations"))
            for width: CGFloat in [320, 390, 519, 520, 600, 724, 834, 1024] {
                let bar = FloatingTopBar(store: store, availableWidth: width, reservesSidebarToggle: true)
                let size = UIHostingController(rootView: bar).sizeThatFits(in: CGSize(width: width, height: 200))
                XCTAssertLessThanOrEqual(size.width, width, "Title bar at \(width)")
                XCTAssertEqual(size.height, NotatorTokens.Layout.topPillHeight + NotatorTokens.Layout.chromeInset)
            }
        }
    }

    @MainActor
    func testAutoFadeWaitsForPenLiftAndPreservesExplicitFocus() async throws {
        try await withWorkspace { store, _ in
            store.focusMode = true
            store.setChromeAutoFaded(true)
            store.isWritingStripStrokeActive = true
            let restore = Task { await store.restoreChromeAfterWriting() }
            defer { restore.cancel() }
            try await Task.sleep(for: .milliseconds(1_050))
            XCTAssertTrue(store.isChromeAutoFaded)
            store.isWritingStripStrokeActive = false
            await restore.value
            XCTAssertFalse(store.isChromeAutoFaded)
            XCTAssertTrue(store.focusMode)
            store.closeActiveNotebookToLibrary()
            XCTAssertFalse(store.focusMode)
        }
    }

    @MainActor
    func testSwitchRestoresSecondPageAndViewportOnTheSameCanvas() async throws {
        try await withWorkspace { store, _ in
            let second = try XCTUnwrap(store.activeNotebook?.id)
            let first = try XCTUnwrap(store.createNotebook(title: "Writing"))
            store.addPageToActiveNotebook()
            let page = try XCTUnwrap(store.activePage)
            XCTAssertEqual(store.activePageIndex, 1)
            let canvas = MetalInkCanvasUIView(store: store, page: page)
            defer { canvas.tearDownInputLoops() }
            store.attachCanvasView(canvas)
            canvas.frame = CGRect(x: 0, y: 0, width: 834, height: 1194)
            canvas.setNeedsLayout()
            canvas.layoutIfNeeded()
            canvas.fitToWidth(animated: false)
            let original = try XCTUnwrap(canvas.position(in: first))
            for destination in [second, first] {
                store.switchNotebook(to: destination)
                let detail = try XCTUnwrap(store.activeNotebook)
                XCTAssertEqual(detail.id, destination)
                canvas.updateDocument(pages: detail.pages, activePage: try XCTUnwrap(store.activePage))
            }
            XCTAssertEqual(store.activePage?.id, page.id)
            let restored = try XCTUnwrap(canvas.position(in: first))
            XCTAssertEqual(restored.pageID, original.pageID)
            XCTAssertEqual(restored.relativeZoom, original.relativeZoom, accuracy: 0.001)
            XCTAssertEqual(restored.pageCenter.x, original.pageCenter.x, accuracy: 0.1)
            XCTAssertEqual(restored.pageCenter.y, original.pageCenter.y, accuracy: 0.1)
        }
    }
}
