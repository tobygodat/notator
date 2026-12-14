import UIKit
import XCTest
@testable import NotatorApp

final class AgentSharingTests: XCTestCase {
    @MainActor
    func testBoxClipsToZoomedPageAndMapsFeedbackBackToInk() throws {
        let id = UUID().uuidString
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        let bridge = NotatorBridge(databaseURL: folder.appendingPathComponent("notes.sqlite"))
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        defer {
            bridge.close()
            defaults.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: folder)
        }
        let store = NotatorStore(bridge: bridge, defaults: defaults)
        let page = try XCTUnwrap(store.activePage)
        let frame = CGRect(x: -80, y: 40, width: 1200, height: 1600)
        let crop = try XCTUnwrap(AnswerSelection(
            start: CGPoint(x: 520, y: 440), end: CGPoint(x: 220, y: 0), pageFrame: frame, page: page
        ))
        XCTAssertEqual(crop.box, CGRect(x: 220, y: 40, width: 300, height: 400))
        XCTAssertEqual(crop.region.minX, CGFloat(page.canvasWidthPoints) / 4, accuracy: 0.001)
        XCTAssertEqual(crop.region.minY, 0)
        XCTAssertNil(AnswerSelection(start: .zero, end: CGPoint(x: 10, y: 10), pageFrame: frame, page: page))

        let before = try XCTUnwrap(AnswerImage(page: page, bridge: bridge))
        XCTAssertThrowsError(try before.png(region: .zero))
        XCTAssertNotNil(bridge.addAgentInk(page: page, paths: [[[0.7, 0.7], [0.9, 0.9]]]))
        let outside = try XCTUnwrap(AnswerImage(page: page, bridge: bridge))
        XCTAssertEqual(try before.png(region: crop.region), try outside.png(region: crop.region))
        XCTAssertNotNil(bridge.addAgentInk(page: page, paths: [[[0, 0.5], [1, 0.75]]], region: crop.region))
        let inside = try XCTUnwrap(AnswerImage(page: page, bridge: bridge))
        XCTAssertNotEqual(try inside.png(region: crop.region), try outside.png(region: crop.region))
        store.flushPendingPageSave(force: true)
        let ink = try XCTUnwrap(bridge.exportPageStrokes(pageId: page.id)?.strokes.last)
        let first = try XCTUnwrap(ink.points.first)
        XCTAssertEqual(first.x, page.canvasWidthPoints / 4, accuracy: 0.05)
        XCTAssertEqual(first.y, page.heightPoints / 8, accuracy: 0.05)
        XCTAssertEqual(try XCTUnwrap(ink.points.last).x, page.canvasWidthPoints / 2, accuracy: 0.05)
    }

    func testLinkRestrictions() throws {
        let token = String(repeating: "a", count: 64)
        for origin in ["http://example.org", "https://user@example.org", "https://example.org/test", "https://example.org?x=y"] {
            XCTAssertNil(AgentPairing(origin + "#" + token, drawing: true))
        }
        let request = try XCTUnwrap(AgentPairing("https://example.org#" + token, drawing: false)).request
        XCTAssertEqual(request.url?.absoluteString, "wss://example.org/share?draw=0")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + token)
    }

    @MainActor
    func testSavedDrawingIsOneEditAndSnapshotsAreImmutable() throws {
        let id = UUID().uuidString
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        let database = folder.appendingPathComponent("ink.sqlite")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        let bridge = NotatorBridge(databaseURL: database)
        defer {
            defaults.removePersistentDomain(forName: id)
            bridge.close()
            try? FileManager.default.removeItem(at: folder)
        }
        let store = NotatorStore(bridge: bridge, defaults: defaults)
        let page = try XCTUnwrap(store.activePage)
        let blank = try XCTUnwrap(AnswerImage(page: page, bridge: bridge))
        XCTAssertNil(bridge.snapshot(pageID: "other"))
        let paths: [[[Float]]] = [[[0.2, 0.2], [0.5, 0.5]], [[0.6, 0.3], [0.7, 0.7]]]
        XCTAssertNil(bridge.addAgentInk(page: page, paths: paths + [[[0, 0], [2, 1]]]))
        XCTAssertEqual(bridge.pageStrokeCount(), 0)
        XCTAssertNotNil(bridge.addAgentInk(page: page, paths: paths))
        XCTAssertEqual(bridge.pageStrokeCount(), 2)
        let ink = try XCTUnwrap(AnswerImage(page: page, bridge: bridge))
        store.performUndo()
        XCTAssertEqual(bridge.pageStrokeCount(), 0)
        store.performRedo()
        XCTAssertEqual(bridge.pageStrokeCount(), 2)
        store.flushPendingPageSave(force: true)
        bridge.close()
        let reader = NotatorBridge(databaseURL: database)
        defer { reader.close() }
        XCTAssertTrue(reader.openPage(id: page.id))
        XCTAssertEqual(reader.pageStrokeCount(), 2)
        XCTAssertNotEqual(try ink.png(), try blank.png())
        let saved = try XCTUnwrap(reader.exportPageStrokes(pageId: page.id))
        XCTAssertEqual(saved.strokes.count, paths.count)
        // NTR3 rounds positions to 0.05 pt, so a reopened image can antialias differently.
        for (stroke, path) in zip(saved.strokes, paths) {
            let first = try XCTUnwrap(stroke.points.first)
            let last = try XCTUnwrap(stroke.points.last)
            XCTAssertEqual(first.x, path[0][0] * page.canvasWidthPoints, accuracy: 0.05)
            XCTAssertEqual(first.y, path[0][1] * page.heightPoints, accuracy: 0.05)
            XCTAssertEqual(last.x, path[1][0] * page.canvasWidthPoints, accuracy: 0.05)
            XCTAssertEqual(last.y, path[1][1] * page.heightPoints, accuracy: 0.05)
        }
    }

    @MainActor
    func testDensePageSnapshotCost() async throws {
        let id = UUID().uuidString
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        let bridge = NotatorBridge(databaseURL: folder.appendingPathComponent("notes.sqlite"))
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        defer {
            bridge.close()
            defaults.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: folder)
        }
        let store = NotatorStore(bridge: bridge, defaults: defaults)
        let page = try XCTUnwrap(store.activePage)
        for row in 0..<40 {
            let y = Float(row + 1) / 42
            var paths: [[[Float]]] = []
            for column in 0..<5 {
                var path: [[Float]] = []
                for i in 0..<50 {
                    let x = Float(column) * 0.19 + 0.03 + Float(i) * 0.003
                    path.append([x, y + 0.006 * sin(Float(i))])
                }
                paths.append(path)
            }
            XCTAssertNotNil(bridge.addAgentInk(page: page, paths: paths))
        }
        XCTAssertEqual(bridge.pageStrokeCount(), 200)
        var costs: [Double] = []
        for _ in 0..<100 {
            let start = CACurrentMediaTime()
            let snapshot = AnswerImage(page: page, bridge: bridge)
            costs.append((CACurrentMediaTime() - start) * 1000)
            XCTAssertNotNil(snapshot)
        }
        let image = try XCTUnwrap(AnswerImage(page: page, bridge: bridge))
        let start = CACurrentMediaTime()
        let bytes = try await Task.detached { try image.png().count }.value
        print("Notator snapshot 200 strokes, main p95 ms", costs.sorted()[94],
              "worker round trip ms", (CACurrentMediaTime() - start) * 1000, "PNG bytes", bytes)
        XCTAssertTrue((1...6 * 1024 * 1024).contains(bytes))
    }
}
