import CNotatorCore
import XCTest

@testable import NotatorApp

final class HandwritingReplayTests: XCTestCase {
    func testRepeatableGripMotionPressureAndLifts() throws {
        let trace = HandwritingReplay()
        let points = trace.strokes.flatMap(\.samples)
        let repeatPoints = HandwritingReplay(seed: trace.seed).strokes.flatMap(\.samples)
        XCTAssertEqual(points.map(\.x), repeatPoints.map(\.x))
        XCTAssertEqual(points.map(\.force), repeatPoints.map(\.force))
        XCTAssertNotEqual(points.map(\.y), HandwritingReplay(seed: 42).strokes.flatMap(\.samples).map(\.y))
        XCTAssertEqual(Set(points.map(\.estimation_id)).count, points.count)
        XCTAssertTrue(
            points.allSatisfy {
                (0...1).contains($0.force) && (0...Float.pi / 2).contains($0.altitude)
                    && (0..<(2 * Float.pi)).contains($0.roll_angle)
                    && abs(hypot($0.azimuth_x, $0.azimuth_y) - 1) < 0.001
            })
        XCTAssertGreaterThan(try XCTUnwrap(points.map(\.force).max()), 0.8)
        XCTAssertLessThan(try XCTUnwrap(points.map(\.force).min()), 0.05)
        XCTAssertLessThan(try XCTUnwrap(points.map(\.altitude).min()), 0.45)
        XCTAssertGreaterThan(try XCTUnwrap(points.map(\.altitude).max()), 1.1)
        var end = 0
        for stroke in trace.strokes {
            XCTAssertGreaterThan(stroke.start, end + 10)
            end = stroke.end
            XCTAssertTrue(stroke.samples.allSatisfy { ($0.azimuth_x < 0) == stroke.leftHand })
            for (i, sample) in stroke.samples.enumerated() {
                XCTAssertEqual(sample.timestamp, Double(stroke.start + i) / 240, accuracy: 1e-8)
            }
        }
        XCTAssertEqual(Set(trace.strokes.map(\.leftHand)), [true, false])
    }

    func testPalmAndIntentionalGestureControls() {
        let trace = HandwritingReplay()
        for contact in trace.contacts { XCTAssertEqual(trace.evaluate(contact), contact.expected) }
        XCTAssertFalse(PalmRejection.restoresPan(panning: true, pinching: false, elapsed: 0.18, distance: 8))
        XCTAssertFalse(PalmRejection.restoresPan(panning: true, pinching: false, elapsed: 0.05, distance: 44))
        XCTAssertFalse(PalmRejection.restoresPan(panning: true, pinching: true, elapsed: 0.05, distance: 8))
        for (radius, pinch, hovering, expected) in [
            (26.0, false, true, true), (27, false, true, false), (38, false, false, true),
            (39, false, false, false), (58, true, false, true), (59, true, false, false),
        ] {
            XCTAssertEqual(
                PalmRejection.allowsGesture(
                    radius: radius, pencilDown: false,
                    pinching: pinch, protectWriting: true, hovering: hovering, sinceLift: 1), expected)
        }
    }

    func testPredictionsCannotPeekPastTheDeliveredBatch() throws {
        let trace = HandwritingReplay()
        let points = try XCTUnwrap(trace.strokes.first?.samples)
        var predicted: [NotatorInputSample] = []
        HandwritingReplay.predict(Array(points.prefix(8)), through: 7, into: &predicted)
        XCTAssertEqual(predicted.count, 2)
        XCTAssertTrue(
            predicted.allSatisfy { $0.estimation_id == 0 && $0.is_predicted == 1 && $0.timestamp > points[7].timestamp }
        )
        XCTAssertNotEqual(predicted.first?.x, points[8].x)
        predicted.removeAll()
        HandwritingReplay.predict(points, through: 10, into: &predicted)
        XCTAssertTrue(predicted.isEmpty)
    }
}
