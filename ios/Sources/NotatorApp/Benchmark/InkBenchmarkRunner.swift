import CNotatorCore
import Darwin
import Foundation
import Metal
import QuartzCore
import SwiftUI
import UIKit
import os

// MARK: - Benchmark Report Models (JSON-Serializable)

public struct BenchmarkPercentiles: Codable, Sendable {
    public let p50: Double
    public let p95: Double
    public let p99: Double
    public let max: Double
    public let mean: Double
    public let count: Int
}

public struct BenchmarkIterationSummary: Codable, Sendable, Identifiable {
    public var id: Int { iteration }
    public let iteration: Int
    public let frameCount: Int
    public let effectiveHz: Double
    public let frameDtMs: BenchmarkPercentiles
    public let droppedOver9_5Ms: Int
    public let droppedOver13_0Ms: Int
    public let droppedForScreenHz: Int
    public let dirtyTilesTotal: Int
    public let dirtyTilesMidStroke: Int
    public let rustAppendUs: BenchmarkPercentiles
    public let rustEstPatchUs: BenchmarkPercentiles
    public let nextDrawableWaitUs: BenchmarkPercentiles
    public let gpuMs: BenchmarkPercentiles
    public let thermalState: String
}

public struct InkBenchmarkReport: Codable, Sendable, Identifiable {
    public var id: String { timestampISO }
    public let timestampISO: String
    public let deviceModel: String
    public let systemVersion: String
    public let screenMaxFps: Int
    public let seededStrokeCount: Int
    public let iterationsCompleted: Int
    public let totalFrames: Int
    public let effectiveHz: Double
    public let frameDtMs: BenchmarkPercentiles
    public let droppedOver9_5Ms: Int
    public let droppedOver13_0Ms: Int
    public let droppedForScreenHz: Int
    public let rustAppendUs: BenchmarkPercentiles
    public let rustEstPatchUs: BenchmarkPercentiles
    public let rustPredUs: BenchmarkPercentiles
    public let tileRasterCpuUs: BenchmarkPercentiles
    public let dirtyTilesTotal: Int
    public let dirtyTilesMidStroke: Int
    public let nextDrawableWaitUs: BenchmarkPercentiles
    public let encodeSubmitUs: BenchmarkPercentiles
    public let strokeEndSaveUs: BenchmarkPercentiles
    public let gpuMs: BenchmarkPercentiles
    public let touchToPresentedMs: BenchmarkPercentiles
    public let physFootprintMB: Double
    public let thermalState: String
    public let iterations: [BenchmarkIterationSummary]

    public func encodedJSON(pretty: Bool = true) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        guard let data = try? encoder.encode(self),
              let str = String(data: data, encoding: .utf8)
        else { return "{}" }
        return str
    }
}

// MARK: - Zero-Alloc Per-Frame Ring Sample & Thread-Safe Async GPU/Present Collector

private struct BenchmarkFrameSample {
    var iteration: Int = 0
    var frameId: Int = 0
    var isMidStroke: Bool = false
    var displayLinkDtMs: Double = 0
    var rustAppendUs: Double = 0
    var rustEstPatchUs: Double = 0
    var rustPredUs: Double = 0
    var tileRasterCpuUs: Double = 0
    var dirtyTileCount: Int = 0
    var nextDrawableWaitUs: Double = 0
    var encodeSubmitUs: Double = 0
    var strokeEndSaveUs: Double = 0
}

private final class AsyncGPUCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var gpuDurationByFrame: [Double]
    private var presentedByFrame: [CFTimeInterval]
    private var touchTimestampByFrame: [CFTimeInterval]

    init(capacity: Int) {
        gpuDurationByFrame = Array(repeating: -1.0, count: capacity)
        presentedByFrame = Array(repeating: -1.0, count: capacity)
        touchTimestampByFrame = Array(repeating: -1.0, count: capacity)
    }

    func recordTouchTimestamp(_ ts: CFTimeInterval, frameId: Int) {
        lock.lock()
        if frameId >= 0 && frameId < touchTimestampByFrame.count {
            touchTimestampByFrame[frameId] = ts
        }
        lock.unlock()
    }

    func recordGPUDuration(_ ms: Double, frameId: Int) {
        lock.lock()
        if frameId >= 0 && frameId < gpuDurationByFrame.count {
            gpuDurationByFrame[frameId] = ms
        }
        lock.unlock()
    }

    func recordPresentedTime(_ ts: CFTimeInterval, frameId: Int) {
        lock.lock()
        if frameId >= 0 && frameId < presentedByFrame.count {
            presentedByFrame[frameId] = ts
        }
        lock.unlock()
    }

    func snapshot(count: Int) -> (gpuMs: [Double], touchToPresentedMs: [Double], gpuByFrame: [Double]) {
        lock.lock()
        defer { lock.unlock() }
        let n = min(count, gpuDurationByFrame.count)
        var gpu: [Double] = []
        var latency: [Double] = []
        gpu.reserveCapacity(n)
        latency.reserveCapacity(n)
        for i in 0..<n {
            let g = gpuDurationByFrame[i]
            if g >= 0 {
                gpu.append(g)
            }
            let p = presentedByFrame[i]
            let t = touchTimestampByFrame[i]
            if p > 0 && t > 0 && p >= t && (p - t) < 0.5 {
                latency.append((p - t) * 1000.0)
            }
        }
        return (gpu, latency, Array(gpuDurationByFrame.prefix(n)))
    }
}

