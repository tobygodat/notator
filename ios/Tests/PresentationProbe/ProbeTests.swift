import XCTest
@testable import PresentationProbe

final class ProbeTests: XCTestCase {
    #if targetEnvironment(simulator)
    @MainActor
    func testTimedCommandsReleaseAndStopWithoutFabricatingPresentationTimes() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let controller = try XCTUnwrap(scene.keyWindow?.rootViewController as? ProbeController)
        for _ in 0..<100 where !controller.finished {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(controller.finished)
        XCTAssertEqual(controller.trials.count, 44)
        for mode in ["clear", "opaque", "overlap", "tip"] {
            let rows = controller.trials.filter { $0.mode == mode }
            XCTAssertEqual(rows.count, 11)
            XCTAssertTrue(rows.allSatisfy { $0.presented == nil })
            XCTAssertTrue(rows.allSatisfy { $0.release != nil && $0.gpuEnd != nil })
            for row in rows {
                XCTAssertGreaterThan(try XCTUnwrap(row.release), try XCTUnwrap(row.commit))
            }
        }
    }
    #endif
}
