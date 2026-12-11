import CNotatorCore
import CoreGraphics
import XCTest
@testable import NotatorApp

final class PredictionTests: XCTestCase {
    private func point(_ x: Float, _ y: Float, _ tick: Int, zoom: CGFloat = 1) -> NotatorInputSample {
        var s = NotatorInputSample()
        s.x = x / Float(zoom)
        s.y = y / Float(zoom)
        s.timestamp = Double(tick) / 240
        s.estimation_id = 42
        return s
    }

    func testOneFrameBridgeIsZoomIndependentAndNeverFeedsItself() throws {
        for zoom: CGFloat in [1, 2.6, 4.5] {
            var prediction = PencilPrediction()
            prediction.begin(point(0, 0, 0, zoom: zoom))
            let run = [point(6, 0, 1, zoom: zoom), point(12, 0, 2, zoom: zoom)]
            let p = try XCTUnwrap(prediction.bridgeGap(after: run, zoom: zoom, hasPrediction: false))
            XCTAssertEqual(p.x * Float(zoom), 14.2, accuracy: 0.001)
            XCTAssertEqual(p.estimation_id, 0)
            XCTAssertEqual(p.is_predicted, 1)
            XCTAssertNil(prediction.bridgeGap(after: [point(18, 0, 3, zoom: zoom)], zoom: zoom, hasPrediction: false))
            XCTAssertNil(prediction.bridgeGap(after: [point(24, 0, 4, zoom: zoom)], zoom: zoom, hasPrediction: true))
            XCTAssertNotNil(prediction.bridgeGap(after: [point(30, 0, 5, zoom: zoom)], zoom: zoom, hasPrediction: false))
        }
    }

    func testPredictionStopsOnCornersPausesDecelerationAndDots() {
        for end in [point(5, 5, 2), point(0, 0, 2), point(10, 0, 10), point(7, 0, 2), point(5, 0, 2)] {
            var prediction = PencilPrediction()
            prediction.begin(point(0, 0, 0))
            prediction.record(point(5, 0, 1))
            XCTAssertNil(prediction.bridgeGap(after: [end], zoom: 1, hasPrediction: false))
        }
    }
}