// MARK: - Deterministic SplitMix64 PRNG

private struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextFloat(in range: ClosedRange<Float>) -> Float {
        let unit = Float(nextUInt64() >> 40) / Float(1 << 24)
        return range.lowerBound + unit * (range.upperBound - range.lowerBound)
    }
}

// MARK: - 120Hz End-to-End On-Device Benchmark Runner

@MainActor
final class InkBenchmarkRunner {
    private static let logger = Logger(subsystem: "com.tobygodat.notator", category: "Benchmark")

    private struct ScheduledStroke {
        let sampleCount: Int
        let startX: Float
        let startY: Float
        let amplitudeX: Float
        let amplitudeY: Float
        let frequency: Float
        let phase: Float
    }

    private static let strokeLengths = [50, 200, 600, 1500]
    private static let samplesPerFrame = 4 // ~590 frames/iter (~5s at 120Hz), 240Hz coalesced + delayed estimations
    private static let warmupFrames = 12
    private static let seededStrokeCount = 200

    private weak var store: NotatorStore?
    private weak var canvasView: MetalInkCanvasUIView?
    private var isRunning: Bool = false
    private var totalIterations: Int = 5

    // Restore state after temporary benchmark notebook finishes
    private var previousNotebookId: String?
    private var previousPageIndex: Int = 0
    private var benchmarkNotebookId: String?
    private var benchmarkPageId: String?
    private var previousToolSettings: ToolSettings?

    // Live run state (zero-alloc hot loop)
    private var phase: RunPhase = .idle
    private var warmupRemaining: Int = 0
    private var currentIteration: Int = 0
    private var currentStrokeIdx: Int = 0
    private var currentSampleIdx: Int = 0
    private var strokeActive: Bool = false
    private var frameCounter: Int = 0
    private var prevLinkTimestamp: CFTimeInterval = 0
    private var nextEstimationId: UInt64 = 1

    private var samplesBuffer: [BenchmarkFrameSample] = []
    private var collector: AsyncGPUCollector?
    private var pendingEstimations: [(deliverFrame: Int, sample: NotatorInputSample)] = []
    private var activeStrokePlan: [ScheduledStroke] = []
    private var batchScratch: [NotatorInputSample] = []
    private var estScratch: [NotatorInputSample] = []
    private var predScratch: [NotatorInputSample] = []

    private var onProgress: ((_ iteration: Int, _ totalIterations: Int, _ status: String) -> Void)?
    private var onComplete: ((InkBenchmarkReport) -> Void)?

    private enum RunPhase {
        case idle
        case warmup
        case running
        case interIterationReset
        case finishing
    }

    static var isLaunchBenchmarkRequested: Bool {
        ProcessInfo.processInfo.arguments.contains("--perf-bench")
    }

    static var launchIterations: Int {
        for arg in ProcessInfo.processInfo.arguments {
            if arg.hasPrefix("--perf-bench-iterations="),
               let val = Int(arg.replacingOccurrences(of: "--perf-bench-iterations=", with: "")),
               (1...20).contains(val)
            {
                return val
            }
        }
        return 5
    }

