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

    func testDeferredViewportChangesSurviveInputAndDocumentRefresh() throws {
        for refresh in [false, true] {
            try withNotebook { store in
                let view = try canvas(store)
                let pan = Pan()
                let action = NSSelectorFromString("handlePan:")
                view.perform(action, with: pan)
                view.writingStripReservedBottomHeight = 230
                if refresh {
                    let pages = try XCTUnwrap(store.activeNotebook).pages
                    view.updateDocument(pages: pages, activePage: try XCTUnwrap(store.activePage))
                }
                pan.phase = .ended
                view.perform(action, with: pan)
                let expected = try canvas(store, stripHeight: 230)
                expected.resetZoomToFit(animated: false)
                XCTAssertEqual(view.camera.zoom, expected.camera.zoom, accuracy: 0.001)
            }
        }

        for cancelled in [false, true] {
            try withNotebook { store in
                let view = try canvas(store, stripHeight: 230)
                let pageID = try XCTUnwrap(store.activePage).id
                store.handleWritingStripStrokeBegan()
                view.dockEdge = .top
                if cancelled {
                    store.handleWritingStripStrokeCancelled(dirtyRect: .init(), pageId: pageID)
                } else {
                    store.handleWritingStripStrokeEnded(dirtyRect: .init(), committedChanged: false, pageId: pageID)
                }
                let expected = try canvas(store, stripHeight: 230)
                expected.dockEdge = .top
                expected.resetZoomToFit(animated: false)
                XCTAssertEqual(view.camera.zoom, expected.camera.zoom, accuracy: 0.001)
            }
        }
    }

    private final class Finger: UITouch {
        var point = CGPoint.zero
        var kind: TouchType = .direct
        override var type: TouchType { kind }
        override func location(in view: UIView?) -> CGPoint { point }
        override func preciseLocation(in view: UIView?) -> CGPoint { point }
    }

    private final class PredictionEvent: UIEvent {
        var requests = 0
        override func predictedTouches(for touch: UITouch) -> [UITouch]? {
            requests += 1
            return nil
        }
    }

    private final class EraserEvent: UIEvent {
        let latest = Finger()
        let prediction = Finger()
        override func coalescedTouches(for touch: UITouch) -> [UITouch]? { [touch, latest] }
        override func predictedTouches(for touch: UITouch) -> [UITouch]? { [prediction] }
    }

    func testEraserTracksLatestRealContactUntilCancelLiftOrTeardown() throws {
        try withNotebook { store in
            store.toolSettings.activeTool = .eraser
            store.toolSettings.drawWithFinger = true
            let view = try canvas(store)
            let strip = WritingStripCanvasUIView(store: store, page: try XCTUnwrap(store.activePage))
            store.attachWritingStripView(strip)
            strip.frame = CGRect(x: 0, y: 0, width: 720, height: 180)
            strip.layoutIfNeeded()
            for surface in [view as UIView, strip] {
                var cursor: PencilHoverState { surface === view ? view.cursorState : strip.cursorState }
                let touch = Finger()
                touch.point = CGPoint(x: 380, y: 90)
                let event = EraserEvent()
                event.prediction.point = CGPoint(x: 550, y: 90)
                for kind in [UITouch.TouchType.direct, .pencil] {
                    touch.kind = kind
                    event.latest.point = CGPoint(x: 405, y: 96)
                    surface.touchesBegan([touch], with: event)
                    XCTAssertTrue(cursor.isEraserContact)
                    XCTAssertEqual(cursor.viewPosition, event.latest.point)
                    event.latest.point.x += 32
                    surface.touchesMoved([touch], with: event)
                    XCTAssertEqual(cursor.viewPosition, event.latest.point)
                    surface.touchesCancelled([touch], with: nil)
                    XCTAssertFalse(cursor.isVisible)

                    surface.touchesBegan([touch], with: nil)
                    XCTAssertEqual(cursor.viewPosition, touch.point)
                    surface.touchesEnded([touch], with: nil)
                    XCTAssertFalse(cursor.isVisible)
                }
                surface.touchesBegan([touch], with: nil)
                XCTAssertTrue(cursor.isVisible)
                if surface === view { view.tearDownInputLoops() } else { strip.tearDown() }
                XCTAssertFalse(cursor.isVisible)
            }
        }
    }

    func testStripContactWhileScrollingRespectsPredictionSettingAndKeepsPageUntilLift() throws {
        try withNotebook { store in
            let first = try XCTUnwrap(store.activePage)
            store.addPageToActiveNotebook()
            let second = try XCTUnwrap(store.activePage)
            store.selectPage(at: 0)
            let strip = WritingStripCanvasUIView(store: store, page: second)
            store.attachWritingStripView(strip)
            defer { strip.tearDown() }
            strip.frame = CGRect(x: 0, y: 0, width: 720, height: 180)
            strip.layoutIfNeeded()
            strip.toolSettings.drawWithFinger = true
            strip.toolSettings.reduceLatency = false
            store.updateVisiblePageIndexDuringScroll(index: 1)
            let finger = Finger()
            finger.point = CGPoint(x: 120, y: 80)
            strip.touchesBegan([finger], with: nil)
            XCTAssertTrue(store.isWritingStripStrokeActive)
            let event = PredictionEvent()
            finger.point.x += 60
            strip.touchesMoved([finger], with: event)
            XCTAssertEqual(event.requests, 0)
            strip.toolSettings.reduceLatency = true
            finger.point.x += 60
            strip.touchesMoved([finger], with: event)
            XCTAssertEqual(event.requests, 1)
            store.commitActivePageOpenIfNeeded()
            strip.touchesEnded([finger], with: nil)
            XCTAssertFalse(store.isWritingStripStrokeActive)
            XCTAssertEqual(try XCTUnwrap(store.bridge.exportPageStrokes(pageId: first.id)).strokes.count, 0)
            XCTAssertEqual(try XCTUnwrap(store.bridge.exportPageStrokes(pageId: second.id)).strokes.count, 1)
        }
    }

    func testRulerTouchDoesNotSwallowGestureCancellation() throws {
        try withNotebook { store in
            for pinchFirst in [false, true] {
                let view = try canvas(store)
                view.updateRulerVisibility(true)
                let pan = Pan()
                let pinch = Pinch()
                let gesture: UIGestureRecognizer = pinchFirst ? pinch : pan
                let action = NSSelectorFromString(pinchFirst ? "handlePinch:" : "handlePan:")
                view.perform(action, with: gesture)
                let finger = Finger()
                let usable = view.usableViewportRect(excludingWritingStrip: false)
                finger.point = CGPoint(x: usable.midX, y: usable.midY)
                view.touchesBegan([finger], with: nil)
                pan.phase = .cancelled
                pinch.phase = .cancelled
                view.perform(action, with: gesture)
                view.touchesEnded([finger], with: nil)
                let before = view.camera.zoom
                view.writingStripReservedBottomHeight = 230
                XCTAssertLessThan(view.camera.zoom, before)
                XCTAssertFalse(store.isZoomInteracting)
            }
        }
    }

    func testTapDuringZoomBounceRestartsRecoveryOnLift() throws {
        try withNotebook { store in
            let view = try canvas(store)
            let window = UIWindow(frame: view.frame)
            window.addSubview(view)
            defer { view.removeFromSuperview() }
            let initialZoom = view.camera.zoom
            let pinch = Pinch()
            let action = NSSelectorFromString("handlePinch:")
            view.perform(action, with: pinch)
            pinch.phase = .changed
            pinch.scale = 0.10
            view.perform(action, with: pinch)
            XCTAssertLessThan(view.camera.zoom, initialZoom * CanvasCamera.minZoom)
            pinch.phase = .ended
            view.perform(action, with: pinch)
            let finger = Finger()
            finger.point = CGPoint(x: 400, y: 320)
            view.touchesBegan([finger], with: nil)
            view.touchesEnded([finger], with: nil)
            let deadline = Date().addingTimeInterval(2)
            while view.camera.zoom < initialZoom * CanvasCamera.minZoom && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            XCTAssertEqual(view.camera.zoom, initialZoom * CanvasCamera.minZoom, accuracy: 0.001)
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
