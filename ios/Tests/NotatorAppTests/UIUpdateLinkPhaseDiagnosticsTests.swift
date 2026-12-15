import Foundation
import XCTest
@testable import NotatorApp

final class UIUpdateLinkPhaseDiagnosticsTests: XCTestCase {
    #if NOTATOR_PEN_PREVIEW
    func testCallbackAndPhysicalConfirmationPairOnceInEitherOrder() throws {
        var early = PreviewPresentationPair()
        XCTAssertNil(early.presented(2.004))
        XCTAssertNil(early.presented(2.005))
        let result = try XCTUnwrap(early.bind(7))
        XCTAssertEqual(result.0, 7)
        XCTAssertEqual(result.1, 2.004)
        XCTAssertNil(early.bind(8))
        XCTAssertNil(early.presented(0))

        var late = PreviewPresentationPair()
        XCTAssertNil(late.bind(0))
        let skip = try XCTUnwrap(late.presented(0))
        XCTAssertEqual(skip.0, 0)
        XCTAssertEqual(skip.1, 0)
        XCTAssertNil(late.presented(2.004))

        var truncated = PreviewPresentationPair()
        XCTAssertNil(truncated.bind(-1))
        XCTAssertNil(truncated.presented(2.004))
    }
    #endif

    func testCanvasWaitsKeepTheOriginalPreviewTimestamp() {
        var frame = RecordedPencilFrame()
        frame.submit(at: 1.01, waitUs: 0, isPreview: true)
        frame.drawableWaitUs += 300
        frame.submit(at: 1.02, waitUs: 50, isPreview: false)
        XCTAssertEqual(frame.drawableWaitUs, 350)
        XCTAssertEqual(frame.renderSubmitTime, 1.01)
        XCTAssertEqual(frame.canvasSubmit, 1.02)
    }

    func testPreviewSlotMatchesOnlyTheSamePhysicalBatch() {
        var batch = PendingPencilTouchBatch()
        for (time, stroke) in [(1.0, 1), (1.0, 1), (1.008, 1), (1.008, 2)] {
            let duplicate = batch.hasInput && time == 1 && stroke == 1
            batch.accumulate(
                earliestTimestamp: time, latestTimestamp: time, deliveryTime: time + 0.006,
                strokeSessionId: UInt64(stroke), isFirstContactAfterIdle: false,
                isFirstContactAfterSave: false, sampleCount: 1
            )
            XCTAssertEqual(batch.previewSlot, duplicate ? 5 : nil)
            XCTAssertEqual(batch.sampleCount, 1)
            batch.previewSlot = 5
        }
        batch.reset()
        XCTAssertNil(batch.previewSlot)
    }

    func testOneSlotCollectsBothSurfacesRegardlessOfCallbackOrder() {
        let collector = BoundedPresentationCollector(capacity: 2)
        collector.recordPresentedTime(1.007, slotId: 0, preview: true)
        collector.recordPresentedTime(1.016, slotId: 0)
        collector.recordPresentedTime(2.016, slotId: 1)
        collector.recordPresentedTime(0, slotId: 1, preview: true)
        collector.recordPresentedTime(3, slotId: -1, preview: true)
        let snapshot = collector.snapshot(count: 2)
        XCTAssertEqual(snapshot[0].presented, 1.016)
        XCTAssertEqual(snapshot[0].previewPresented, 1.007)
        XCTAssertEqual(snapshot[1].presented, 2.016)
        XCTAssertEqual(snapshot[1].previewPresented, 0)
    }

    func testCanvasAndPreviewResultsDoNotReplaceOneAnother() {
        var results = PencilPreviewComparison()
        for (preview, canvas) in [(1.008, 1.016), (1.016, 1.008), (1.008, 1.008), (0, 1.009), (1.010, -2), (-2, 0)] {
            results.record(latest: 1, preview: preview, canvas: canvas, attempted: canvas != -2)
        }
        XCTAssertEqual(results.canvasAttempts, 5)
        XCTAssertEqual(results.bothPresented, 3)
        XCTAssertEqual(results.previewEarlier, 1)
        XCTAssertEqual(results.canvasEarlier, 1)
        XCTAssertEqual(results.previewOnly, 1)
        XCTAssertEqual(results.canvasOnly, 1)
        XCTAssertEqual(results.neitherPresented, 1)
        XCTAssertEqual(results.canvasUnder8_33Ms, 2)
    }

    func testStrictEightMillisecondTargetExcludesContactsAndInvalidTimestamps() {
        var timing = PencilDeliveryTiming()
        for time in [1.008329, 1 + 0.00833, 1.008331, 0, -2, .nan, .infinity] {
            timing.record(latest: 1, delivery: 0, submit: 0, presented: time, continuous: true)
        }
        timing.record(latest: 1, delivery: 0, submit: 0, presented: 1.004, continuous: false)
        XCTAssertEqual(timing.continuousUnder8_33Ms, 1)
        XCTAssertEqual(timing.continuousUnderTarget, 3)
    }