    func start(
        store: NotatorStore,
        canvasView: MetalInkCanvasUIView,
        iterations: Int = 5,
        onProgress: @escaping (_ iteration: Int, _ totalIterations: Int, _ status: String) -> Void,
        onComplete: @escaping (InkBenchmarkReport) -> Void
    ) {
        guard !isRunning else { return }
        self.store = store
        self.canvasView = canvasView
        self.totalIterations = max(1, iterations)
        self.onProgress = onProgress
        self.onComplete = onComplete
        self.isRunning = true

        // Preserve user workspace cleanly
        previousNotebookId = store.activeNotebook?.id
        previousPageIndex = store.activePageIndex
        previousToolSettings = store.toolSettings

        store.flushPendingPageSave()
        store.activePopover = .none
        store.isSqueezePaletteVisible = false

        // Create isolated benchmark notebook so real user notes remain untouched
        guard let benchId = store.createNotebook(
            title: "120Hz Benchmark",
            surface: .warmAlabaster,
            template: .dotted
        ) else {
            isRunning = false
            return
        }
        benchmarkNotebookId = benchId
        store.toolSettings.activeTool = .pen
        store.toolSettings.penTip = .fountain
        store.toolSettings.smoothing = 0.30
        store.toolSettings.pressureDynamics = 0.72
        store.toolSettings.scribbleToEraseEnabled = true
        store.toolSettings.holdToSnapEnabled = true
        store.syncBrush()

        onProgress(0, totalIterations, "Seeding 200 dense strokes…")
        seedDensePage(bridge: store.bridge)
        if let benchPageId = store.activePage?.id {
            benchmarkPageId = benchPageId
            // Re-open the persisted 200-stroke page so seeding does not keep 200 undo entries resident.
            _ = store.bridge.openPage(id: benchPageId)
            store.syncBrush()
        }
        canvasView.invalidateAllTiles()

        // Pre-allocate zero-alloc buffers for the full run
        let estFramesPerIter = Self.strokeLengths.reduce(0) { $0 + ($1 / Self.samplesPerFrame) + 6 }
        let maxCapacity = (estFramesPerIter + 32) * totalIterations
        samplesBuffer.removeAll(keepingCapacity: true)
        samplesBuffer.reserveCapacity(maxCapacity)
        pendingEstimations.removeAll(keepingCapacity: true)
        pendingEstimations.reserveCapacity(64)
        batchScratch.removeAll(keepingCapacity: true)
        batchScratch.reserveCapacity(16)
        estScratch.removeAll(keepingCapacity: true)
        estScratch.reserveCapacity(16)
        predScratch.removeAll(keepingCapacity: true)
        predScratch.reserveCapacity(8)

        let gpuCollector = AsyncGPUCollector(capacity: maxCapacity + 64)
        self.collector = gpuCollector

        store.renderer?.onFrameGPUCompleted = { frameId, gpuMs in
            gpuCollector.recordGPUDuration(gpuMs, frameId: frameId)
        }
        store.renderer?.onFramePresented = { frameId, presentedTime in
            gpuCollector.recordPresentedTime(presentedTime, frameId: frameId)
        }

        buildIterationPlan(iteration: 0)
        phase = .warmup
        warmupRemaining = Self.warmupFrames
        currentIteration = 0
        currentStrokeIdx = 0
        currentSampleIdx = 0
        strokeActive = false
        frameCounter = 0
        prevLinkTimestamp = 0
        nextEstimationId = 1

        canvasView.benchmarkFrameTick = { [weak self] frameTimestamp, now in
            self?.stepFrame(frameTimestamp: frameTimestamp, now: now)
        }
        canvasView.benchmarkRenderMetricsSink = { [weak self] frameId, metrics in
            self?.recordRenderMetrics(frameId: frameId, metrics: metrics)
        }
        canvasView.setBenchmarkActive(true)
    }

    func cancel() {
        guard isRunning else { return }
        cleanupHarness()
    }

    // MARK: - Seed 200 Dense Strokes (180 FountainPen + 20 Highlighter, ~12k pts)

    private func seedDensePage(bridge: NotatorBridge) {
        var rng = SplitMix64(seed: 0x5EED_120B_E4C4_0001)
        var scratch: [NotatorInputSample] = []
        scratch.reserveCapacity(64)
        var t: Double = 1.0

        for idx in 0..<Self.seededStrokeCount {
            let isHighlighter = idx < 20
            let cfg = NotatorBrushConfig(
                tool: isHighlighter ? NOTATOR_TOOL_HIGHLIGHTER : NOTATOR_TOOL_FOUNTAIN_PEN,
                width_pt: isHighlighter ? 15.0 : rng.nextFloat(in: 1.6...3.2),
                color_r: isHighlighter ? 0.957 : 0.102,
                color_g: isHighlighter ? 0.827 : 0.098,
                color_b: isHighlighter ? 0.369 : 0.094,
                color_a: isHighlighter ? 0.32 : 1.0,
                smoothing: 0.30,
                pressure_sensitivity: 0.72,
                tilt_sensitivity: isHighlighter ? 0.5 : 0.75,
                scribble_to_erase_enabled: 0,
                hold_to_snap_enabled: 0,
                eraser_highlighter_only: 0,
                _pad: 0
            )
            bridge.setBrush(cfg)

            let row = Float(idx % 25)
            let baseY: Float = 54.0 + row * 28.0 + rng.nextFloat(in: -4...4)
            let startX: Float = 44.0 + rng.nextFloat(in: 0...140)
            let spanX: Float = rng.nextFloat(in: 220...420)
            let pts = 60

            let first = makeSyntheticSample(
                x: startX,
                y: baseY,
                t: t,
                force: 0.55,
                estId: 0,
                isPredicted: false
            )
            _ = bridge.strokeBegin(first)
            scratch.removeAll(keepingCapacity: true)
            for p in 1..<pts {
                let frac = Float(p) / Float(pts - 1)
                t += 1.0 / 240.0
                let x = startX + frac * spanX
                let y = baseY + sin(frac * 18.0 + Float(idx)) * 7.5
                scratch.append(makeSyntheticSample(
                    x: x,
                    y: y,
                    t: t,
                    force: 0.35 + 0.45 * abs(sin(frac * 9.0)),
                    estId: 0,
                    isPredicted: false
                ))
            }
            _ = bridge.strokeAppend(scratch)
            _ = bridge.strokeEnd()
            t += 0.05
        }
        _ = bridge.saveActivePage()
    }

    private func buildIterationPlan(iteration: Int) {
        var rng = SplitMix64(seed: 0xBEEF_0000_0000_0001 ^ UInt64(iteration &* 7919))
        activeStrokePlan = Self.strokeLengths.enumerated().map { idx, count in
            ScheduledStroke(
                sampleCount: count,
                startX: 52.0 + Float(idx) * 26.0,
                startY: 110.0 + Float((iteration * 4 + idx) % 14) * 42.0,
                amplitudeX: rng.nextFloat(in: 190...260),
                amplitudeY: rng.nextFloat(in: 18...34),
                frequency: rng.nextFloat(in: 2.5...5.5),
                phase: rng.nextFloat(in: 0...6.28)
            )
        }
    }

