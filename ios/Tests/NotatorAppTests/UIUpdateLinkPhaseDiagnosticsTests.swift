import Foundation
import XCTest
@testable import NotatorApp

final class UIUpdateLinkPhaseDiagnosticsTests: XCTestCase {
    @MainActor
    func testPhaseInvocationsTrackSeparatelyFromSubmittedFramesAndRoundTripJSON() throws {
        let recorder = PencilLatencyRecorder(
            capacity: 64,
            requestedInputMode: .uiUpdateLinkLowLatency,
            activeFrameLoopLabel: "UIUpdateLink (Low-Latency + Immediate)"
        )

        // Update 1: normal phases run and return early with no Pencil input submitted.
        recorder.recordUIUpdatePhaseInvocation(.beforeEventDispatch)
        recorder.recordUIUpdatePhaseInvocation(
            .afterEventDispatch,
            isPerformingLowLatencyPhases: false,
            isImmediatePresentationExpected: false
        )
        recorder.recordUIUpdateLowLatencyConfirmedDecision(confirmed: false)
        recorder.recordUIUpdatePhaseInvocation(.afterUpdateComplete)

        // Update 2: afterEventDispatch confirms low-latency deferral; afterLowLatencyEventDispatch submits 1 Pencil frame.
        recorder.recordUIUpdatePhaseInvocation(.beforeEventDispatch)
        recorder.recordUIUpdatePhaseInvocation(
            .afterEventDispatch,
            isPerformingLowLatencyPhases: false,
            isImmediatePresentationExpected: true
        )
        recorder.recordUIUpdateLowLatencyConfirmedDecision(confirmed: true)
        recorder.recordUIUpdatePhaseInvocation(
            .afterLowLatencyEventDispatch,
            isPerformingLowLatencyPhases: true,
            isImmediatePresentationExpected: true
        )
        var batch = PendingPencilTouchBatch()
        batch.accumulate(
            earliestTimestamp: 100.0,
            latestTimestamp: 100.004,
            strokeSessionId: 1,
            isFirstContactAfterIdle: true,
            isFirstContactAfterSave: false,
            sampleCount: 2
        )
        let slotId = recorder.beginFrame(
            batch: batch,
            renderStartTime: 100.006,
            usedLowLatencyPhase: true,
            immediatePresentationExpected: true
        )
        XCTAssertEqual(slotId, 0)
        recorder.recordFrameSubmitted(slotId: slotId, submitTime: 100.007)
        recorder.recordUIUpdatePhaseInvocation(.afterUpdateComplete)

        // Update 3: low-latency phase fires and returns early without submitting a Pencil frame.
        recorder.recordUIUpdatePhaseInvocation(.beforeEventDispatch)
        recorder.recordUIUpdatePhaseInvocation(
            .afterEventDispatch,
            isPerformingLowLatencyPhases: false,
            isImmediatePresentationExpected: false
        )
        recorder.recordUIUpdatePhaseInvocation(
            .afterLowLatencyEventDispatch,
            isPerformingLowLatencyPhases: true,
            isImmediatePresentationExpected: false
        )
        recorder.recordUIUpdatePhaseInvocation(.afterUpdateComplete)

        let report = recorder.finalize()
        let expected = UIUpdateLinkPhaseDiagnostics(
            beforeEventDispatchInvocations: 3,
            afterEventDispatchInvocations: 3,
            afterLowLatencyEventDispatchInvocations: 2,
            afterUpdateCompleteInvocations: 3,
            performingLowLatencyPhasesInvocations: 2,
            lowLatencyEventDispatchConfirmedChecks: 2,
            lowLatencyEventDispatchConfirmedDeferrals: 1,
            immediatePresentationExpectedInvocations: 2
        )

        // Phase invocation diagnostics remain populated even on Simulator where Pencil latency stats are unsupported.
        XCTAssertEqual(report.uiUpdateLinkPhaseDiagnostics, expected)
        XCTAssertTrue(expected.hasAnyInvocations)

        // Submitted frame counters only reflect the single submitted Pencil frame, not total phase callbacks.
        XCTAssertEqual(report.lowLatencyPhaseFrames, 1)
        XCTAssertEqual(report.normalPhaseFrames, 0)
        XCTAssertEqual(report.immediatePresentationExpectedFrames, 1)

        // Additive JSON round-trip preserves both phase diagnostics and submitted frame counts.
        let jsonString = report.encodedJSON(pretty: false)
        XCTAssertTrue(jsonString.contains("\"uiUpdateLinkPhaseDiagnostics\""))
        XCTAssertTrue(jsonString.contains("\"beforeEventDispatchInvocations\":3"))
        XCTAssertTrue(jsonString.contains("\"afterEventDispatchInvocations\":3"))
        XCTAssertTrue(jsonString.contains("\"afterLowLatencyEventDispatchInvocations\":2"))
        XCTAssertTrue(jsonString.contains("\"afterUpdateCompleteInvocations\":3"))
        XCTAssertTrue(jsonString.contains("\"performingLowLatencyPhasesInvocations\":2"))
        XCTAssertTrue(jsonString.contains("\"lowLatencyEventDispatchConfirmedChecks\":2"))
        XCTAssertTrue(jsonString.contains("\"lowLatencyEventDispatchConfirmedDeferrals\":1"))
        XCTAssertTrue(jsonString.contains("\"immediatePresentationExpectedInvocations\":2"))

        let decoded = try JSONDecoder().decode(PencilLatencyReport.self, from: Data(jsonString.utf8))
        XCTAssertEqual(decoded.uiUpdateLinkPhaseDiagnostics, expected)
        XCTAssertEqual(decoded.lowLatencyPhaseFrames, 1)
        XCTAssertEqual(decoded.normalPhaseFrames, 0)
        XCTAssertEqual(decoded.immediatePresentationExpectedFrames, 1)
    }