    func testDelayedBatchPairsLatestSampleWithOriginalArrival() {
        var batch = PendingPencilTouchBatch()
        for (sample, arrival) in [(1.0, 1.007), (1.008, 1.015), (1.004, 1.018), (1.008, 1.019)] {
            batch.accumulate(
                earliestTimestamp: sample, latestTimestamp: sample, deliveryTime: arrival,
                strokeSessionId: 1, isFirstContactAfterIdle: false,
                isFirstContactAfterSave: false, sampleCount: 1
            )
        }
        XCTAssertEqual(batch.latestTouchTimestamp, 1.008)
        XCTAssertEqual(batch.latestDeliveryTime, 1.015)
        batch.reset()
        XCTAssertEqual(batch.latestDeliveryTime, 0)
    }

    func testPhysicalLatencyThresholdIsStrictAndIndependentOfMissingStageTimings() {
        var result = PencilDeliveryTiming()
        result.record(latest: 1, delivery: 1.007, submit: 1.008, presented: 1.016, continuous: true)
        result.record(latest: 1, delivery: 0, submit: 1.008, presented: 1 + 0.01667, continuous: true)
        result.record(latest: 1, delivery: 1.009, submit: 1.008, presented: 1.012, continuous: false)
        result.record(latest: 1, delivery: 0, submit: 1.008, presented: 1.012, continuous: true)
        XCTAssertEqual(result.continuousUnderTarget, 2)
        XCTAssertEqual(result.toDeliveryMs.count, 1)
        XCTAssertEqual(result.toSubmitMs.count, 1)
        XCTAssertEqual(result.toDeliveryMs.first ?? 0, 7, accuracy: 0.001)
        XCTAssertEqual(result.toSubmitMs.first ?? 0, 1, accuracy: 0.001)
    }

    func testSkippedFirstContactFollowsOnlyItsOwnStrokeToPresentation() throws {
        var contact = PencilFirstContact()
        XCTAssertNil(contact.observe(stroke: 1, first: true, postSave: true, earliest: 1, presented: 0))
        XCTAssertNil(contact.observe(stroke: 1, first: false, postSave: false, earliest: 1.008, presented: -1))
        let visible = try XCTUnwrap(contact.observe(
            stroke: 1, first: false, postSave: false, earliest: 1.016, presented: 1.042
        ))
        XCTAssertEqual(visible.ms, 42, accuracy: 0.001)
        XCTAssertTrue(visible.postSave)
        XCTAssertNil(contact.observe(stroke: 1, first: false, postSave: false, earliest: 1.024, presented: 1.050))
        XCTAssertNil(contact.observe(stroke: 2, first: true, postSave: false, earliest: 2, presented: 0))
        XCTAssertNil(contact.observe(stroke: 3, first: false, postSave: false, earliest: 3, presented: 3.030))
        XCTAssertNil(contact.observe(stroke: 4, first: true, postSave: false, earliest: 4, presented: -2))
        XCTAssertNil(contact.observe(stroke: 4, first: false, postSave: false, earliest: 4.008, presented: 4.030))
        XCTAssertEqual(contact.recovered, 1)
    }

    func testPipelineUsesPairedGPUValuesAndRejectsMissingOrReversedClocks() throws {
        var timing = PencilFrameTiming(gpuStart: 1.001, gpuEnd: 1.003, presented: 1.016)
        let intervals = try XCTUnwrap(timing.intervals(submitted: 1))
        XCTAssertEqual(intervals.queue, 1, accuracy: 0.001)
        XCTAssertEqual(intervals.gpu, 2, accuracy: 0.001)
        XCTAssertEqual(intervals.display, 13, accuracy: 0.001)
        XCTAssertNil(timing.intervals(submitted: 1.002))
        timing.gpuEnd = 1.017
        XCTAssertNil(timing.intervals(submitted: 1))
        timing.gpuEnd = 0
        XCTAssertNil(timing.intervals(submitted: 1))
    }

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
        XCTAssertEqual(decoded.appBuild, Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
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
        jsonObject.removeValue(forKey: "appBuild")
        jsonObject.removeValue(forKey: "uiUpdateLinkPhaseDiagnostics")
        let legacyData = try JSONSerialization.data(withJSONObject: jsonObject)

        let decodedLegacy = try JSONDecoder().decode(PencilLatencyReport.self, from: legacyData)
        XCTAssertNil(decodedLegacy.appBuild)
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