    // MARK: - Live 120Hz CAMetalDisplayLink / CADisplayLink Frame Step

    private func stepFrame(frameTimestamp: CFTimeInterval, now: CFTimeInterval) -> Int? {
        guard let store, let canvasView else { return nil }
        let bridge = store.bridge

        switch phase {
        case .idle, .finishing:
            return nil

        case .warmup:
            warmupRemaining -= 1
            if warmupRemaining <= 0 {
                phase = .running
                prevLinkTimestamp = frameTimestamp
                onProgress?(
                    currentIteration + 1,
                    totalIterations,
                    "Iteration \(currentIteration + 1) / \(totalIterations) · Drawing"
                )
            }
            return nil

        case .interIterationReset:
            // Reset page back to the clean 200-stroke baseline between iterations so strokes and
            // undo history do not accumulate across iterations.
            var resetDirty = NotatorRect(min_x: 0, min_y: 0, max_x: -1, max_y: -1)
            for _ in 0..<activeStrokePlan.count {
                let d = bridge.undo()
                if !d.isEmpty {
                    if resetDirty.isEmpty {
                        resetDirty = d
                    } else {
                        resetDirty = NotatorRect(
                            min_x: min(resetDirty.min_x, d.min_x),
                            min_y: min(resetDirty.min_y, d.min_y),
                            max_x: max(resetDirty.max_x, d.max_x),
                            max_y: max(resetDirty.max_y, d.max_y)
                        )
                    }
                }
            }
            _ = bridge.saveActivePage()
            if let benchPageId = benchmarkPageId {
                _ = bridge.openPage(id: benchPageId)
                store.syncBrush()
            }
            pendingEstimations.removeAll(keepingCapacity: true)
            if !resetDirty.isEmpty {
                canvasView.invalidateDirtyRect(resetDirty)
            }
            buildIterationPlan(iteration: currentIteration)
            phase = .warmup
            warmupRemaining = 4
            return nil

        case .running:
            let dtMs = prevLinkTimestamp > 0 ? (frameTimestamp - prevLinkTimestamp) * 1000.0 : (1000.0 / 120.0)
            prevLinkTimestamp = frameTimestamp

            let frameId = frameCounter
            frameCounter += 1

            var sample = BenchmarkFrameSample(
                iteration: currentIteration + 1,
                frameId: frameId,
                isMidStroke: true,
                displayLinkDtMs: dtMs
            )

            let strokeSpec = activeStrokePlan[currentStrokeIdx]
            let touchNow = now
            collector?.recordTouchTimestamp(touchNow, frameId: frameId)

            // 1. Begin stroke if needed
            if !strokeActive {
                canvasView.setStrokeActive(true)
                let firstPt = evalStrokePoint(strokeSpec, index: 0, timestamp: touchNow)
                let t0 = CACurrentMediaTime()
                let res = bridge.strokeBegin(firstPt)
                sample.rustAppendUs += (CACurrentMediaTime() - t0) * 1_000_000.0
                if res.committed_changed != 0 {
                    canvasView.handleCommittedDirtyRect(res.dirty_rect, deferIfStrokeActive: true)
                }
                strokeActive = true
                currentSampleIdx = 1
            }

            // 2. Append 240Hz coalesced batch for this frame
            batchScratch.removeAll(keepingCapacity: true)
            let endIdx = min(currentSampleIdx + Self.samplesPerFrame, strokeSpec.sampleCount)
            for idx in currentSampleIdx..<endIdx {
                let estId = nextEstimationId
                nextEstimationId &+= 1
                let s = evalStrokePoint(
                    strokeSpec,
                    index: idx,
                    timestamp: touchNow - Double(endIdx - 1 - idx) * (1.0 / 240.0),
                    estId: estId
                )
                batchScratch.append(s)

                // Queue realistic delayed wireless Pencil estimation update (+2 frames ≈ 16ms)
                var refined = s
                refined.force = min(1.0, s.force + 0.08)
                refined.altitude = max(0.35, s.altitude - 0.05)
                pendingEstimations.append((deliverFrame: frameId + 2, sample: refined))
            }
            currentSampleIdx = endIdx

            if !batchScratch.isEmpty {
                let t0 = CACurrentMediaTime()
                let res = bridge.strokeAppend(batchScratch)
                sample.rustAppendUs += (CACurrentMediaTime() - t0) * 1_000_000.0
                if res.committed_changed != 0 {
                    canvasView.handleCommittedDirtyRect(res.dirty_rect, deferIfStrokeActive: true)
                }
            }

            // 3. Deliver due delayed estimation updates (batched into 1 FFI call -> ZERO mid-stroke tile invalidations!)
            estScratch.removeAll(keepingCapacity: true)
            var writeIdx = 0
            for readIdx in 0..<pendingEstimations.count {
                let item = pendingEstimations[readIdx]
                if item.deliverFrame <= frameId {
                    estScratch.append(item.sample)
                } else {
                    pendingEstimations[writeIdx] = item
                    writeIdx += 1
                }
            }
            if writeIdx < pendingEstimations.count {
                pendingEstimations.removeLast(pendingEstimations.count - writeIdx)
            }
            if !estScratch.isEmpty {
                let t0 = CACurrentMediaTime()
                let estRes = bridge.updateEstimatedSamples(estScratch)
                sample.rustEstPatchUs = (CACurrentMediaTime() - t0) * 1_000_000.0
                if estRes.committed_changed != 0 && !estRes.dirty_rect.isEmpty {
                    canvasView.handleCommittedDirtyRect(estRes.dirty_rect, deferIfStrokeActive: true)
                }
            }

            // 4. Inject 2 ephemeral predicted touches ahead of nib (or commit on pen lift)
            if currentSampleIdx < strokeSpec.sampleCount {
                predScratch.removeAll(keepingCapacity: true)
                for p in 0..<2 {
                    predScratch.append(evalStrokePoint(
                        strokeSpec,
                        index: currentSampleIdx + p,
                        timestamp: touchNow + Double(p + 1) * (1.0 / 240.0),
                        isPredicted: true
                    ))
                }
                let t0 = CACurrentMediaTime()
                _ = bridge.strokeSetPredicted(predScratch)
                sample.rustPredUs = (CACurrentMediaTime() - t0) * 1_000_000.0
            } else {
                // Pen lift commit
                sample.isMidStroke = false
                let t0 = CACurrentMediaTime()
                let endRes = bridge.strokeEnd()
                canvasView.setStrokeActive(false)
                if endRes.committed_changed != 0 {
                    canvasView.commitStrokeDirtyRect(
                        endRes.dirty_rect,
                        canFastStamp: endRes.erased_by_scribble == 0 && !bridge.lastCommittedStrokeIsHighlighter()
                    )
                }
                sample.strokeEndSaveUs = (CACurrentMediaTime() - t0) * 1_000_000.0

                strokeActive = false
                currentSampleIdx = 0
                currentStrokeIdx += 1

                if currentStrokeIdx >= activeStrokePlan.count {
                    // End of iteration: persist once cleanly like debounced idle save
                    let saveT0 = CACurrentMediaTime()
                    _ = bridge.saveActivePage()
                    sample.strokeEndSaveUs += (CACurrentMediaTime() - saveT0) * 1_000_000.0

                    currentIteration += 1
                    currentStrokeIdx = 0
                    if currentIteration >= totalIterations {
                        samplesBuffer.append(sample)
                        phase = .finishing
                        Task { @MainActor [weak self] in
                            // Allow final in-flight GPU completion + presented handlers to settle
                            try? await Task.sleep(for: .milliseconds(160))
                            self?.finalizeBenchmark()
                        }
                        return frameId
                    } else {
                        samplesBuffer.append(sample)
                        phase = .interIterationReset
                        return frameId
                    }
                }
            }

            samplesBuffer.append(sample)
            return frameId
        }
    }

