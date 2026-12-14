#if targetEnvironment(simulator)
    import UIKit
    import XCTest
    @testable import NotatorApp

    @MainActor final class InkSimulatorTests: XCTestCase {
        // Measure the mesh sent to Metal before adding the temporary predicted tail.
        // The trace is distinct from the one timed by the on-screen replay.
        func testTipTrackingOnCoalescedHandwriting() throws {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let bridge = NotatorBridge(databaseURL: dir.appendingPathComponent("ink.sqlite"))
            defer {
                bridge.close()
                try? FileManager.default.removeItem(at: dir)
            }
            let id = try XCTUnwrap(
                bridge.createNotebook(
                    title: "Tracking", folderId: nil, surface: .warmAlabaster, template: .blank
                ))
            let page = try XCTUnwrap(bridge.getNotebookDetail(id: id)?.pages.first)
            XCTAssertTrue(bridge.openPage(id: page.id))
            let trace = HandwritingReplay(seed: 902_371)
            XCTAssertEqual(trace.strokes.count, 22)
            var results: [String: Double] = [:]
            for tool in [ToolKind.pen, .pencil] {
                var settings = ToolSettings()
                settings.activeTool = tool
                settings.scribbleToEraseEnabled = false
                bridge.setBrush(settings.toCBrushConfig(for: .warmAlabaster))
                var gaps: [Double] = []
                for stroke in trace.strokes {
                    let points = stroke.samples
                    _ = bridge.strokeBegin(points[0], zoom: 1.25)
                    for i in stride(from: 1, to: points.count, by: 2) {
                        let end = min(i + 1, points.count - 1)
                        _ = bridge.strokeAppend(Array(points[i...end]))
                        let input = points[end]
                        bridge.withActiveVertices { vertices in
                            let n = vertices.count
                            guard n >= 6 else { return XCTFail("Missing contact") }
                            let a = vertices[n - 3]
                            let b = vertices[n - 1]
                            let x: Float
                            let y: Float
                            if tool == .pencil {
                                // Invert the final sweep's padded local UV transform.
                                let p = vertices[n - 6]
                                let q = vertices[n - 5]
                                let r = vertices[n - 4]
                                let t = (p.edge_dist - 1) / (r.u - q.u)
                                x = (p.x + r.x) / 2 + (r.x - q.x) * t
                                y = (p.y + r.y) / 2 + (r.y - q.y) * t
                            } else if a.u == 0 && a.v == 0 {
                                x = a.x
                                y = a.y
                            } else {
                                x = (a.x + b.x) / 2
                                y = (a.y + b.y) / 2
                            }
                            gaps.append(1.25 * Double(hypot(x - input.x, y - input.y)))
                        }
                    }
                    _ = bridge.strokeCancel()
                }
                XCTAssertEqual(gaps.count, trace.strokes.reduce(0) { $0 + $1.samples.count / 2 })
                XCTAssertTrue(gaps.allSatisfy(\.isFinite))
                results[tool.rawValue] = InkBenchmarkRunner.percentiles(gaps).p95
            }
            let report = XCTAttachment(data: try JSONEncoder().encode(results), uniformTypeIdentifier: "public.json")
            report.name = "TipTracking"
            report.lifetime = .keepAlways
            add(report)
        }

        func testLiveHandwritingForBothTools() async throws {
            XCTAssertEqual(Bundle.main.bundleIdentifier, "com.tobygodat.notator.inksimulator")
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
            let original = try XCTUnwrap(store.activePage)
            let view = MetalInkCanvasUIView(store: store, page: original)
            store.attachCanvasView(view)
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            let host = UIViewController()
            host.view = view
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer {
                if store.isBenchmarkRunning { store.cancelBenchmark() }
                window.isHidden = true
                view.tearDownInputLoops()
            }
            view.layoutIfNeeded()
            for tool in [ToolKind.pen, .pencil] {
                store.selectTool(tool)
                let settings = store.toolSettings
                store.latestBenchmarkReport = nil
                store.startBenchmark(replayHandwriting: true)
                let temp = try XCTUnwrap(store.activePage)
                view.updateDocument(pages: [temp], activePage: temp)
                view.toolSettings = store.toolSettings
                for _ in 0..<600 {
                    try await Task.sleep(for: .milliseconds(100))
                    if !store.isBenchmarkRunning { break }
                }
                let result = try XCTUnwrap(store.latestBenchmarkReport)
                let replay = try XCTUnwrap(result.handwriting)
                XCTAssertEqual(result.validationFailures, 0)
                XCTAssertEqual(result.workloads.map(\.workload), ["Right hand", "Left hand"])
                XCTAssertEqual(result.workloads.reduce(0) { $0 + $1.frames }, result.totalFrames)
                XCTAssertTrue(result.workloads.allSatisfy { $0.renderWallMs.count > 0 && $0.gpuMs.count > 0 })
                XCTAssertEqual(result.presentationSupport, .simulatorUnsupported)
                let proof = XCTAttachment(string: result.encodedJSON())
                proof.name = "Replay-\(tool.rawValue)-report"
                proof.lifetime = .keepAlways
                add(proof)
                XCTAssertEqual(replay.tool, tool.rawValue)
                XCTAssertEqual(replay.contactsChecked, 12)
                XCTAssertEqual(replay.contactFailures, 0)
                XCTAssertEqual(replay.samples - replay.strokes, replay.corrections)
                XCTAssertGreaterThan(replay.predictions, 100)
                XCTAssertNil(bridge.getNotebookDetail(id: temp.notebookId))
                XCTAssertEqual(store.activePage?.id, original.id)
                XCTAssertEqual(store.toolSettings, settings)
                view.updateDocument(pages: [original], activePage: original)
                view.toolSettings = settings
            }
        }
    }
#endif
