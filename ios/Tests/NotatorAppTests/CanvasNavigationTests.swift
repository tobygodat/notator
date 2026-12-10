import UIKit
import XCTest
@testable import NotatorApp

@MainActor
final class CanvasNavigationTests: XCTestCase {
    private func withNotebook(_ run: (NotatorStore) throws -> Void) throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        let bridge = NotatorBridge(databaseURL: dir.appendingPathComponent("notes.sqlite"))
        defer { bridge.close() }
        try run(NotatorStore(bridge: bridge, defaults: defaults))
    }

    private func canvas(_ store: NotatorStore, stripHeight: CGFloat = 0) throws -> MetalInkCanvasUIView {
        let view = MetalInkCanvasUIView(store: store, page: try XCTUnwrap(store.activePage))
        store.attachCanvasView(view)
        view.writingStripReservedBottomHeight = stripHeight
        view.frame = CGRect(x: 0, y: 0, width: 1024, height: 768)
        view.setNeedsLayout()
        view.layoutIfNeeded()
        return view
    }

    private final class Pan: UIPanGestureRecognizer {
        var phase: State = .began
        var fingers = 1
        var delta = CGPoint.zero
        override var state: State { get { phase } set { phase = newValue } }
        override var numberOfTouches: Int { fingers }
        override func translation(in view: UIView?) -> CGPoint { delta }
        override func setTranslation(_ translation: CGPoint, in view: UIView?) { delta = translation }
        override func location(ofTouch touchIndex: Int, in view: UIView?) -> CGPoint {
            CGPoint(x: 350 + touchIndex * 100, y: 320)
        }
    }

    private final class Pinch: UIPinchGestureRecognizer {
        var phase: State = .began
        var fingers = 2
        override var state: State { get { phase } set { phase = newValue } }
        override var numberOfTouches: Int { fingers }
        override func location(ofTouch touchIndex: Int, in view: UIView?) -> CGPoint {
            CGPoint(x: 350 + touchIndex * 100, y: 320)
        }
    }

    func testRemainingFingerCanScrollAfterPinch() throws {
        try withNotebook { store in
            store.addPageToActiveNotebook()
            let view = try canvas(store)
            let pan = Pan()
            pan.fingers = 2
            let pinch = Pinch()
            let panAction = NSSelectorFromString("handlePan:")
            let pinchAction = NSSelectorFromString("handlePinch:")
            view.perform(panAction, with: pan)
            view.perform(pinchAction, with: pinch)
            pinch.phase = .changed
            pinch.scale = 1.5
            view.perform(pinchAction, with: pinch)
            pinch.fingers = 1
            pan.fingers = 1
            pan.phase = .changed
            view.perform(pinchAction, with: pinch)
            view.perform(panAction, with: pan)
            let before = view.camera
            pan.delta = CGPoint(x: 0, y: 48)
            view.perform(panAction, with: pan)
            XCTAssertEqual(view.camera.offset.y - before.offset.y, 48, accuracy: 0.5)
            XCTAssertEqual(view.camera.zoom, before.zoom)
        }
    }

    func testStripResizeDuringPanTakesEffectAtRelease() throws {
        try withNotebook { store in
            let view = try canvas(store)
            let pan = Pan()
            let action = NSSelectorFromString("handlePan:")
            view.perform(action, with: pan)
            view.writingStripReservedBottomHeight = 230
            pan.phase = .ended
            view.perform(action, with: pan)
            let expected = try canvas(store, stripHeight: 230)
            expected.resetZoomToFit(animated: false)
            XCTAssertEqual(view.camera.zoom, expected.camera.zoom, accuracy: 0.001)
        }
    }

    func testJumpFromWideSpreadToNarrowPageShowsSelectedPaper() throws {
        try withNotebook { store in
            store.addPageToActiveNotebook(widthPt: 2400, heightPt: 792)
            store.addPageToActiveNotebook(widthPt: 612, heightPt: 792)
            let view = try canvas(store)
            view.fitToWidth(animated: false)
            view.scrollToPage(at: 1, animated: false)
            view.ensureActivePageRectVisible(CGRect(x: 5, y: 250, width: 12, height: 12), animated: false)
            view.scrollToPage(at: 2, animated: false)
            let paper = view.pageLayouts[2].docFrame
            let viewport = view.camera.visiblePageRect(viewSize: view.bounds.size)
            XCTAssertEqual(viewport.intersection(paper).width, min(viewport.width, paper.width), accuracy: 0.5)
        }
    }

    func testRestoringCanvasWithWritingStripKeepsReadingZoom() throws {
        try withNotebook { store in
            let view = try canvas(store, stripHeight: 230)
            view.fitToWidth(animated: false)
            store.saveWorkspacePreferences()
            let replacement = try canvas(store, stripHeight: 230)
            XCTAssertEqual(replacement.camera.zoom, view.camera.zoom, accuracy: 0.001)
        }
    }
}