    private func recordRenderMetrics(frameId: Int, metrics: MetalInkRenderer.RenderMetrics) {
        guard frameId >= 0 && frameId < samplesBuffer.count else { return }
        samplesBuffer[frameId].tileRasterCpuUs = metrics.tileRasterCpuUs
        samplesBuffer[frameId].dirtyTileCount = metrics.dirtyTileCount
        samplesBuffer[frameId].nextDrawableWaitUs = metrics.nextDrawableWaitUs
        samplesBuffer[frameId].encodeSubmitUs = metrics.encodeSubmitUs
    }

    private func finalizeBenchmark() {
        let gpuSnapshot: (gpuMs: [Double], touchToPresentedMs: [Double], gpuByFrame: [Double]) =
            collector?.snapshot(count: samplesBuffer.count) ?? ([], [], [])

        let frameDts = samplesBuffer.dropFirst().map(\.displayLinkDtMs).filter { $0 > 0 && $0 < 200 }
        let dtStats = Self.percentiles(frameDts)
        let effectiveHz = dtStats.mean > 0 ? (1000.0 / dtStats.mean) : 0
        let screenMaxFps = max(UIScreen.main.maximumFramesPerSecond, 1)
        let screenDropThresholdMs = (1000.0 / Double(screenMaxFps)) * 1.15
        let dropped9_5 = frameDts.filter { $0 > 9.5 }.count
        let dropped13_0 = frameDts.filter { $0 > 13.0 }.count
        let droppedForScreenHz = frameDts.filter { $0 > screenDropThresholdMs }.count

        let dirtyTotal = samplesBuffer.reduce(0) { $0 + $1.dirtyTileCount }
        let dirtyMidStroke = samplesBuffer.filter(\.isMidStroke).reduce(0) { $0 + $1.dirtyTileCount }

        let appendStats = Self.percentiles(samplesBuffer.map(\.rustAppendUs).filter { $0 > 0 })
        let estStats = Self.percentiles(samplesBuffer.map(\.rustEstPatchUs).filter { $0 > 0 })
        let predStats = Self.percentiles(samplesBuffer.map(\.rustPredUs).filter { $0 > 0 })
        let tileCpuStats = Self.percentiles(samplesBuffer.map(\.tileRasterCpuUs))
        let drawableStats = Self.percentiles(samplesBuffer.map(\.nextDrawableWaitUs))
        let encodeStats = Self.percentiles(samplesBuffer.map(\.encodeSubmitUs))
        let saveStats = Self.percentiles(samplesBuffer.map(\.strokeEndSaveUs).filter { $0 > 0 })
        let gpuStats = Self.percentiles(gpuSnapshot.gpuMs)
        let latencyStats = Self.percentiles(gpuSnapshot.touchToPresentedMs)

        let thermal = Self.thermalStateName(ProcessInfo.processInfo.thermalState)

        var iterSummaries: [BenchmarkIterationSummary] = []
        for iter in 1...totalIterations {
            let slice = samplesBuffer.filter { $0.iteration == iter }
            let iterDts = slice.dropFirst().map(\.displayLinkDtMs).filter { $0 > 0 && $0 < 200 }
            let iterDtStats = Self.percentiles(iterDts)
            let iterHz = iterDtStats.mean > 0 ? (1000.0 / iterDtStats.mean) : 0
            let iterGpu = slice.compactMap { s -> Double? in
                guard s.frameId < gpuSnapshot.gpuByFrame.count else { return nil }
                let v = gpuSnapshot.gpuByFrame[s.frameId]
                return v >= 0 ? v : nil
            }
            iterSummaries.append(BenchmarkIterationSummary(
                iteration: iter,
                frameCount: slice.count,
                effectiveHz: iterHz,
                frameDtMs: iterDtStats,
                droppedOver9_5Ms: iterDts.filter { $0 > 9.5 }.count,
                droppedOver13_0Ms: iterDts.filter { $0 > 13.0 }.count,
                droppedForScreenHz: iterDts.filter { $0 > screenDropThresholdMs }.count,
                dirtyTilesTotal: slice.reduce(0) { $0 + $1.dirtyTileCount },
                dirtyTilesMidStroke: slice.filter(\.isMidStroke).reduce(0) { $0 + $1.dirtyTileCount },
                rustAppendUs: Self.percentiles(slice.map(\.rustAppendUs).filter { $0 > 0 }),
                rustEstPatchUs: Self.percentiles(slice.map(\.rustEstPatchUs).filter { $0 > 0 }),
                nextDrawableWaitUs: Self.percentiles(slice.map(\.nextDrawableWaitUs)),
                gpuMs: Self.percentiles(iterGpu),
                thermalState: thermal
            ))
        }

        let formatter = ISO8601DateFormatter()
        let report = InkBenchmarkReport(
            timestampISO: formatter.string(from: Date()),
            deviceModel: Self.hardwareModelIdentifier(),
            systemVersion: UIDevice.current.systemVersion,
            screenMaxFps: screenMaxFps,
            seededStrokeCount: Self.seededStrokeCount,
            iterationsCompleted: iterSummaries.count,
            totalFrames: samplesBuffer.count,
            effectiveHz: effectiveHz,
            frameDtMs: dtStats,
            droppedOver9_5Ms: dropped9_5,
            droppedOver13_0Ms: dropped13_0,
            droppedForScreenHz: droppedForScreenHz,
            rustAppendUs: appendStats,
            rustEstPatchUs: estStats,
            rustPredUs: predStats,
            tileRasterCpuUs: tileCpuStats,
            dirtyTilesTotal: dirtyTotal,
            dirtyTilesMidStroke: dirtyMidStroke,
            nextDrawableWaitUs: drawableStats,
            encodeSubmitUs: encodeStats,
            strokeEndSaveUs: saveStats,
            gpuMs: gpuStats,
            touchToPresentedMs: latencyStats,
            physFootprintMB: Self.residentPhysFootprintMB(),
            thermalState: thermal,
            iterations: iterSummaries
        )

        emitReport(report)
        let callback = onComplete
        cleanupHarness()
        callback?(report)
    }