    @MainActor
    func testExistingRecordingsWithoutPhaseDiagnosticsDecodeCleanly() throws {
        let recorder = PencilLatencyRecorder(
            capacity: 64,
            requestedInputMode: .uiUpdateLinkLowLatency,
            activeFrameLoopLabel: "UIUpdateLink (Low-Latency + Immediate)"
        )
        var batch = PendingPencilTouchBatch()
        batch.accumulate(
            earliestTimestamp: 50.0,
            latestTimestamp: 50.002,
            strokeSessionId: 1,
            isFirstContactAfterIdle: true,
            isFirstContactAfterSave: false,
            sampleCount: 1
        )
        _ = recorder.beginFrame(
            batch: batch,
            renderStartTime: 50.004,
            usedLowLatencyPhase: false,
            immediatePresentationExpected: false
        )
        let baselineReport = recorder.finalize()
        let encodedData = Data(baselineReport.encodedJSON(pretty: false).utf8)

        // Simulate a legacy recording JSON captured before `uiUpdateLinkPhaseDiagnostics` existed.
        var jsonObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encodedData) as? [String: Any]
        )
        jsonObject.removeValue(forKey: "uiUpdateLinkPhaseDiagnostics")
        let legacyData = try JSONSerialization.data(withJSONObject: jsonObject)

        let decodedLegacy = try JSONDecoder().decode(PencilLatencyReport.self, from: legacyData)
        XCTAssertNil(decodedLegacy.uiUpdateLinkPhaseDiagnostics)
        XCTAssertEqual(decodedLegacy.requestedInputMode, .uiUpdateLinkLowLatency)
        XCTAssertEqual(decodedLegacy.normalPhaseFrames, 1)
        XCTAssertEqual(decodedLegacy.lowLatencyPhaseFrames, 0)

        // Partial diagnostics objects default omitted counters to 0.
        jsonObject["uiUpdateLinkPhaseDiagnostics"] = ["afterEventDispatchInvocations": 7]
        let partialData = try JSONSerialization.data(withJSONObject: jsonObject)
        let decodedPartial = try JSONDecoder().decode(PencilLatencyReport.self, from: partialData)
        XCTAssertEqual(
            decodedPartial.uiUpdateLinkPhaseDiagnostics,
            UIUpdateLinkPhaseDiagnostics(afterEventDispatchInvocations: 7)
        )
    }

    @MainActor
    func testCanvasPhaseInvocationHookRespectsAttachmentAndBenchmarkMode() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        let bridge = NotatorBridge(databaseURL: directory.appendingPathComponent("phase-diag.sqlite3"))
        defer { bridge.close() }
        let store = NotatorStore(bridge: bridge, defaults: defaults)
        let page = try XCTUnwrap(store.activePage)
        let canvas = MetalInkCanvasUIView(store: store, page: page)
        defer { canvas.tearDownInputLoops() }

        let recorder = PencilLatencyRecorder(
            capacity: 64,
            requestedInputMode: .uiUpdateLinkLowLatency,
            activeFrameLoopLabel: canvas.activeFrameLoopLabel
        )

        // Detached: no-op
        canvas.recordUIUpdatePhaseInvocation(.beforeEventDispatch)
        XCTAssertEqual(recorder.uiUpdateLinkPhaseDiagnostics, UIUpdateLinkPhaseDiagnostics())

        // Attached, normal recording: counts invocations
        canvas.attachPencilLatencyRecorder(recorder)
        canvas.recordUIUpdatePhaseInvocation(.beforeEventDispatch)
        canvas.recordUIUpdatePhaseInvocation(
            .afterEventDispatch,
            isPerformingLowLatencyPhases: false,
            isImmediatePresentationExpected: true
        )
        canvas.recordUIUpdatePhaseInvocation(.afterUpdateComplete)

        // Synthetic benchmark active: must not pollute Pencil latency diagnostics
        canvas.setBenchmarkActive(true)
        canvas.recordUIUpdatePhaseInvocation(
            .afterLowLatencyEventDispatch,
            isPerformingLowLatencyPhases: true,
            isImmediatePresentationExpected: true
        )
        canvas.setBenchmarkActive(false)
        canvas.attachPencilLatencyRecorder(nil)

        XCTAssertEqual(
            recorder.uiUpdateLinkPhaseDiagnostics,
            UIUpdateLinkPhaseDiagnostics(
                beforeEventDispatchInvocations: 1,
                afterEventDispatchInvocations: 1,
                afterLowLatencyEventDispatchInvocations: 0,
                afterUpdateCompleteInvocations: 1,
                performingLowLatencyPhasesInvocations: 0,
                lowLatencyEventDispatchConfirmedChecks: 0,
                lowLatencyEventDispatchConfirmedDeferrals: 0,
                immediatePresentationExpectedInvocations: 1
            )
        )
    }
}
