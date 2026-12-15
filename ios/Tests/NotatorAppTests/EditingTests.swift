import CNotatorCore
import SwiftUI
import UIKit
import XCTest
@testable import NotatorApp

@MainActor
final class EditingTests: XCTestCase {
    private func withPage(_ run: (NotatorStore, MetalInkCanvasUIView, UserDefaults, URL) throws -> Void) throws {
        let id = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: dir)
        }
        let url = dir.appendingPathComponent("notes.sqlite")
        let bridge = NotatorBridge(databaseURL: url)
        defer { bridge.close() }
        let store = NotatorStore(bridge: bridge, defaults: defaults)
        let canvas = MetalInkCanvasUIView(store: store, page: try XCTUnwrap(store.activePage))
        store.attachCanvasView(canvas)
        canvas.frame = CGRect(x: 0, y: 0, width: 1024, height: 768)
        canvas.setNeedsLayout()
        canvas.layoutIfNeeded()
        defer { canvas.tearDownInputLoops() }
        try run(store, canvas, defaults, url)
    }

    private final class Tap: UITapGestureRecognizer {
        var point = CGPoint.zero
        override func location(in view: UIView?) -> CGPoint { point }
    }

    private final class Contact: UITouch {
        var kind = TouchType.pencil
        var point = CGPoint.zero
        var radius: CGFloat = 8
        var time: TimeInterval = 0
        override var timestamp: TimeInterval { time }
        override var type: TouchType { kind }
        override var majorRadius: CGFloat { radius }
        override func location(in view: UIView?) -> CGPoint { point }
        override func preciseLocation(in view: UIView?) -> CGPoint { point }
    }

    func testSqueezeChoicesApplyWithoutOpeningDockCards() throws {
        try withPage { store, _, _, _ in
            store.toggleSqueezePalette(at: .zero)
            store.chooseSqueezeTool(.pen)
            XCTAssertFalse(store.isSqueezePaletteVisible)
            XCTAssertEqual(store.activePopover, .none)
            let slot = store.toolSettings.selectedQuickColorSlot
            store.toolSettings.customInkRGBA8 = 0xAAF0FFFF
            store.selectQuickColorSlot(slot, opensPalette: false)
            XCTAssertNil(store.toolSettings.customInkRGBA8)
            XCTAssertEqual(store.toolSettings.selectedInkSwatchIndex, store.toolSettings.quickInkIndices[slot])
            XCTAssertEqual(store.activePopover, .none)
            store.selectQuickColorSlot(slot)
            XCTAssertEqual(store.activePopover, .colorPalette(slotIndex: slot))
        }
    }

    func testPaperRevealKeepsPencilInputImmediate() throws {
        try withPage { store, canvas, _, _ in
            let window = UIWindow(frame: canvas.bounds)
            window.addSubview(canvas)
            defer { canvas.removeFromSuperview() }
            canvas.layoutIfNeeded()
            store.updateActivePageAppearance(template: .grid)
            XCTAssertNil(canvas.paperReveal)
            let strip = WritingStripCanvasUIView(store: store, page: try XCTUnwrap(store.activePage))
            strip.frame = CGRect(x: 0, y: 588, width: 1024, height: 180)
            window.addSubview(strip)
            store.attachWritingStripView(strip)
            defer {
                store.detachWritingStripView(strip)
                strip.tearDown()
                strip.removeFromSuperview()
            }
            strip.layoutIfNeeded()
            store.updateActivePageAppearance(surface: .warmCharcoalDark)
            XCTAssertNotNil(canvas.paperReveal)
            XCTAssertEqual(strip.paperReveal?.started, canvas.paperReveal?.started)
            XCTAssertEqual(strip.currentPage.paperSurface, .warmCharcoalDark)
            XCTAssertEqual(store.activePage?.paperSurface, .warmCharcoalDark)
            let pencil = Contact()
            pencil.point = canvas.camera.pageToScreen(CGPoint(x: 160, y: 120))
            pencil.time = 1
            canvas.touchesBegan([pencil], with: nil)
            XCTAssertNil(canvas.paperReveal)
            XCTAssertNil(strip.paperReveal)
            pencil.time += 0.02
            pencil.point.x += 30
            canvas.touchesEnded([pencil], with: nil)
            XCTAssertEqual(store.bridge.pageStrokeCount(), 1)
        }
    }

    func testScribbleErasesSingleCrossingAndSparesNearbyLetters() throws {
        try withPage { store, canvas, _, _ in
            let page = try XCTUnwrap(store.activePage)
            let pencil = Contact()
            @MainActor func move(_ x: CGFloat, _ y: CGFloat) {
                pencil.time += 1.0 / 120
                pencil.point = canvas.camera.pageToScreen(CGPoint(x: x, y: y))
            }
            @MainActor func stems() throws -> [Int] {
                try XCTUnwrap(store.bridge.exportPageStrokes(pageId: page.id))
                    .strokes.map { Int($0.points[0].x.rounded()) }
            }
            for x: CGFloat in [116, 130, 142, 156, 168] {
                move(x, 160)
                canvas.touchesBegan([pencil], with: nil)
                move(x, 184)
                canvas.touchesEnded([pencil], with: nil)
            }
            XCTAssertEqual(try stems(), [116, 130, 142, 156, 168])

            move(120, 167)
            canvas.touchesBegan([pencil], with: nil)
            for pass in 0..<5 {
                for step in 1...8 {
                    let x = pass.isMultiple(of: 2) ? 120 + step * 4 : 152 - step * 4
                    move(CGFloat(x), 167 + CGFloat(pass * 8 + step) / 4)
                    canvas.touchesMoved([pencil], with: nil)
                }
            }
            let initial = store.bridge.snapshotScribbleHighlightVertices()
            XCTAssertFalse(initial.isEmpty)
            XCTAssertTrue(initial.allSatisfy { $0.x > 120 && $0.x < 152 })
            // Only the final outward pass reaches the stem at 156.
            for x: CGFloat in [156, 160, 164] {
                move(x, 177)
                canvas.touchesMoved([pencil], with: nil)
            }
            let highlight = store.bridge.snapshotScribbleHighlightVertices()
            XCTAssertTrue(highlight.contains { $0.x > 152 })
            XCTAssertTrue(highlight.allSatisfy { $0.x > 120 && $0.x < 164 })
            canvas.touchesEnded([pencil], with: nil)
            XCTAssertEqual(try stems(), [116, 168])
            store.performUndo()
            XCTAssertEqual(try stems(), [116, 130, 142, 156, 168])
            store.performRedo()
            XCTAssertEqual(try stems(), [116, 168])
        }
    }

    func testScribbleSurvivesPauseAndLiftOnBothSurfaces() throws {
        try withPage { store, canvas, _, _ in
            let strip = WritingStripCanvasUIView(store: store, page: try XCTUnwrap(store.activePage))
            store.attachWritingStripView(strip)
            strip.frame = CGRect(x: 0, y: 0, width: 720, height: 180)
            strip.layoutIfNeeded()
            defer { strip.tearDown() }
            for surface in [canvas as UIView, strip] {
                let pencil = Contact()
                let center = CGPoint(x: surface.bounds.midX, y: surface.bounds.midY)
                for offset: CGFloat in [0, 130, 200] {
                    pencil.point = CGPoint(x: center.x + offset, y: center.y - 30)
                    surface.touchesBegan([pencil], with: nil)
                    pencil.time += 0.1
                    pencil.point.y += 60
                    surface.touchesEnded([pencil], with: nil)
                    pencil.time += 0.1
                }
                XCTAssertEqual(store.bridge.pageStrokeCount(), 3)

                pencil.time = 1
                pencil.point = CGPoint(x: center.x - 60, y: center.y)
                surface.touchesBegan([pencil], with: nil)
                for pass in 0..<6 {
                    for _ in 0..<12 {
                        pencil.time += 0.005
                        pencil.point.x += pass.isMultiple(of: 2) ? 10 : -10
                        surface.touchesMoved([pencil], with: nil)
                    }
                }
                let first = store.bridge.snapshotScribbleHighlightVertices().count
                XCTAssertGreaterThan(first, 0)
                pencil.time += 1
                surface.touchesMoved([pencil], with: nil)
                XCTAssertEqual(store.bridge.snapshotScribbleHighlightVertices().count, first)
                pencil.time += 0.3
                pencil.point.x = center.x + 160
                surface.touchesMoved([pencil], with: nil)
                XCTAssertGreaterThan(store.bridge.snapshotScribbleHighlightVertices().count, first)
                pencil.time += 0.1
                pencil.point.x = center.x + 230
                surface.touchesEnded([pencil], with: nil)
                XCTAssertEqual(store.bridge.pageStrokeCount(), 0)
                XCTAssertTrue(store.bridge.snapshotScribbleHighlightVertices().isEmpty)
                store.performUndo()
                XCTAssertEqual(store.bridge.pageStrokeCount(), 3)
                store.performRedo()
                XCTAssertEqual(store.bridge.pageStrokeCount(), 0)
            }
        }
    }

    private final class Hold: UILongPressGestureRecognizer {
        var phase: State = .began
        override var state: State { get { phase } set { phase = newValue } }
    }

    private func sample(x: Float, y: Float, time: Double) -> NotatorInputSample {
        var sample = NotatorInputSample()
        sample.x = x
        sample.y = y
        sample.timestamp = time
        sample.force = 0.6
        sample.altitude = .pi / 2
        return sample
    }

    private func dot(_ store: NotatorStore, at y: Float) {
        _ = store.bridge.strokeBegin(sample(x: 120, y: y, time: Double(y)))
        _ = store.bridge.strokeEnd()
    }

    func testSpaceTapMovesOneTemplateLineAndReopensAfterUndoAndRedo() throws {
        try withPage { store, canvas, _, url in
            let page = try XCTUnwrap(store.activePage)
            dot(store, at: 80)
            dot(store, at: 150)
            dot(store, at: 220)
            store.selectTool(.lasso)
            store.selectTool(.lasso)
            XCTAssertEqual(store.activePopover, .toolSettings(.lasso))
            store.beginSpaceInsertion()
            XCTAssertEqual(store.spaceInsertionPageID, page.id)
            let tap = Tap()
            tap.point = canvas.camera.pageToScreen(CGPoint(x: 120, y: 113))
            let pencil = Contact()
            pencil.point = tap.point
            canvas.touchesBegan([pencil], with: nil)
            XCTAssertFalse(canvas.hasActiveTouch)
            canvas.perform(NSSelectorFromString("handleSingleTap:"), with: tap)
            XCTAssertNil(store.spaceInsertionPageID)
            XCTAssertEqual(store.toolSettings.activeTool, .pen)
            @MainActor func positions(_ bridge: NotatorBridge) throws -> [Float] {
                try XCTUnwrap(bridge.exportPageStrokes(pageId: page.id)).strokes.map { $0.points[0].y }
            }
            let dy = Float(WritingStripPageMetrics.metrics(for: page).lineHeight)
            let moved: [Float] = [80, 150 + dy, 220 + dy]
            XCTAssertEqual(try positions(store.bridge), moved)
            store.performUndo()
            XCTAssertEqual(try positions(store.bridge), [80, 150, 220])
            store.performRedo()
            XCTAssertEqual(try positions(store.bridge), moved)
            store.flushPendingPageSave(force: true)
            let reader = NotatorBridge(databaseURL: url)
            defer { reader.close() }
            let reopened = try positions(reader)
            XCTAssertEqual(reopened.count, moved.count)
            for (actual, expected) in zip(reopened, moved) {
                XCTAssertEqual(actual, expected, accuracy: 0.05)
            }
        }
    }

    func testSpaceCannotCutInkOrCrossAPageChange() throws {
        try withPage { store, _, _, _ in
            let first = try XCTUnwrap(store.activePage)
            dot(store, at: 120)
            dot(store, at: 180)
            store.selectTool(.lasso)
            store.beginSpaceInsertion()
            store.insertSpace(at: CGPoint(x: 120, y: 120), on: first.id)
            XCTAssertEqual(store.whisperToastText, "Choose a gap between lines.")
            store.beginSpaceInsertion()
            store.selectTool(.lasso)
            XCTAssertNil(store.spaceInsertionPageID)
            store.beginSpaceInsertion()
            store.addPageToActiveNotebook()
            XCTAssertNil(store.spaceInsertionPageID)
            store.insertSpace(at: CGPoint(x: 120, y: 90), on: first.id)
            XCTAssertEqual(store.bridge.pageStrokeCount(), 0)
            let strokes = try XCTUnwrap(store.bridge.exportPageStrokes(pageId: first.id)).strokes
            XCTAssertEqual(strokes.map { $0.points[0].y }, [120, 180])
        }
    }

    func testFineEraserRadiusMatchesSwiftAndRustOnAdjacentDots() throws {
        try withPage { store, _, _, _ in
            store.toolSettings.penTip = .fineliner
            store.toolSettings.activeStrokeWidthMM = 0.3
            store.syncBrush()
            dot(store, at: 100)
            dot(store, at: 101)
            store.selectTool(.eraser)
            store.toolSettings.eraserMode = .precision
            store.toolSettings.selectedQuickSizeSlot = 0
            XCTAssertEqual(store.toolSettings.activeStrokeWidthMM, 0.2)
            store.syncBrush()
            let tool = store.toolSettings
            XCTAssertEqual(tool.eraserRadiusPoints, 0.283465, accuracy: 0.0001)
            XCTAssertEqual(tool.eraserRadiusPoints * 2, tool.toCBrushConfig(for: .purePaper).width_pt)
            dot(store, at: 100)
            XCTAssertEqual(store.bridge.pageStrokeCount(), 1)
            store.performUndo()
            XCTAssertEqual(store.bridge.pageStrokeCount(), 2)
        }
    }

    func testDefaultStandardEraserCutsBothCrossingLinesWithOneUndo() throws {
        try withPage { store, _, _, _ in
            store.toolSettings.penTip = .fineliner
            store.toolSettings.activeStrokeWidthMM = 0.3
            store.syncBrush()
            let bridge = store.bridge
            _ = bridge.strokeBegin(sample(x: 80, y: 100, time: 1))
            _ = bridge.strokeAppend([sample(x: 160, y: 100, time: 1.1)])
            _ = bridge.strokeEnd()
            _ = bridge.strokeBegin(sample(x: 120, y: 60, time: 2))
            _ = bridge.strokeAppend([sample(x: 120, y: 140, time: 2.1)])
            _ = bridge.strokeEnd()

            store.selectTool(.eraser)
            XCTAssertEqual(store.toolSettings.eraserMode, .standard)
            XCTAssertEqual(store.toolSettings.activeStrokeWidthMM, 4.5)
            dot(store, at: 100)
            XCTAssertEqual(bridge.pageStrokeCount(), 4)
            store.performUndo()
            XCTAssertEqual(bridge.pageStrokeCount(), 2)
            store.performRedo()
            XCTAssertEqual(bridge.pageStrokeCount(), 4)
        }
    }

    func testLegacyEraserModesKeepTheirSharedCustomWidths() throws {
        for (rawValue, mode) in [(UInt8(0), EraserMode.stroke), (1, .precision)] {
            XCTAssertEqual(EraserMode(rawValue: rawValue), mode)
            var settings = ToolSettings()
            settings.activeTool = .eraser
            settings.eraserMode = mode
            settings.eraserSizePresetsMm = [2.5, 5, 11]
            settings.eraserQuickSizeSlot = 2
            let data = try PropertyListEncoder().encode(settings)
            var restored = try PropertyListDecoder().decode(ToolSettings.self, from: data)
            XCTAssertEqual(restored.eraserMode, mode)
            XCTAssertEqual(restored.activeStrokeWidthMM, 11)
            restored.eraserMode = .standard
            XCTAssertEqual(restored.activeStrokeWidthMM, 4.5)
            restored.eraserMode = .layer
            XCTAssertEqual(restored.activeStrokeWidthMM, 4.5)
        }
    }

    func testEraserModesRememberSizesAndSlotsIndependently() throws {
        var settings = ToolSettings()
        settings.activeTool = .eraser
        settings.eraserMode = .stroke
        settings.selectedQuickSizeSlot = 2
        settings.activeStrokeWidthMM = 12
        settings.selectedQuickSizeSlot = 1
        settings.eraserMode = .precision
        XCTAssertEqual(settings.quickSizePresetsMM.first, 0.2)
        XCTAssertEqual(settings.selectedQuickSizeSlot, 1)
        settings.selectedQuickSizeSlot = 0
        settings.activeStrokeWidthMM = 0.35
        settings.eraserMode = .standard
        XCTAssertEqual(settings.quickSizePresetsMM, [2, 4.5, 9])
        settings.selectedQuickSizeSlot = 0
        settings.activeStrokeWidthMM = 1.5
        settings.eraserMode = .layer
        XCTAssertEqual(settings.quickSizePresetsMM, [2, 4.5, 9])
        settings.selectedQuickSizeSlot = 2
        settings.activeStrokeWidthMM = 8
        let encoded = try PropertyListEncoder().encode(settings)
        var restored = try PropertyListDecoder().decode(ToolSettings.self, from: encoded)
        XCTAssertEqual(restored.eraserMode, .layer)
        XCTAssertEqual(restored.activeStrokeWidthMM, 8)
        let brush = restored.toCBrushConfig(for: .purePaper)
        XCTAssertEqual(brush.tool, NOTATOR_TOOL_ERASER_LAYER)
        XCTAssertEqual(brush.width_pt, restored.eraserRadiusPoints * 2)
        restored.eraserMode = .stroke
        XCTAssertEqual(restored.activeStrokeWidthMM, 4.5)
        restored.selectedQuickSizeSlot = 2
        restored.activeStrokeWidthMM = 10
        restored.eraserMode = .precision
        XCTAssertEqual(restored.activeStrokeWidthMM, 0.35)
        restored.eraserMode = .standard
        XCTAssertEqual(restored.activeStrokeWidthMM, 1.5)
        XCTAssertEqual(restored.toCBrushConfig(for: .purePaper).width_pt, restored.eraserRadiusPoints * 2)
        restored.eraserMode = .layer
        XCTAssertEqual(restored.activeStrokeWidthMM, 8)
    }

    func testDockHoldIsConfinedToEraserAndOnlyAcceptsDirectTouch() throws {
        try withPage { store, _, _, _ in
            store.dockEdge = .left
            let size = CGSize(width: 834, height: 768)
            let host = UIHostingController(rootView: FloatingPenDock(store: store, containerSize: size))
            let window = UIWindow(frame: CGRect(origin: .zero, size: size))
            window.rootViewController = host
            window.isHidden = false
            defer { window.isHidden = true }
            host.view.frame = window.bounds
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            var pending = [try XCTUnwrap(host.view)]
            var holds: [UILongPressGestureRecognizer] = []
            while let view = pending.popLast() {
                let gestures = (view.gestureRecognizers ?? []).compactMap { $0 as? UILongPressGestureRecognizer }
                holds += gestures.filter { $0.delegate is EraserDockTarget.Coordinator }
                pending += view.subviews
            }
            XCTAssertEqual(holds.count, 1)
            let hold = try XCTUnwrap(holds.first)
            XCTAssertEqual(hold.allowableMovement, EraserDockTarget.contactSlop)
            XCTAssertEqual(hold.allowedTouchTypes, [NSNumber(value: UITouch.TouchType.direct.rawValue)])
            let surface = try XCTUnwrap(hold.view)
            XCTAssertEqual(surface.bounds.size, CGSize(width: 44, height: 44))
            let center = surface.convert(CGPoint(x: 22, y: 22), to: host.view)
            XCTAssertTrue(host.view.hitTest(center, with: nil) === surface)
        }
    }

    func testEraserPressClearsOnLiftAndCancellation() {
        let view = EraserDockTarget.PressView()
        var states = [Bool]()
        view.onPress = { states.append($0) }
        let touch = Contact()
        view.touchesBegan([touch], with: nil)
        view.touchesEnded([touch], with: nil)
        view.touchesBegan([touch], with: nil)
        view.touchesCancelled([touch], with: nil)
        XCTAssertEqual(states, [true, false, true, false])
    }

    func testBroadFingerTapSelectsEraserWithoutArmingTemporaryHold() throws {
        try withPage { store, _, _, _ in
            let target = EraserDockTarget(store: store, reduceMotion: true).makeCoordinator()
            let finger = Contact()
            finger.kind = .direct
            let tap = Tap()
            let hold = Hold()
            for radius: CGFloat in [36.882, 54.64] {
                finger.radius = radius
                XCTAssertFalse(target.gestureRecognizer(hold, shouldReceive: finger))
                XCTAssertTrue(target.gestureRecognizer(tap, shouldReceive: finger))
            }
            target.tap()
            XCTAssertEqual(store.toolSettings.activeTool, .eraser)
            XCTAssertFalse(store.isUsingTemporaryEraser)
            XCTAssertEqual(store.activePopover, .none)
            target.tap()
            XCTAssertEqual(store.activePopover, .toolSettings(.eraser))
        }
    }

    func testHoldSurvivesPencilLiftAndDefersReleaseUntilStrokeEndOnBothSurfaces() throws {
        try withPage { store, canvas, defaults, _ in
            store.selectTool(.highlighter)
            store.toolSettings.drawWithFinger = true
            store.toolSettings.eraserAutoDeselect = true
            let saved = store.toolSettings
            let previous = store.previousTool
            let strip = WritingStripCanvasUIView(store: store, page: try XCTUnwrap(store.activePage))
            store.attachWritingStripView(strip)
            strip.frame = CGRect(x: 0, y: 0, width: 720, height: 180)
            strip.layoutIfNeeded()
            defer { strip.tearDown() }
            let target = EraserDockTarget(store: store, reduceMotion: true).makeCoordinator()
            let hold = Hold()
            let palm = Contact()
            palm.kind = .direct
            palm.radius = 52
            XCTAssertFalse(target.gestureRecognizer(hold, shouldReceive: palm))
            for surface in [canvas as UIView, strip] {
                hold.phase = .began
                target.hold(hold)
                XCTAssertEqual(store.toolSettings.activeTool, .eraser)
                XCTAssertFalse(store.toolSettings.drawWithFinger)
                store.saveWorkspacePreferences()
                let data = try XCTUnwrap(defaults.data(forKey: "notator.tools.v1"))
                XCTAssertEqual(try PropertyListDecoder().decode(ToolSettings.self, from: data), saved)
                let pencil = Contact()
                pencil.point = CGPoint(x: 380, y: 90)
                surface.touchesBegan([pencil], with: nil)
                surface.touchesEnded([pencil], with: nil)
                XCTAssertTrue(store.isUsingTemporaryEraser)
                surface.touchesBegan([pencil], with: nil)
                hold.phase = .ended
                target.hold(hold)
                XCTAssertTrue(store.isUsingTemporaryEraser)
                surface.touchesCancelled([pencil], with: nil)
                XCTAssertEqual(store.toolSettings, saved)
                XCTAssertEqual(canvas.toolSettings, saved)
                XCTAssertEqual(strip.toolSettings, saved)
                XCTAssertEqual(store.previousTool, previous)
            }
            hold.phase = .began
            target.hold(hold)
            hold.phase = .cancelled
            target.hold(hold)
            XCTAssertEqual(store.toolSettings, saved)
            target.tap()
            XCTAssertEqual(store.toolSettings.activeTool, .eraser)
        }
    }
}