    private func emitReport(_ report: InkBenchmarkReport) {
        let compact = report.encodedJSON(pretty: false)
        print("NOTATOR_BENCH_JSON: \(compact)")
        NSLog("NOTATOR_BENCH_JSON: %@", compact)
        Self.logger.notice("NOTATOR_BENCH_JSON: \(compact, privacy: .public)")

        let pretty = report.encodedJSON(pretty: true)
        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let dest = docs.appendingPathComponent("notator-bench-latest.json")
            try? pretty.write(to: dest, atomically: true, encoding: .utf8)
        }
        #if targetEnvironment(simulator)
        try? pretty.write(
            to: URL(fileURLWithPath: "/tmp/notator-bench-latest.json"),
            atomically: true,
            encoding: .utf8
        )
        #endif
    }

    private func cleanupHarness() {
        isRunning = false
        phase = .idle

        canvasView?.setStrokeActive(false)
        canvasView?.setBenchmarkActive(false)
        canvasView?.benchmarkFrameTick = nil
        canvasView?.benchmarkRenderMetricsSink = nil
        store?.renderer?.onFrameGPUCompleted = nil
        store?.renderer?.onFramePresented = nil
        collector = nil
        samplesBuffer.removeAll(keepingCapacity: false)
        pendingEstimations.removeAll(keepingCapacity: false)
        activeStrokePlan.removeAll(keepingCapacity: false)
        batchScratch.removeAll(keepingCapacity: false)
        estScratch.removeAll(keepingCapacity: false)
        predScratch.removeAll(keepingCapacity: false)

        if let benchPageId = benchmarkPageId {
            PageThumbnailCache.shared.invalidate(pageId: benchPageId)
        }

        if let store {
            if let prevSettings = previousToolSettings {
                store.toolSettings = prevSettings
            }
            if let benchId = benchmarkNotebookId {
                store.deleteNotebook(id: benchId)
            }
            if let prevId = previousNotebookId {
                store.openNotebook(id: prevId)
                if previousPageIndex > 0 {
                    store.selectPage(at: previousPageIndex)
                }
            }
            store.renderer?.trimIdleMemory()
        }
        benchmarkNotebookId = nil
        benchmarkPageId = nil
        previousNotebookId = nil
        previousToolSettings = nil
    }

    // MARK: - Synthetic 240Hz Stroke Kinematics & Stats Helpers

    private func evalStrokePoint(
        _ spec: ScheduledStroke,
        index: Int,
        timestamp: CFTimeInterval,
        estId: UInt64 = 0,
        isPredicted: Bool = false
    ) -> NotatorInputSample {
        let t = Float(index) / Float(max(spec.sampleCount - 1, 1))
        let sweep = t * 2.0 * Float.pi * spec.frequency + spec.phase
        let x = min(max(spec.startX + t * spec.amplitudeX + cos(sweep * 0.5) * 18.0, 24.0), 588.0)
        let y = min(max(spec.startY + sin(sweep) * spec.amplitudeY + t * 140.0, 32.0), 760.0)
        let force = 0.25 + 0.55 * (0.5 + 0.5 * sin(sweep * 0.7))
        return makeSyntheticSample(
            x: x,
            y: y,
            t: timestamp,
            force: force,
            estId: estId,
            isPredicted: isPredicted
        )
    }

    private func makeSyntheticSample(
        x: Float,
        y: Float,
        t: Double,
        force: Float,
        estId: UInt64,
        isPredicted: Bool
    ) -> NotatorInputSample {
        NotatorInputSample(
            x: x,
            y: y,
            timestamp: t,
            force: force,
            altitude: 1.05,
            azimuth_x: 0.7071,
            azimuth_y: 0.7071,
            roll_angle: 0.2,
            estimation_id: estId,
            is_predicted: isPredicted ? 1 : 0,
            _pad: (0, 0, 0, 0, 0, 0, 0)
        )
    }

    private static func percentiles(_ values: [Double]) -> BenchmarkPercentiles {
        guard !values.isEmpty else {
            return BenchmarkPercentiles(p50: 0, p95: 0, p99: 0, max: 0, mean: 0, count: 0)
        }
        let sorted = values.sorted()
        func at(_ q: Double) -> Double {
            let idx = min(max(Int(round(q * Double(sorted.count - 1))), 0), sorted.count - 1)
            return sorted[idx]
        }
        let sum = sorted.reduce(0, +)
        return BenchmarkPercentiles(
            p50: at(0.50),
            p95: at(0.95),
            p99: at(0.99),
            max: sorted.last ?? 0,
            mean: sum / Double(sorted.count),
            count: sorted.count
        )
    }

    private static func residentPhysFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }

    private static func thermalStateName(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }

    private static func hardwareModelIdentifier() -> String {
        var sysinfo = utsname()
        uname(&sysinfo)
        return withUnsafePointer(to: &sysinfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(_SYS_NAMELEN)) {
                String(cString: $0)
            }
        }
    }
}

