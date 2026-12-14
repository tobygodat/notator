#if targetEnvironment(simulator)
    import UIKit
    import XCTest
    @testable import NotatorApp

    @MainActor final class InkSimulatorTests: XCTestCase {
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