// MARK: - Claude-Styled On-Device Benchmark Results Sheet

struct BenchmarkResultsSheet: View {
    let report: InkBenchmarkReport
    var onRerun: () -> Void
    var onDismiss: () -> Void

    @State private var copiedJSON: Bool = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // Headline 120Hz Hero Card
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(String(format: "%.1f Hz", report.effectiveHz))
                                .font(.system(.largeTitle, design: .serif).weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(NotatorTokens.inkPrimary)
                            Spacer()
                            Text("\(report.screenMaxFps)Hz display · \(report.thermalState)")
                                .font(NotatorTokens.Typography.metadata)
                                .foregroundStyle(NotatorTokens.inkSecondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(NotatorTokens.surfaceControl))
                        }

                        HStack(spacing: 10) {
                            metricBadge(
                                title: "Frame p50 / p95 / p99",
                                value: String(
                                    format: "%.2f / %.2f / %.2f ms",
                                    report.frameDtMs.p50,
                                    report.frameDtMs.p95,
                                    report.frameDtMs.p99
                                )
                            )
                            metricBadge(
                                title: "Mid-Stroke Dirty Tiles",
                                value: "\(report.dirtyTilesMidStroke)",
                                accent: report.dirtyTilesMidStroke == 0 ? NotatorTokens.semanticSuccess : NotatorTokens.semanticDestructive
                            )
                        }
                    }
                    .padding(18)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(NotatorTokens.surfacePopover)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(NotatorTokens.borderHairline, lineWidth: 1)
                    )

                    // Pipeline Breakdown Card
                    VStack(alignment: .leading, spacing: 10) {
                        Text("120Hz Pipeline Breakdown")
                            .font(NotatorTokens.Typography.popoverHeader)
                            .foregroundStyle(NotatorTokens.inkPrimary)

                        Divider().overlay(NotatorTokens.borderSubtle)

                        let screenBudgetMs = (1000.0 / Double(max(report.screenMaxFps, 1))) * 1.15
                        statRow(
                            String(format: "Dropped (%dHz, > %.1f ms)", report.screenMaxFps, screenBudgetMs),
                            "\(report.droppedForScreenHz) / \(report.totalFrames)"
                        )
                        statRow("Dropped > 9.5 ms", "\(report.droppedOver9_5Ms) / \(report.totalFrames)")
                        statRow("Dropped > 13.0 ms", "\(report.droppedOver13_0Ms) / \(report.totalFrames)")
                        statRow("Rust stroke_append", formatUs(report.rustAppendUs))
                        statRow("Rust est_patch (batched)", formatUs(report.rustEstPatchUs))
                        statRow("Rust predicted tail", formatUs(report.rustPredUs))
                        statRow("Tile raster CPU", formatUs(report.tileRasterCpuUs))
                        statRow("Total dirty tiles", "\(report.dirtyTilesTotal) (mid-stroke: \(report.dirtyTilesMidStroke))")
                        statRow("nextDrawable() wait", formatUs(report.nextDrawableWaitUs))
                        statRow("Metal encode + submit", formatUs(report.encodeSubmitUs))
                        statRow("GPU execution", formatMs(report.gpuMs))
                        #if targetEnvironment(simulator)
                        statRow(
                            "Touch -> Presented",
                            report.touchToPresentedMs.count > 0 ? formatMs(report.touchToPresentedMs) : "N/A (sim)"
                        )
                        #else
                        statRow("Touch -> Presented", formatMs(report.touchToPresentedMs))
                        #endif
                        statRow("Pen-lift commit", formatUs(report.strokeEndSaveUs))
                        statRow("Resident phys_footprint", String(format: "%.1f MB", report.physFootprintMB))
                    }
                    .padding(18)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(NotatorTokens.surfacePopover)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(NotatorTokens.borderHairline, lineWidth: 1)
                    )

                    // Actions
                    HStack(spacing: 12) {
                        Button {
                            UIPasteboard.general.string = report.encodedJSON(pretty: true)
                            copiedJSON = true
                            Task {
                                try? await Task.sleep(for: .seconds(2))
                                copiedJSON = false
                            }
                        } label: {
                            Label(copiedJSON ? "Copied JSON" : "Copy JSON", systemImage: copiedJSON ? "checkmark" : "doc.on.doc")
                                .font(NotatorTokens.Typography.menuRow)
                                .foregroundStyle(Color.white)
                                .frame(maxWidth: .infinity)
                                .frame(height: 48)
                                .background(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .fill(copiedJSON ? NotatorTokens.semanticSuccess : NotatorTokens.accentPrimary)
                                )
                        }
                        .buttonStyle(NotatorPressButtonStyle())

                        Button(action: onRerun) {
                            Label("Run Again", systemImage: "arrow.clockwise")
                                .font(NotatorTokens.Typography.menuRow)
                                .foregroundStyle(NotatorTokens.inkPrimary)
                                .frame(maxWidth: .infinity)
                                .frame(height: 48)
                                .background(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .fill(NotatorTokens.surfaceControl)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(NotatorTokens.borderHairline, lineWidth: 1)
                                )
                        }
                        .buttonStyle(NotatorPressButtonStyle())
                    }
                }
                .padding(20)
            }
            .background(NotatorTokens.surfaceDesk.ignoresSafeArea())
            .navigationTitle("120Hz Ink Benchmark")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done", action: onDismiss)
                        .font(NotatorTokens.Typography.menuRow)
                        .foregroundStyle(NotatorTokens.accentText)
                }
            }
        }
    }

    private func metricBadge(title: String, value: String, accent: Color? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(NotatorTokens.Typography.sectionLabel)
                .foregroundStyle(NotatorTokens.inkSecondary)
            Text(value)
                .font(NotatorTokens.Typography.numericReadout)
                .foregroundStyle(accent ?? NotatorTokens.inkPrimary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(NotatorTokens.surfaceControl)
        )
    }

    private func statRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(NotatorTokens.Typography.menuRow)
                .foregroundStyle(NotatorTokens.inkSecondary)
            Spacer()
            Text(value)
                .font(NotatorTokens.Typography.numericReadout)
                .foregroundStyle(NotatorTokens.inkPrimary)
        }
        .frame(minHeight: 30)
    }

    private func formatUs(_ p: BenchmarkPercentiles) -> String {
        guard p.count > 0 else { return "—" }
        return String(format: "%.0f / %.0f / %.0f µs", p.p50, p.p95, p.p99)
    }

    private func formatMs(_ p: BenchmarkPercentiles) -> String {
        guard p.count > 0 else { return "—" }
        return String(format: "%.2f / %.2f / %.2f ms", p.p50, p.p95, p.p99)
    }
}
