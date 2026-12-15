import simd
import CNotatorCore
import Darwin
import Foundation
import Metal
import QuartzCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import os

// MARK: - Input Loop Mode & Latency Support Models (JSON-Serializable)

public enum CanvasInputLoopMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case metalDisplayLink = "metal_display_link"
    case uiUpdateLinkLowLatency = "ui_update_link_low_latency"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .metalDisplayLink: "CAMetalDisplayLink"
        case .uiUpdateLinkLowLatency: "UIUpdateLink"
        }
    }

    public var shortName: String {
        switch self {
        case .metalDisplayLink: "Metal"
        case .uiUpdateLinkLowLatency: "UIUpdateLink"
        }
    }

    public static var isUIUpdateLinkSupportedByOS: Bool {
        if #available(iOS 18.0, *) {
            return true
        }
        return false
    }

    public static var isPhysicalHardware: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        return true
        #endif
    }

    static func startupMode(
        override: Self?, saved: String?, isPad: Bool, supportsUIUpdateLink: Bool
    ) -> Self {
        guard supportsUIUpdateLink else { return .metalDisplayLink }
        return override ?? saved.flatMap(Self.init(rawValue:)) ?? (isPad ? .uiUpdateLinkLowLatency : .metalDisplayLink)
    }

    public static var launchOverride: CanvasInputLoopMode? {
        for arg in ProcessInfo.processInfo.arguments {
            if arg == "--input-mode=uiupdatelink" {
                return .uiUpdateLinkLowLatency
            }
            // Existing A/B scripts use "default" to force the original Metal loop.
            if arg == "--input-mode=default" || arg == "--input-mode=metal" {
                return .metalDisplayLink
            }
        }
        return nil
    }
}

public enum LatencyMeasurementSupport: String, Codable, Sendable {
    case physicalHardware = "physical_hardware"
    case simulatorUnsupported = "simulator_unsupported"
    case presentationCallbackUnavailable = "presentation_callback_unavailable"

    public var isSupported: Bool {
        self == .physicalHardware
    }

    public var shortLabel: String {
        switch self {
        case .physicalHardware: "Physical iPad"
        case .simulatorUnsupported: "Simulator (Unsupported)"
        case .presentationCallbackUnavailable: "Presentation Time Unavailable"
        }
    }
}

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
    public let longStallsOver200Ms: Int
    public let dirtyTilesTotal: Int
    public let dirtyTilesMidStroke: Int
    public let rustAppendUs: BenchmarkPercentiles
    public let rustEstPatchUs: BenchmarkPercentiles
    public let nextDrawableWaitUs: BenchmarkPercentiles
    public let gpuMs: BenchmarkPercentiles
    public let thermalState: String
}

public struct BenchmarkWorkloadSummary: Codable, Sendable {
    public let workload: String
    public let samplesPerStroke: Int
    public let framesWithPDFBase: Int
    public let drawableWaitUs: BenchmarkPercentiles
    public let frames: Int
    public let presentedIntervalsMs: BenchmarkPercentiles
    public let frameStartToPresentedMs: BenchmarkPercentiles
    public let renderWallMs: BenchmarkPercentiles
    public let inFlightWaitMs: BenchmarkPercentiles
    public let gpuMs: BenchmarkPercentiles
    public let vertexUploadBytes: BenchmarkPercentiles
    public let restoredInkUploadBytes: BenchmarkPercentiles
    public let restoreInkMs: BenchmarkPercentiles
    public let renderP95MsByIteration: [Double]
    public let dirtyTiles: Int
}

public struct InkBenchmarkReport: Codable, Sendable, Identifiable {
    public var id: String { timestampISO }
    public let timestampISO: String
    public let deviceModel: String
    public let systemVersion: String
    public let screenMaxFps: Int
    public let inputLoopMode: CanvasInputLoopMode
    public let activeFrameLoopLabel: String
    public let presentationSupport: LatencyMeasurementSupport
    public let seededStrokeCount: Int
    public let iterationsCompleted: Int
    public let totalFrames: Int
    public let effectiveHz: Double
    public let frameDtMs: BenchmarkPercentiles
    public let droppedOver9_5Ms: Int
    public let droppedOver13_0Ms: Int
    public let droppedForScreenHz: Int
    public let longStallsOver200Ms: Int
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
    /// Synthetic frame-start (`CACurrentMediaTime()` in frame tick) to `drawable.presentedTime`.
    /// Distinct from physical `UITouch.timestamp` latency (measured by `PencilLatencyReport`).
    public let frameStartToPresentedMs: BenchmarkPercentiles
    public let presentationStallsOver200Ms: Int
    public let skippedPresentations: Int
    public let missingPresentations: Int
    public let failedSubmissions: Int
    public let invalidPresentationTimestamps: Int
    public let physFootprintMB: Double
    public let thermalState: String
    public let iterations: [BenchmarkIterationSummary]
    public let workloadVersion: Int
    public let usesPDF: Bool
    public let animatedZoomFrames: Int
    public let reduceMotionEnabled: Bool
    public let unresolvedGPUFrames: Int
    public let gpuExecutionFailures: Int
    public let uiUpdateDrawableMisses: Int
    public let framesWithPDFBase: Int
    public let workloads: [BenchmarkWorkloadSummary]
    public let validationFailures: Int
    public let penLiftUs: BenchmarkPercentiles
    public let blockingSaveUs: BenchmarkPercentiles
    public let handwriting: HandwritingSummary?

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
    var restoredInkUploadBytes = 0
    var restoreInkMs: Double = 0
    var cameraAnimating = false
    var drewPDFBase = false
    var workload: ToolKind? // nil is the camera workload
    var samplesPerStroke = 0
    var leftHand: Bool?
    var renderWallMs: Double?
    var inFlightWaitMs: Double?
    var vertexUploadBytes: Int?
    var thermalStateAtIterationEnd: String?
    var blockingSaveUs: Double?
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

private struct AsyncPresentationSnapshot {
    let gpuMs: [Double]
    let frameStartToPresentedMs: [Double]
    let gpuByFrame: [Double]
    let presentedByFrame: [Double]
    let frameStarts: [Double]
    let presentationSupport: LatencyMeasurementSupport
    let presentationStallsOver200Ms: Int
    let skippedPresentations: Int
    let missingPresentations: Int
    let failedSubmissions: Int
    let invalidTimestamps: Int
}

private final class AsyncGPUCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var resolvedPresentations = 0
    private var resolvedGPUFrames = 0
    private var gpuDurationByFrame: [Double]
    /// Sentinel values: `-2.0` = handler never fired, `-1.0` = render aborted before commit,
    /// `0.0` = Metal skipped / simulator unsupported, `> 0` = hardware `drawable.presentedTime`.
    private var presentedByFrame: [CFTimeInterval]
    private var frameStartByFrame: [CFTimeInterval]

    init(capacity: Int) {
        gpuDurationByFrame = Array(repeating: -1.0, count: capacity)
        presentedByFrame = Array(repeating: -2.0, count: capacity)
        frameStartByFrame = Array(repeating: -1.0, count: capacity)
    }

    func recordFrameStartTimestamp(_ ts: CFTimeInterval, frameId: Int) {
        lock.lock()
        if frameId >= 0 && frameId < frameStartByFrame.count {
            frameStartByFrame[frameId] = ts
        }
        lock.unlock()
    }

    func recordGPUDuration(_ ms: Double, frameId: Int) {
        lock.lock()
        if frameId >= 0 && frameId < gpuDurationByFrame.count {
            if gpuDurationByFrame[frameId] == -1 { resolvedGPUFrames += 1 }
            gpuDurationByFrame[frameId] = ms
        }
        lock.unlock()
    }

    func recordPresentedTime(_ ts: CFTimeInterval, frameId: Int) {
        lock.lock()
        if frameId >= 0 && frameId < presentedByFrame.count {
            if presentedByFrame[frameId] == -2 { resolvedPresentations += 1 }
            presentedByFrame[frameId] = ts
        }
        lock.unlock()
    }

    func hasResolvedCallbacks(count: Int) -> Bool {
        lock.withLock { resolvedPresentations >= count && resolvedGPUFrames >= count }
    }

    func snapshot(count: Int) -> AsyncPresentationSnapshot {
        lock.lock()
        defer { lock.unlock() }
        let n = min(count, gpuDurationByFrame.count)
        var gpu: [Double] = []
        var latency: [Double] = []
        var presentationStalls = 0
        var skipped = 0
        var missing = 0
        var failed = 0
        var invalid = 0
        gpu.reserveCapacity(n)
        latency.reserveCapacity(n)

        for i in 0..<n {
            let g = gpuDurationByFrame[i]
            if g >= 0 {
                gpu.append(g)
            }
            #if !targetEnvironment(simulator)
            let p = presentedByFrame[i]
            let t = frameStartByFrame[i]
            if p < -1.5 {
                missing += 1
            } else if p < 0 {
                failed += 1
            } else if p == 0 {
                skipped += 1
            } else if t > 0 && p >= t {
                // Retain ALL valid intervals including >= 200ms and >= 500ms stalls.
                let ms = (p - t) * 1000.0
                latency.append(ms)
                if ms >= 200.0 {
                    presentationStalls += 1
                }
            } else {
                invalid += 1
            }
            #endif
        }

        let support: LatencyMeasurementSupport
        #if targetEnvironment(simulator)
        support = .simulatorUnsupported
        #else
        if n > 0 && latency.isEmpty && skipped == 0 && failed == 0 && missing == n {
            support = .presentationCallbackUnavailable
        } else {
            support = .physicalHardware
        }
        #endif

        return AsyncPresentationSnapshot(
            gpuMs: gpu,
            frameStartToPresentedMs: latency,
            gpuByFrame: Array(gpuDurationByFrame.prefix(n)),
            presentedByFrame: Array(presentedByFrame.prefix(n)),
            frameStarts: Array(frameStartByFrame.prefix(n)),
            presentationSupport: support,
            presentationStallsOver200Ms: presentationStalls,
            skippedPresentations: skipped,
            missingPresentations: missing,
            failedSubmissions: failed,
            invalidTimestamps: invalid
        )
    }
}

// MARK: - Deterministic SplitMix64 PRNG

struct SplitMix64 {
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
        var tool: ToolKind = .pen
        let sampleCount: Int
        let startX: Float
        let startY: Float
        let amplitudeX: Float
        let amplitudeY: Float
        let frequency: Float
        let phase: Float
    }

    private static let strokeLengths = [50, 200, 600, 1500]
    private static let tools: [ToolKind] = [.pen, .pencil, .highlighter]
    private static let samplesPerFrame = 2
    private static let maxZoomFrames = 120
    private static let warmupFrames = 12
    private static let seededStrokeCount = 200

    private weak var store: NotatorStore?
    private weak var canvasView: MetalInkCanvasUIView?
    private var isRunning: Bool = false
    private var totalIterations: Int = 5

    // Restore state after temporary benchmark notebook finishes
    private var previousNotebookId: String?
    private var previousPageIndex: Int = 0
    private var previousWritingStripVisible = false
    private(set) var benchmarkNotebookId: String?
    private var benchmarkPageId: String?
    private var benchmarkPDFAssetId: String?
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
    private var pdfBaseReady = false
    private var pdfWarmupStart: CFTimeInterval?
    private var zoomFrame = 0
    private var zoomingOut = false
    private var validationFailures = 0
    private var replay: HandwritingReplay?
    private var handwriting: HandwritingSummary?
    private var replayStart: CFTimeInterval = 0
    private var prediction = PencilPrediction()
    private var baselineCount: Int { replay == nil ? Self.seededStrokeCount : 0 }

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
        case zoom
        case interIterationReset
        case finishing
    }

    static var isLaunchBenchmarkRequested: Bool {
        launchReplayRequested || ProcessInfo.processInfo.arguments.contains("--perf-bench")
    }

    static var launchReplayRequested: Bool {
        ProcessInfo.processInfo.arguments.contains("--replay-handwriting")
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
        usePDF: Bool,
        replayHandwriting: Bool = false,
        onProgress: @escaping (_ iteration: Int, _ totalIterations: Int, _ status: String) -> Void,
        onComplete: @escaping (InkBenchmarkReport) -> Void
    ) {
        guard !isRunning else { return }
        self.store = store
        self.canvasView = canvasView
        self.totalIterations = replayHandwriting ? 1 : min(20, max(1, iterations))
        replay = replayHandwriting ? HandwritingReplay() : nil
        validationFailures = 0
        pdfBaseReady = false
        pdfWarmupStart = nil
        self.onProgress = onProgress
        self.onComplete = onComplete
        self.isRunning = true

        // Preserve user workspace cleanly
        previousNotebookId = store.activeNotebook?.id
        previousPageIndex = store.activePageIndex
        previousToolSettings = store.toolSettings
        previousWritingStripVisible = store.isWritingStripVisible
        store.setWritingStripVisible(false)

        store.flushPendingPageSave()
        store.activePopover = .none
        store.isSqueezePaletteVisible = false

        // Create isolated benchmark notebook so real user notes remain untouched
        guard let benchId = store.createNotebook(
            title: replayHandwriting ? "Handwriting Replay" : "120Hz Benchmark",
            surface: .warmAlabaster,
            template: .dotted
        ) else {
            failSetup()
            return
        }
        benchmarkNotebookId = benchId
        guard store.activeNotebook?.id == benchId, let page = store.activePage,
              page.notebookId == benchId, store.bridge.openPage(id: page.id) else {
            failSetup()
            return
        }
        benchmarkPageId = page.id
        if usePDF && !replayHandwriting {
            do {
                let asset = try Self.makeBenchmarkPDF()
                benchmarkPDFAssetId = asset
                guard store.bridge.setPagePDFBackground(pageId: page.id, pdfAssetId: asset, pdfPageIndex: 0) else {
                    failSetup()
                    return
                }
                store.openNotebook(id: benchId)
                guard store.activePage?.pdfAssetId == asset, store.bridge.openPage(id: page.id) else {
                    failSetup()
                    return
                }
            } catch {
                failSetup()
                return
            }
        }
        if let replay {
            var settings = store.toolSettings
            if settings.activeTool != .pencil { settings.activeTool = .pen }
            settings.scribbleToEraseEnabled = false
            store.toolSettings = settings
            handwriting = HandwritingSummary(
                seed: replay.seed, tool: settings.activeTool.rawValue, strokes: replay.strokes.count,
                samples: replay.strokes.reduce(0) { $0 + $1.samples.count }
            )
        } else {
            store.toolSettings = ToolSettings()
            store.syncBrush()
            onProgress(0, totalIterations, "Seeding 200 dense strokes…")
            guard seedDensePage(bridge: store.bridge),
                  store.bridge.openPage(id: page.id),
                  Int(store.bridge.pageStrokeCount()) == Self.seededStrokeCount else {
                failSetup()
                return
            }
        }
        store.syncBrush()
        canvasView.invalidateAllTiles()

        // Pre-allocate zero-alloc buffers for the full run
        let estFramesPerIter = Self.strokeLengths.reduce(0) { $0 + ($1 / Self.samplesPerFrame) + 6 }
        let maxCapacity = replay?.duration ?? ((estFramesPerIter * Self.tools.count + 2 * Self.maxZoomFrames) * self.totalIterations)
        samplesBuffer.removeAll(keepingCapacity: true)
        samplesBuffer.reserveCapacity(maxCapacity)
        pendingEstimations.removeAll(keepingCapacity: true)
        pendingEstimations.reserveCapacity(64)
        batchScratch.removeAll(keepingCapacity: true)
        batchScratch.reserveCapacity(16)
        estScratch.removeAll(keepingCapacity: true)
        estScratch.reserveCapacity(64)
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

        if replay == nil { buildIterationPlan(iteration: 0) }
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

    private func failSetup() {
        store?.cancelBenchmark()
        store?.showWhisper("Couldn’t prepare the benchmark page")
    }

    private static func makeBenchmarkPDF() throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("notator-\(UUID()).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792))
        try renderer.writePDF(to: url) { context in
            context.beginPage()
            let cg = context.cgContext
            cg.setLineWidth(0.6)
            for line in 0..<42 {
                let y = 45 + CGFloat(line) * 16
                cg.move(to: CGPoint(x: 32, y: y))
                cg.addLine(to: CGPoint(x: 580, y: y))
                cg.strokePath()
                ("Field observation \(line + 1)" as NSString).draw(at: CGPoint(x: 42, y: y - 13),
                    withAttributes: [.font: UIFont.systemFont(ofSize: 10)])
            }
        }
        return try PDFDocumentStore.shared.importPDF(from: url).assetId
    }

    // MARK: - Seed 200 Dense Strokes (180 FountainPen + 20 Highlighter, ~12k pts)

    private func seedDensePage(bridge: NotatorBridge) -> Bool {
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
        return bridge.saveActivePage()
    }

    private func buildIterationPlan(iteration: Int) {
        var rng = SplitMix64(seed: 0xBEEF_0000_0000_0001 ^ UInt64(iteration &* 7919))
        let paths = Self.strokeLengths.enumerated().map { idx, count in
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
        activeStrokePlan = Self.tools.indices.flatMap { index in
            let tool = Self.tools[(index + iteration) % Self.tools.count]
            return paths.map { path in
                var stroke = path
                stroke.tool = tool
                return stroke
            }
        }
    }

    // MARK: - Live 120Hz CAMetalDisplayLink / CADisplayLink Frame Step

    private func stepFrame(frameTimestamp: CFTimeInterval, now: CFTimeInterval) -> Int? {
        guard let store, let canvasView else { return nil }
        guard store.activeNotebook?.id == benchmarkNotebookId, store.activePage?.id == benchmarkPageId else {
            store.cancelBenchmark()
            return nil
        }
        let bridge = store.bridge

        switch phase {
        case .idle, .finishing:
            return nil

        case .warmup:
            warmupRemaining -= 1
            if warmupRemaining <= 0 {
                if benchmarkPDFAssetId != nil && !pdfBaseReady {
                    let start = pdfWarmupStart ?? now
                    pdfWarmupStart = start
                    if now - start > 5 { failSetup() }
                    return nil
                }
                pdfWarmupStart = nil
                canvasView.fitPageToViewport(animated: false)
                if replay != nil {
                    // A notebook switch can rebind the previous canvas brush during warmup.
                    store.syncBrush()
                    phase = .running
                    replayStart = frameTimestamp
                    prevLinkTimestamp = frameTimestamp
                    onProgress?(1, 1, "Right hand")
                    return nil
                }
                zoomingOut = false
                zoomFrame = 0
                phase = .zoom
                prevLinkTimestamp = frameTimestamp
                onProgress?(
                    currentIteration + 1,
                    totalIterations,
                    "Iteration \(currentIteration + 1) / \(totalIterations) · Zoom and ink"
                )
            }
            return nil

        case .zoom:
            let frameId = frameCounter
            frameCounter += 1
            collector?.recordFrameStartTimestamp(now, frameId: frameId)
            samplesBuffer.append(BenchmarkFrameSample(
                iteration: currentIteration + 1, frameId: frameId,
                displayLinkDtMs: (frameTimestamp - prevLinkTimestamp) * 1000
            ))
            prevLinkTimestamp = frameTimestamp
            if zoomFrame == 0 {
                if zoomingOut {
                    canvasView.fitPageToViewport(animated: true)
                } else {
                    canvasView.fitToWidth(animated: true, focusViewPoint: nil, persistPreference: false)
                }
            }
            samplesBuffer[frameId].cameraAnimating = canvasView.isCameraPhysicsActive
            zoomFrame += 1
            if !canvasView.isCameraPhysicsActive || zoomFrame == Self.maxZoomFrames {
                let target = zoomingOut ? canvasView.fitPageZoom : canvasView.fitWidthZoom
                if canvasView.isCameraPhysicsActive || abs(canvasView.camera.zoom - target) > 0.002 {
                    validationFailures += 1
                }
                if zoomingOut { phase = .running }
                zoomingOut = true
                zoomFrame = 0
            }
            return frameId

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
            guard bridge.saveActivePage(), let benchPageId = benchmarkPageId, bridge.openPage(id: benchPageId) else {
                failSetup()
                return nil
            }
            store.syncBrush()
            pendingEstimations.removeAll(keepingCapacity: true)
            if !resetDirty.isEmpty {
                canvasView.invalidateDirtyRect(resetDirty)
            }
            if Int(bridge.pageStrokeCount()) != Self.seededStrokeCount { validationFailures += 1 }
            buildIterationPlan(iteration: currentIteration)
            phase = .warmup
            warmupRemaining = 4
            return nil

        case .running:
            let dtMs = prevLinkTimestamp > 0 ? (frameTimestamp - prevLinkTimestamp) * 1000.0 : (1000.0 / 120.0)
            prevLinkTimestamp = frameTimestamp

            let trace = replay?.strokes[currentStrokeIdx]
            var due: Int?
            if let replay, let trace {
                let tick = Int(max(0, (frameTimestamp - replayStart) * 240 + 0.00001))
                handwriting?.checkContacts(in: replay, through: tick)
                guard tick >= trace.start + currentSampleIdx else { return nil }
                // Bound catch-up after a stall without dropping any contact points.
                due = min(tick - trace.start + 1, currentSampleIdx + 16)
                if !strokeActive, trace.leftHand, currentStrokeIdx > 0, !replay.strokes[currentStrokeIdx - 1].leftHand {
                    onProgress?(1, 1, "Left hand")
                }
            }

            let frameId = frameCounter
            frameCounter += 1
            let tool = trace == nil ? activeStrokePlan[currentStrokeIdx].tool : store.toolSettings.activeTool
            let count = trace?.samples.count ?? activeStrokePlan[currentStrokeIdx].sampleCount
            var sample = BenchmarkFrameSample(
                iteration: currentIteration + 1,
                frameId: frameId,
                workload: tool, samplesPerStroke: count, leftHand: trace?.leftHand,
                isMidStroke: true,
                displayLinkDtMs: dtMs
            )

            let syntheticFrameStart = now
            collector?.recordFrameStartTimestamp(syntheticFrameStart, frameId: frameId)

            // 1. Begin stroke if needed
            if !strokeActive {
                canvasView.setStrokeActive(true)
                if store.toolSettings.activeTool != tool {
                    store.toolSettings.activeTool = tool
                    store.syncBrush()
                }
                let firstPt = trace?.samples[0] ?? evalStrokePoint(
                    activeStrokePlan[currentStrokeIdx], index: 0,
                    timestamp: syntheticFrameStart - Double(Self.samplesPerFrame) / 240
                )
                if trace != nil { prediction.begin(firstPt) }
                let t0 = CACurrentMediaTime()
                let res = bridge.strokeBegin(firstPt, zoom: trace == nil ? 1 : canvasView.camera.zoom)
                sample.rustAppendUs += (CACurrentMediaTime() - t0) * 1_000_000.0
                if res.committed_changed != 0 {
                    canvasView.handleCommittedDirtyRect(res.dirty_rect, deferIfStrokeActive: true)
                }
                strokeActive = true
                currentSampleIdx = 1
            }

            // 2. Append 240Hz coalesced batch for this frame
            batchScratch.removeAll(keepingCapacity: true)
            let endIdx = min(due ?? (currentSampleIdx + Self.samplesPerFrame), count)
            for idx in currentSampleIdx..<endIdx {
                if let trace {
                    var provisional = trace.samples[idx]
                    let delay = 1 + Int(provisional.estimation_id % 3)
                    pendingEstimations.append((frameId + delay, provisional))
                    provisional.force = 0.75 * provisional.force + 0.25 * trace.samples[idx-1].force
                    provisional.altitude += 0.02
                    batchScratch.append(provisional)
                    continue
                }
                let estId = nextEstimationId
                nextEstimationId &+= 1
                let s = evalStrokePoint(
                    activeStrokePlan[currentStrokeIdx],
                    index: idx,
                    timestamp: syntheticFrameStart - Double(endIdx - 1 - idx) * (1.0 / 240.0),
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
                if item.deliverFrame <= frameId || (trace != nil && endIdx == count) {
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
                handwriting?.corrections += estScratch.count
                let estRes = bridge.updateEstimatedSamples(estScratch)
                sample.rustEstPatchUs = (CACurrentMediaTime() - t0) * 1_000_000.0
                if estRes.committed_changed != 0 && !estRes.dirty_rect.isEmpty {
                    canvasView.handleCommittedDirtyRect(estRes.dirty_rect, deferIfStrokeActive: true)
                }
            }

            // 4. Inject 2 ephemeral predicted touches ahead of nib (or commit on pen lift)
            if currentSampleIdx < count {
                predScratch.removeAll(keepingCapacity: true)
                if let trace {
                    if store.toolSettings.reduceLatency {
                        HandwritingReplay.predict(trace.samples, through: endIdx-1, into: &predScratch)
                        if let fallback = prediction.bridgeGap(
                            after: batchScratch, zoom: canvasView.camera.zoom, hasPrediction: !predScratch.isEmpty
                        ) {
                            predScratch.append(fallback)
                        }
                        handwriting?.predictions += predScratch.count
                    }
                } else {
                    for p in 0..<2 {
                        predScratch.append(evalStrokePoint(
                            activeStrokePlan[currentStrokeIdx], index: currentSampleIdx + p,
                            timestamp: syntheticFrameStart + Double(p + 1) * (1.0 / 240.0),
                            isPredicted: true
                        ))
                    }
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

                if endRes.committed_changed == 0 { validationFailures += 1 }
                strokeActive = false
                currentSampleIdx = 0
                currentStrokeIdx += 1

                let totalStrokes = replay?.strokes.count ?? activeStrokePlan.count
                if currentStrokeIdx >= totalStrokes {
                    // End of iteration: persist once cleanly like debounced idle save
                    let saveT0 = CACurrentMediaTime()
                    let saved = bridge.saveActivePage()
                    sample.blockingSaveUs = (CACurrentMediaTime() - saveT0) * 1_000_000.0
                    if !saved || Int(bridge.pageStrokeCount()) != baselineCount + totalStrokes {
                        validationFailures += 1
                    }

                    sample.thermalStateAtIterationEnd = Self.thermalStateName(ProcessInfo.processInfo.thermalState)
                    currentIteration += 1
                    currentStrokeIdx = 0
                    if currentIteration >= totalIterations {
                        samplesBuffer.append(sample)
                        phase = .finishing
                        let notebookId = benchmarkNotebookId
                        Task { @MainActor [weak self] in
                            guard let self, self.benchmarkNotebookId == notebookId else { return }
                            self.canvasView?.setBenchmarkActive(false)
                            let deadline = CACurrentMediaTime() + 1
                            repeat {
                                try? await Task.sleep(for: .milliseconds(16))
                                guard self.benchmarkNotebookId == notebookId else { return }
                            } while self.collector?.hasResolvedCallbacks(count: self.frameCounter) == false
                                && CACurrentMediaTime() < deadline
                            self.finalizeBenchmark()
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
        pdfBaseReady = metrics.drewPDFBase
        guard frameId >= 0 && frameId < samplesBuffer.count else { return }
        samplesBuffer[frameId].restoredInkUploadBytes = metrics.restoredInkUploadBytes
        samplesBuffer[frameId].restoreInkMs = metrics.restoreInkMs
        samplesBuffer[frameId].drewPDFBase = metrics.drewPDFBase
        samplesBuffer[frameId].renderWallMs = metrics.renderWallMs
        samplesBuffer[frameId].inFlightWaitMs = metrics.inFlightWaitMs
        samplesBuffer[frameId].vertexUploadBytes = metrics.vertexUploadBytes
        samplesBuffer[frameId].tileRasterCpuUs = metrics.tileRasterCpuUs
        samplesBuffer[frameId].dirtyTileCount = metrics.dirtyTileCount
        samplesBuffer[frameId].nextDrawableWaitUs = metrics.nextDrawableWaitUs
        samplesBuffer[frameId].encodeSubmitUs = metrics.encodeSubmitUs
    }

    private func finalizeBenchmark() {
        let gpuSnapshot = collector?.snapshot(count: samplesBuffer.count) ?? AsyncPresentationSnapshot(
            gpuMs: [],
            frameStartToPresentedMs: [],
            gpuByFrame: [], presentedByFrame: [], frameStarts: [],
            presentationSupport: CanvasInputLoopMode.isPhysicalHardware ? .presentationCallbackUnavailable : .simulatorUnsupported,
            presentationStallsOver200Ms: 0,
            skippedPresentations: 0,
            missingPresentations: samplesBuffer.count,
            failedSubmissions: 0,
            invalidTimestamps: 0
        )

        // Retain ALL positive frame intervals including >= 200ms stalls so long hitches are never hidden.
        let frameDts = samplesBuffer.map(\.displayLinkDtMs).filter { $0 > 0 }
        let dtStats = Self.percentiles(frameDts)
        let effectiveHz = dtStats.mean > 0 ? (1000.0 / dtStats.mean) : 0
        let screenMaxFps = max(UIScreen.main.maximumFramesPerSecond, 1)
        let screenDropThresholdMs = (1000.0 / Double(screenMaxFps)) * 1.15
        let dropped9_5 = frameDts.filter { $0 > 9.5 }.count
        let dropped13_0 = frameDts.filter { $0 > 13.0 }.count
        let droppedForScreenHz = frameDts.filter { $0 > screenDropThresholdMs }.count
        let longStallsOver200Ms = frameDts.filter { $0 >= 200.0 }.count

        let dirtyTotal = samplesBuffer.reduce(0) { $0 + $1.dirtyTileCount }
        let dirtyMidStroke = samplesBuffer.filter(\.isMidStroke).reduce(0) { $0 + $1.dirtyTileCount }

        let appendStats = Self.percentiles(samplesBuffer.map(\.rustAppendUs).filter { $0 > 0 })
        let estStats = Self.percentiles(samplesBuffer.map(\.rustEstPatchUs).filter { $0 > 0 })
        let predStats = Self.percentiles(samplesBuffer.map(\.rustPredUs).filter { $0 > 0 })
        let tileCpuStats = Self.percentiles(samplesBuffer.map(\.tileRasterCpuUs))
        let drawableStats = Self.percentiles(samplesBuffer.map(\.nextDrawableWaitUs))
        let encodeStats = Self.percentiles(samplesBuffer.map(\.encodeSubmitUs))
        let lifts = samplesBuffer.filter { $0.workload != nil && !$0.isMidStroke }
        let saveStats = Self.percentiles(lifts.map { $0.strokeEndSaveUs + ($0.blockingSaveUs ?? 0) })
        let gpuStats = Self.percentiles(gpuSnapshot.gpuMs)
        let latencyStats = Self.percentiles(gpuSnapshot.frameStartToPresentedMs)

        let thermal = Self.thermalStateName(ProcessInfo.processInfo.thermalState)
        let loopMode = store?.inputLoopMode ?? .metalDisplayLink
        let loopLabel = canvasView?.activeFrameLoopLabel ?? loopMode.displayName

        var iterSummaries: [BenchmarkIterationSummary] = []
        for iter in 1...totalIterations {
            let slice = samplesBuffer.filter { $0.iteration == iter }
            let iterDts = slice.map(\.displayLinkDtMs).filter { $0 > 0 }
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
                longStallsOver200Ms: iterDts.filter { $0 >= 200.0 }.count,
                dirtyTilesTotal: slice.reduce(0) { $0 + $1.dirtyTileCount },
                dirtyTilesMidStroke: slice.filter(\.isMidStroke).reduce(0) { $0 + $1.dirtyTileCount },
                rustAppendUs: Self.percentiles(slice.map(\.rustAppendUs).filter { $0 > 0 }),
                rustEstPatchUs: Self.percentiles(slice.map(\.rustEstPatchUs).filter { $0 > 0 }),
                nextDrawableWaitUs: Self.percentiles(slice.map(\.nextDrawableWaitUs)),
                gpuMs: Self.percentiles(iterGpu),
                thermalState: slice.last?.thermalStateAtIterationEnd ?? thermal
            ))
        }

        if let replay, let handwriting {
            validationFailures += handwriting.contactFailures + replay.contacts.count - handwriting.contactsChecked
        }
        let pdfFrames = samplesBuffer.filter(\.drewPDFBase).count
        if benchmarkPDFAssetId != nil { validationFailures += samplesBuffer.count - pdfFrames }
        let animatedFrames = samplesBuffer.filter(\.cameraAnimating).count
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        if replay == nil && !reduceMotion && animatedFrames == 0 { validationFailures += 1 }
        let formatter = ISO8601DateFormatter()
        let report = InkBenchmarkReport(
            timestampISO: formatter.string(from: Date()),
            deviceModel: Self.hardwareModelIdentifier(),
            systemVersion: UIDevice.current.systemVersion,
            screenMaxFps: screenMaxFps,
            inputLoopMode: loopMode,
            activeFrameLoopLabel: loopLabel,
            presentationSupport: gpuSnapshot.presentationSupport,
            seededStrokeCount: baselineCount,
            iterationsCompleted: iterSummaries.count,
            totalFrames: samplesBuffer.count,
            effectiveHz: effectiveHz,
            frameDtMs: dtStats,
            droppedOver9_5Ms: dropped9_5,
            droppedOver13_0Ms: dropped13_0,
            droppedForScreenHz: droppedForScreenHz,
            longStallsOver200Ms: longStallsOver200Ms,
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
            frameStartToPresentedMs: latencyStats,
            presentationStallsOver200Ms: gpuSnapshot.presentationStallsOver200Ms,
            skippedPresentations: gpuSnapshot.skippedPresentations,
            missingPresentations: gpuSnapshot.missingPresentations,
            failedSubmissions: gpuSnapshot.failedSubmissions,
            invalidPresentationTimestamps: gpuSnapshot.invalidTimestamps,
            physFootprintMB: Self.residentPhysFootprintMB(),
            thermalState: thermal,
            iterations: iterSummaries,
            workloadVersion: replay == nil ? 2 : 3, usesPDF: benchmarkPDFAssetId != nil,
            animatedZoomFrames: animatedFrames, reduceMotionEnabled: reduceMotion,
            unresolvedGPUFrames: gpuSnapshot.gpuByFrame.filter { $0 == -1 }.count,
            gpuExecutionFailures: gpuSnapshot.gpuByFrame.filter { $0 == -2 }.count,
            uiUpdateDrawableMisses: canvasView?.benchmarkDrawableMisses ?? 0,
            framesWithPDFBase: pdfFrames,
            workloads: workloadSummaries(gpuSnapshot),
            validationFailures: validationFailures + samplesBuffer.filter { $0.renderWallMs == nil }.count
                + gpuSnapshot.gpuByFrame.filter { $0 == -2 }.count,
            penLiftUs: Self.percentiles(lifts.map(\.strokeEndSaveUs)),
            blockingSaveUs: Self.percentiles(lifts.compactMap(\.blockingSaveUs)),
            handwriting: handwriting
        )

        emitReport(report)
        let callback = onComplete
        cleanupHarness()
        callback?(report)
    }

    private func workloadSummaries(_ snapshot: AsyncPresentationSnapshot) -> [BenchmarkWorkloadSummary] {
        func summarize(_ tool: ToolKind?, length: Int, leftHand: Bool? = nil) -> BenchmarkWorkloadSummary {
            let frames = samplesBuffer.filter { frame in
                if let leftHand { return frame.leftHand == leftHand }
                return frame.workload == tool && frame.samplesPerStroke == length
            }
            var intervals: [Double] = []
            var latency: [Double] = []
            var gpu: [Double] = []
            var previousPresentation: Double?
            var previousIteration = 0
            var previousWasLift = false
            for frame in frames {
                if frame.iteration != previousIteration || (leftHand != nil && previousWasLift) {
                    previousPresentation = nil
                    previousIteration = frame.iteration
                }
                previousWasLift = !frame.isMidStroke
                let i = frame.frameId
                guard i < snapshot.gpuByFrame.count else { continue }
                if snapshot.gpuByFrame[i] >= 0 { gpu.append(snapshot.gpuByFrame[i]) }
                let presented = snapshot.presentedByFrame[i]
                let start = snapshot.frameStarts[i]
                guard start > 0, presented >= start else { continue }
                latency.append((presented - start) * 1000)
                if let previousPresentation, presented > previousPresentation {
                    intervals.append((presented - previousPresentation) * 1000)
                }
                previousPresentation = presented
            }
            return BenchmarkWorkloadSummary(
                workload: leftHand.map { $0 ? "Left hand" : "Right hand" } ?? tool?.rawValue ?? "zoom",
                samplesPerStroke: length,
                framesWithPDFBase: frames.filter(\.drewPDFBase).count,
                drawableWaitUs: Self.percentiles(frames.compactMap { $0.renderWallMs != nil ? $0.nextDrawableWaitUs : nil }),
                frames: frames.count,
                presentedIntervalsMs: Self.percentiles(intervals),
                frameStartToPresentedMs: Self.percentiles(latency),
                renderWallMs: Self.percentiles(frames.compactMap(\.renderWallMs)),
                inFlightWaitMs: Self.percentiles(frames.compactMap(\.inFlightWaitMs)),
                gpuMs: Self.percentiles(gpu),
                vertexUploadBytes: Self.percentiles(frames.compactMap { $0.vertexUploadBytes.map(Double.init) }),
                restoredInkUploadBytes: Self.percentiles(frames.compactMap {
                    $0.renderWallMs != nil ? Double($0.restoredInkUploadBytes) : nil
                }),
                restoreInkMs: Self.percentiles(frames.compactMap { $0.renderWallMs != nil ? $0.restoreInkMs : nil }),
                renderP95MsByIteration: (1...totalIterations).map { iteration in
                    Self.percentiles(frames.filter { $0.iteration == iteration }.compactMap(\.renderWallMs)).p95
                },
                dirtyTiles: frames.reduce(0) { $0 + $1.dirtyTileCount }
            )
        }
        if replay != nil {
            return [false, true].map { summarize(nil, length: 0, leftHand: $0) }
        }
        return [summarize(nil, length: 0)] + Self.tools.flatMap { tool in
            Self.strokeLengths.map { summarize(tool, length: $0) }
        }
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

        if strokeActive, store?.activePage?.id == benchmarkPageId {
            _ = store?.bridge.strokeCancel()
            strokeActive = false
        }
        canvasView?.setStrokeActive(false)
        canvasView?.setBenchmarkActive(false)
        canvasView?.benchmarkFrameTick = nil
        canvasView?.benchmarkRenderMetricsSink = nil
        store?.renderer?.onFrameGPUCompleted = nil
        store?.renderer?.onFramePresented = nil
        collector = nil
        replay = nil
        handwriting = nil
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
                if previousPageIndex != store.activePageIndex {
                    store.selectPage(at: previousPageIndex)
                }
            }
            store.setWritingStripVisible(previousWritingStripVisible)
            store.renderer?.trimIdleMemory()
        }
        if let asset = benchmarkPDFAssetId {
            PDFDocumentStore.shared.deleteAsset(assetId: asset)
            benchmarkPDFAssetId = nil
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

    static func percentiles(_ values: [Double]) -> BenchmarkPercentiles {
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

    static func residentPhysFootprintMB() -> Double {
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

    static func thermalStateName(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }

    static func hardwareModelIdentifier() -> String {
        var sysinfo = utsname()
        uname(&sysinfo)
        return withUnsafePointer(to: &sysinfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(_SYS_NAMELEN)) {
                String(cString: $0)
            }
        }
    }
}

// MARK: - Opt-In Bounded Physical Pencil Latency Recorder (UITouch.timestamp -> drawable.presentedTime)

/// Pre-allocated per-frame accumulator for physical Apple Pencil touch timestamps between renders.
struct PendingPencilTouchBatch {
    // A subsequent canvas draw can still present this exact batch. A newer
    // sample supersedes the match, even when it belongs to the same stroke.
    var previewSlot: Int?
    var latestDeliveryTime: CFTimeInterval = 0
    var drawableWaitUs: Double = 0
    var hasInput: Bool = false
    var strokeSessionId: UInt64 = 0
    var earliestTouchTimestamp: CFTimeInterval = 0
    var latestTouchTimestamp: CFTimeInterval = 0
    var isFirstContactAfterIdle: Bool = false
    var isFirstContactAfterSave: Bool = false
    var sampleCount: Int = 0

    mutating func reset() {
        previewSlot = nil
        latestDeliveryTime = 0
        drawableWaitUs = 0
        hasInput = false
        strokeSessionId = 0
        earliestTouchTimestamp = 0
        latestTouchTimestamp = 0
        isFirstContactAfterIdle = false
        isFirstContactAfterSave = false
        sampleCount = 0
    }

    mutating func accumulate(
        earliestTimestamp: CFTimeInterval,
        latestTimestamp: CFTimeInterval,
        deliveryTime: CFTimeInterval = 0,
        strokeSessionId: UInt64,
        isFirstContactAfterIdle: Bool,
        isFirstContactAfterSave: Bool,
        sampleCount: Int
    ) {
        guard earliestTimestamp > 0 || latestTimestamp > 0 else { return }
        let e = earliestTimestamp > 0 ? earliestTimestamp : latestTimestamp
        let l = latestTimestamp > 0 ? latestTimestamp : earliestTimestamp
        if previewSlot != nil {
            if self.strokeSessionId == strokeSessionId && !isFirstContactAfterIdle && l <= latestTouchTimestamp { return }
            reset()
        }
        // Keep arrival paired with the newest physical sample across a missed drawable.
        if !hasInput || l > latestTouchTimestamp {
            latestDeliveryTime = deliveryTime
        }
        if !hasInput {
            self.hasInput = true
            self.strokeSessionId = strokeSessionId
            self.earliestTouchTimestamp = e
            self.latestTouchTimestamp = l
            self.isFirstContactAfterIdle = isFirstContactAfterIdle
            self.isFirstContactAfterSave = isFirstContactAfterSave
            self.sampleCount = sampleCount
        } else {
            self.strokeSessionId = strokeSessionId
            self.earliestTouchTimestamp = min(self.earliestTouchTimestamp, e)
            self.latestTouchTimestamp = max(self.latestTouchTimestamp, l)
            if isFirstContactAfterIdle {
                self.isFirstContactAfterIdle = true
            }
            if isFirstContactAfterSave {
                self.isFirstContactAfterSave = true
            }
            self.sampleCount += sampleCount
        }
    }
}

enum UIUpdateLinkInstalledPhase {
    case beforeEventDispatch
    case afterEventDispatch
    case afterLowLatencyEventDispatch
    case afterUpdateComplete
}

/// Installed `UIUpdateLink` phase callback invocation counts captured during a Pencil latency recording.
/// Counts every UIKit phase callback entry before rendering or early returns, distinct from
/// `PencilLatencyReport.lowLatencyPhaseFrames`, `normalPhaseFrames`, and
/// `immediatePresentationExpectedFrames`, which count only rendered frames submitted with physical Pencil input.
public struct UIUpdateLinkPhaseDiagnostics: Codable, Sendable, Equatable {
    public var beforeEventDispatchInvocations: Int = 0
    public var afterEventDispatchInvocations: Int = 0
    public var afterLowLatencyEventDispatchInvocations: Int = 0
    public var afterUpdateCompleteInvocations: Int = 0

    /// `afterEventDispatch` / `afterLowLatencyEventDispatch` callback entries where
    /// `UIUpdateInfo.isPerformingLowLatencyPhases` was `true`.
    public var performingLowLatencyPhasesInvocations: Int = 0
    /// Number of times the pre-existing active-stylus deferral guard in `afterEventDispatch`
    /// evaluated `UIUpdateInfo.isLowLatencyEventDispatchConfirmed`.
    public var lowLatencyEventDispatchConfirmedChecks: Int = 0
    /// Number of those pre-existing deferral checks that returned `true` and deferred rendering
    /// to `afterLowLatencyEventDispatch`.
    public var lowLatencyEventDispatchConfirmedDeferrals: Int = 0
    /// `afterEventDispatch` / `afterLowLatencyEventDispatch` callback entries where
    /// `UIUpdateInfo.isImmediatePresentationExpected` was `true`.
    public var immediatePresentationExpectedInvocations: Int = 0

    public var hasAnyInvocations: Bool {
        beforeEventDispatchInvocations > 0 ||
            afterEventDispatchInvocations > 0 ||
            afterLowLatencyEventDispatchInvocations > 0 ||
            afterUpdateCompleteInvocations > 0 ||
            performingLowLatencyPhasesInvocations > 0 ||
            lowLatencyEventDispatchConfirmedChecks > 0 ||
            lowLatencyEventDispatchConfirmedDeferrals > 0 ||
            immediatePresentationExpectedInvocations > 0
    }

    public init(
        beforeEventDispatchInvocations: Int = 0,
        afterEventDispatchInvocations: Int = 0,
        afterLowLatencyEventDispatchInvocations: Int = 0,
        afterUpdateCompleteInvocations: Int = 0,
        performingLowLatencyPhasesInvocations: Int = 0,
        lowLatencyEventDispatchConfirmedChecks: Int = 0,
        lowLatencyEventDispatchConfirmedDeferrals: Int = 0,
        immediatePresentationExpectedInvocations: Int = 0
    ) {
        self.beforeEventDispatchInvocations = beforeEventDispatchInvocations
        self.afterEventDispatchInvocations = afterEventDispatchInvocations
        self.afterLowLatencyEventDispatchInvocations = afterLowLatencyEventDispatchInvocations
        self.afterUpdateCompleteInvocations = afterUpdateCompleteInvocations
        self.performingLowLatencyPhasesInvocations = performingLowLatencyPhasesInvocations
        self.lowLatencyEventDispatchConfirmedChecks = lowLatencyEventDispatchConfirmedChecks
        self.lowLatencyEventDispatchConfirmedDeferrals = lowLatencyEventDispatchConfirmedDeferrals
        self.immediatePresentationExpectedInvocations = immediatePresentationExpectedInvocations
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        beforeEventDispatchInvocations = try c.decodeIfPresent(Int.self, forKey: .beforeEventDispatchInvocations) ?? 0
        afterEventDispatchInvocations = try c.decodeIfPresent(Int.self, forKey: .afterEventDispatchInvocations) ?? 0
        afterLowLatencyEventDispatchInvocations = try c.decodeIfPresent(Int.self, forKey: .afterLowLatencyEventDispatchInvocations) ?? 0
        afterUpdateCompleteInvocations = try c.decodeIfPresent(Int.self, forKey: .afterUpdateCompleteInvocations) ?? 0
        performingLowLatencyPhasesInvocations = try c.decodeIfPresent(Int.self, forKey: .performingLowLatencyPhasesInvocations) ?? 0
        lowLatencyEventDispatchConfirmedChecks = try c.decodeIfPresent(Int.self, forKey: .lowLatencyEventDispatchConfirmedChecks) ?? 0
        lowLatencyEventDispatchConfirmedDeferrals = try c.decodeIfPresent(Int.self, forKey: .lowLatencyEventDispatchConfirmedDeferrals) ?? 0
        immediatePresentationExpectedInvocations = try c.decodeIfPresent(Int.self, forKey: .immediatePresentationExpectedInvocations) ?? 0
    }
}

/// Each interval uses timestamps from the same frame. Missing GPU timing stays unmeasured.
public struct PencilPipelineTiming: Codable, Sendable {
    public let drawableWaitMs: BenchmarkPercentiles
    public let submitToGPUStartMs: BenchmarkPercentiles
    public let gpuDurationMs: BenchmarkPercentiles
    public let gpuEndToPresentedMs: BenchmarkPercentiles
    public let recoveredFirstContacts: Int
    public let lowLatencyRequestedUpdates: Int
    public let immediatePresentationRequestedUpdates: Int
    public var touchToDeliveryMs: BenchmarkPercentiles?
    public var deliveryToSubmitMs: BenchmarkPercentiles?
    public var continuousUnderTarget: Int?
    public var previewSubmissions: Int?
    public var continuousUnder8_33Ms: Int?
    public var previewComparison: PencilPreviewComparison?
    #if NOTATOR_PEN_PREVIEW
    public var previewDispatch: PenPreviewDispatch?
    public var previewArrivals: PenPreviewArrivals?
    public var previewRawGapPt: BenchmarkPercentiles?
    public var previewTipErrorPt: BenchmarkPercentiles?
    public var previewWorseByOverOnePt: Int?
    #endif
}

/// Each entry refers to one physical batch, even when two layers display it.
/// A later canvas frame with a different newest sample cannot rescue a missed tip.
public struct PencilPreviewComparison: Codable, Sendable {
    public private(set) var canvasAttempts = 0
    public private(set) var bothPresented = 0
    public private(set) var previewEarlier = 0
    public private(set) var canvasEarlier = 0
    public private(set) var canvasOnly = 0
    public private(set) var previewOnly = 0
    public private(set) var neitherPresented = 0
    public private(set) var canvasUnder8_33Ms = 0

    mutating func record(latest: Double, preview: Double, canvas: Double, attempted: Bool) {
        if attempted { canvasAttempts += 1 }
        guard latest.isFinite, latest > 0 else {
            neitherPresented += 1
            return
        }
        let hasCanvas = attempted && canvas.isFinite && canvas >= latest
        let hasPreview = preview.isFinite && preview >= latest
        if hasCanvas && canvas < latest + 0.00833 { canvasUnder8_33Ms += 1 }
        switch (hasPreview, hasCanvas) {
        case (true, true):
            bothPresented += 1
            if preview < canvas { previewEarlier += 1 }
            if canvas < preview { canvasEarlier += 1 }
        case (true, false): previewOnly += 1
        case (false, true): canvasOnly += 1
        case (false, false): neitherPresented += 1
        }
    }
}

struct PencilDeliveryTiming {
    var toDeliveryMs: [Double] = []
    var toSubmitMs: [Double] = []
    private(set) var continuousUnderTarget = 0
    private(set) var continuousUnder8_33Ms = 0

    mutating func record(latest: Double, delivery: Double, submit: Double, presented: Double, continuous: Bool) {
        guard latest > 0, latest.isFinite, presented.isFinite, presented >= latest else { return }
        if continuous && presented < latest + 0.00833 { continuousUnder8_33Ms += 1 }
        if continuous && presented < latest + 0.01667 {
            continuousUnderTarget += 1
        }
        guard delivery >= latest, delivery <= submit, submit <= presented else { return }
        toDeliveryMs.append((delivery - latest) * 1000)
        toSubmitMs.append((submit - delivery) * 1000)
    }
}

public struct PencilLatencyReport: Codable, Sendable, Identifiable {
    public var id: String { timestampISO }
    public let appBuild: String?
    public let timestampISO: String
    public let deviceModel: String
    public let systemVersion: String
    public let screenMaxFps: Int
    public let requestedInputMode: CanvasInputLoopMode
    public let activeFrameLoopLabel: String
    public let measurementSupport: LatencyMeasurementSupport
    public let supportNote: String
    public let thermalState: String
    public let recordingDurationSec: Double
    public let bufferCapacityFrames: Int
    public let truncatedFramesOverCap: Int

    public let totalPhysicalPencilFrames: Int
    public let firstContactFrames: Int
    public let firstContactAfterSaveFrames: Int
    public let continuousHandwritingFrames: Int
    public let excludedNonPencilTouches: Int
    public let excludedSimulatorFrames: Int

    public let presentedFrames: Int
    public let skippedPresentations: Int
    public let missingPresentations: Int
    public let failedSubmissions: Int
    public let drawableTimeoutSkips: Int
    public let invalidTimestamps: Int
    public let longStallsOver200Ms: Int
    public let maxStallMs: Double

    /// Submitted physical Pencil frame counts grouped by the render phase and immediate-presentation flag.
    public let lowLatencyPhaseFrames: Int
    public let normalPhaseFrames: Int
    public let immediatePresentationExpectedFrames: Int
    /// Additive `UIUpdateLink` phase callback invocation counts recorded at callback entry before rendering
    /// or early returns (`nil` when decoding legacy recordings captured before these diagnostics existed).
    public let uiUpdateLinkPhaseDiagnostics: UIUpdateLinkPhaseDiagnostics?

    /// Physical `UITouch.timestamp -> drawable.presentedTime` (all valid intervals retained, including >= 200 ms).
    public let allLatestTouchToPresentedMs: BenchmarkPercentiles
    public let allOldestTouchToPresentedMs: BenchmarkPercentiles
    public let firstContactToPresentedMs: BenchmarkPercentiles
    public let firstContactAfterSaveToPresentedMs: BenchmarkPercentiles
    public let continuousLatestTouchToPresentedMs: BenchmarkPercentiles
    public let continuousOldestTouchToPresentedMs: BenchmarkPercentiles
    public let continuousNormalPhaseLatestMs: BenchmarkPercentiles
    public let continuousLowLatencyPhaseLatestMs: BenchmarkPercentiles

    /// Pipeline decomposition from physical `UITouch.timestamp`.
    public let touchToRenderStartMs: BenchmarkPercentiles
    public let touchToRenderSubmitMs: BenchmarkPercentiles
    public let renderSubmitToPresentedMs: BenchmarkPercentiles
    public let activeFrameDtMs: BenchmarkPercentiles
    public var pipeline: PencilPipelineTiming?

    public func encodedJSON(pretty: Bool = true) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        guard let data = try? encoder.encode(self),
              let str = String(data: data, encoding: .utf8)
        else { return "{}" }
        return str
    }
}

struct RecordedPencilFrame {
    var usedPreview = false
    #if NOTATOR_PEN_PREVIEW
    var point = SIMD2<Float>.zero
    var lead = SIMD2<Float>.zero
    var zoom: Float = 0
    #endif
    var canvasSubmit: CFTimeInterval?
    var deliveryTime: CFTimeInterval = 0
    var strokeSessionId: UInt64 = 0
    var earliestTouchTimestamp: CFTimeInterval = 0
    var latestTouchTimestamp: CFTimeInterval = 0
    var renderStartTime: CFTimeInterval = 0
    var renderSubmitTime: CFTimeInterval = 0
    var drawableWaitUs: Double = 0
    var isFirstContactAfterIdle: Bool = false
    var isFirstContactAfterSave: Bool = false
    var usedLowLatencyPhase: Bool = false
    var immediatePresentationExpected: Bool = false
    var sampleCount: Int = 0

    mutating func submit(at time: CFTimeInterval, waitUs: Double, isPreview: Bool) {
        drawableWaitUs += waitUs
        if isPreview {
            usedPreview = true
        } else {
            canvasSubmit = time
            if usedPreview { return }
        }
        renderSubmitTime = time
    }
}

struct PencilFrameTiming {
    var previewPresented: CFTimeInterval = -2
    var gpuStart: CFTimeInterval = 0
    var gpuEnd: CFTimeInterval = 0
    /// `-2.0` = handler never fired, `-1.0` = aborted before commit, `0.0` = skipped/sim, `> 0` = presentedTime.
    var presented: CFTimeInterval = -2

    func intervals(submitted: CFTimeInterval) -> (queue: Double, gpu: Double, display: Double)? {
        guard submitted > 0, gpuStart >= submitted, gpuEnd > gpuStart,
              presented >= gpuEnd, presented.isFinite else { return nil }
        return ((gpuStart - submitted) * 1000, (gpuEnd - gpuStart) * 1000, (presented - gpuEnd) * 1000)
    }
}

/// A skipped first drawable can be replaced by later ink from the same stroke.
/// Never transfer an unobserved contact to the next stroke or infer a missing callback.
struct PencilFirstContact {
    private var session: UInt64 = 0
    private var start: CFTimeInterval = 0
    private var afterSave = false
    private(set) var recovered = 0

    mutating func observe(
        stroke: UInt64, first: Bool, postSave: Bool,
        earliest: CFTimeInterval, presented: CFTimeInterval
    ) -> (ms: Double, postSave: Bool)? {
        if first || stroke != session || stroke == 0 {
            session = stroke
            start = first ? earliest : 0
            afterSave = postSave
        }
        guard start > 0 else { return nil }
        if presented == 0 || presented == -1 { return nil }
        defer { start = 0 }
        guard presented >= start, presented.isFinite else { return nil }
        if !first { recovered += 1 }
        return ((presented - start) * 1000, afterSave)
    }
}

final class BoundedPresentationCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var timings: [PencilFrameTiming]

    init(capacity: Int) {
        timings = Array(repeating: PencilFrameTiming(), count: capacity)
    }

    func recordPresentedTime(_ ts: CFTimeInterval, slotId: Int, preview: Bool = false) {
        lock.lock()
        if timings.indices.contains(slotId) {
            if preview {
                timings[slotId].previewPresented = ts
            } else {
                timings[slotId].presented = ts
            }
        }
        lock.unlock()
    }

    func recordGPU(slotId: Int, start: CFTimeInterval, end: CFTimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        guard timings.indices.contains(slotId) else { return }
        timings[slotId].gpuStart = start
        timings[slotId].gpuEnd = end
    }

    func snapshot(count: Int) -> [PencilFrameTiming] {
        lock.lock()
        defer { lock.unlock() }
        return Array(timings.prefix(count))
    }
}

/// Strictly bounded opt-in recorder for physical Apple Pencil `UITouch.timestamp -> drawable.presentedTime`.
/// Pre-allocates all storage up front so the 240Hz touch / 120Hz render paths perform zero heap allocations.
@MainActor
final class PencilLatencyRecorder {
    private static let logger = Logger(subsystem: "com.tobygodat.notator", category: "PencilLatency")
    static let defaultCapacity = 4800

    let capacity: Int
    let requestedInputMode: CanvasInputLoopMode
    let activeFrameLoopLabel: String

    private let startMediaTime: CFTimeInterval
    #if NOTATOR_PEN_PREVIEW
    private var tipPath: TipPath
    private var previewMisses = PenPreviewDispatch()
    private var previewArrivals = PenPreviewArrivals()
    #endif
    private var frames: [RecordedPencilFrame]
    private var capturedCount: Int = 0
    private var previewSubmissions = 0
    private let presentationCollector: BoundedPresentationCollector

    private(set) var truncatedFramesOverCap: Int = 0
    private(set) var excludedNonPencilTouches: Int = 0
    private(set) var drawableTimeoutSkips: Int = 0
    private(set) var uiUpdateLinkPhaseDiagnostics = UIUpdateLinkPhaseDiagnostics()

    init(
        capacity: Int = PencilLatencyRecorder.defaultCapacity,
        requestedInputMode: CanvasInputLoopMode,
        activeFrameLoopLabel: String
    ) {
        self.capacity = max(capacity, 64)
        self.requestedInputMode = requestedInputMode
        self.activeFrameLoopLabel = activeFrameLoopLabel
        self.startMediaTime = CACurrentMediaTime()
        #if NOTATOR_PEN_PREVIEW
        self.tipPath = TipPath(capacity: self.capacity * 3)
        #endif
        self.frames = Array(repeating: RecordedPencilFrame(), count: self.capacity)
        self.presentationCollector = BoundedPresentationCollector(capacity: self.capacity)
    }

    var makePresentedCallback: @Sendable (_ frameId: Int, _ presentedTime: CFTimeInterval) -> Void {
        let collector = presentationCollector
        return { frameId, presentedTime in
            collector.recordPresentedTime(presentedTime, slotId: frameId)
        }
    }

    var makePreviewCallback: @Sendable (Int, CFTimeInterval) -> Void {
        let collector = presentationCollector
        return { slot, time in
            collector.recordPresentedTime(time, slotId: slot, preview: true)
        }
    }

    var makeGPUCallback: @Sendable (Int, CFTimeInterval, CFTimeInterval) -> Void {
        let collector = presentationCollector
        return { slot, start, end in collector.recordGPU(slotId: slot, start: start, end: end) }
    }

    private var lowLatencyRequests = 0
    private var immediateRequests = 0

    func recordTimingRequests(lowLatency: Bool, immediate: Bool) {
        if lowLatency { lowLatencyRequests += 1 }
        if immediate { immediateRequests += 1 }
    }

    func recordExcludedNonPencilTouch() {
        excludedNonPencilTouches += 1
    }

    func recordDrawableTimeoutSkip() {
        drawableTimeoutSkips += 1
    }

    func recordUIUpdatePhaseInvocation(
        _ phase: UIUpdateLinkInstalledPhase,
        isPerformingLowLatencyPhases: Bool = false,
        isImmediatePresentationExpected: Bool = false
    ) {
        switch phase {
        case .beforeEventDispatch:
            uiUpdateLinkPhaseDiagnostics.beforeEventDispatchInvocations += 1
        case .afterEventDispatch:
            uiUpdateLinkPhaseDiagnostics.afterEventDispatchInvocations += 1
            if isPerformingLowLatencyPhases {
                uiUpdateLinkPhaseDiagnostics.performingLowLatencyPhasesInvocations += 1
            }
            if isImmediatePresentationExpected {
                uiUpdateLinkPhaseDiagnostics.immediatePresentationExpectedInvocations += 1
            }
        case .afterLowLatencyEventDispatch:
            uiUpdateLinkPhaseDiagnostics.afterLowLatencyEventDispatchInvocations += 1
            if isPerformingLowLatencyPhases {
                uiUpdateLinkPhaseDiagnostics.performingLowLatencyPhasesInvocations += 1
            }
            if isImmediatePresentationExpected {
                uiUpdateLinkPhaseDiagnostics.immediatePresentationExpectedInvocations += 1
            }
        case .afterUpdateComplete:
            uiUpdateLinkPhaseDiagnostics.afterUpdateCompleteInvocations += 1
        }
    }

    func recordUIUpdateLowLatencyConfirmedDecision(confirmed: Bool) {
        uiUpdateLinkPhaseDiagnostics.lowLatencyEventDispatchConfirmedChecks += 1
        if confirmed {
            uiUpdateLinkPhaseDiagnostics.lowLatencyEventDispatchConfirmedDeferrals += 1
        }
    }

    /// Reserves the next bounded slot for a rendered frame carrying physical Pencil input.
    /// Returns `-1` when the fixed buffer capacity has been reached (never grows heap mid-stroke).
    func beginFrame(
        batch: PendingPencilTouchBatch,
        renderStartTime: CFTimeInterval,
        usedLowLatencyPhase: Bool,
        immediatePresentationExpected: Bool
    ) -> Int {
        guard batch.hasInput else { return -1 }
        guard capturedCount < capacity else {
            truncatedFramesOverCap += 1
            return -1
        }
        let slotId = capturedCount
        capturedCount += 1
        frames[slotId] = RecordedPencilFrame(
            deliveryTime: batch.latestDeliveryTime,
            strokeSessionId: batch.strokeSessionId,
            earliestTouchTimestamp: batch.earliestTouchTimestamp,
            latestTouchTimestamp: batch.latestTouchTimestamp,
            renderStartTime: renderStartTime,
            renderSubmitTime: 0,
            drawableWaitUs: batch.drawableWaitUs,
            isFirstContactAfterIdle: batch.isFirstContactAfterIdle,
            isFirstContactAfterSave: batch.isFirstContactAfterSave,
            usedLowLatencyPhase: usedLowLatencyPhase,
            immediatePresentationExpected: immediatePresentationExpected,
            sampleCount: batch.sampleCount
        )
        return slotId
    }

    func recordDrawableWait(slotId: Int, waitUs: Double) {
        guard slotId >= 0 && slotId < capturedCount else { return }
        frames[slotId].drawableWaitUs += waitUs
    }

    func recordFrameSubmitted(
        slotId: Int, submitTime: CFTimeInterval, drawableWaitUs: Double = 0, isPreview: Bool = false
    ) {
        guard slotId >= 0 && slotId < capturedCount else { return }
        frames[slotId].submit(at: submitTime, waitUs: drawableWaitUs, isPreview: isPreview)
        if isPreview { previewSubmissions += 1 }
    }

    #if NOTATOR_PEN_PREVIEW
    func observePreviewContact(stroke: UInt64, time: Double, point: SIMD2<Float>) {
        tipPath.add(stroke: stroke, time: time, point: point)
    }

    func recordPreviewArrival(_ time: Double, window: PenPreviewWindow, released: Bool) {
        previewArrivals.observe(time, window: window, released: released)
    }

    func recordPreviewMiss(_ reason: PenPreviewMiss) {
        previewMisses.miss(reason)
    }

    func recordPreviewDetails(
        slot: Int,
        point: SIMD2<Float>, lead: SIMD2<Float>, zoom: Float
    ) {
        guard slot >= 0, slot < capturedCount, frames[slot].usedPreview else { return }
        frames[slot].point = point
        frames[slot].lead = lead
        frames[slot].zoom = zoom
    }
    #endif

    func finalize() -> PencilLatencyReport {
        let durationSec = max(CACurrentMediaTime() - startMediaTime, 0)
        let screenMaxFps = max(UIScreen.main.maximumFramesPerSecond, 1)
        let thermal = InkBenchmarkRunner.thermalStateName(ProcessInfo.processInfo.thermalState)


        let formatter = ISO8601DateFormatter()
        let emptyPct = BenchmarkPercentiles(p50: 0, p95: 0, p99: 0, max: 0, mean: 0, count: 0)

        var firstContactCount = 0
        var firstContactAfterSaveCount = 0
        var continuousCount = 0
        var lowLatencyPhaseCount = 0
        var normalPhaseCount = 0
        var immediateExpectedCount = 0
        for i in 0..<capturedCount {
            let rec = frames[i]
            if rec.isFirstContactAfterIdle {
                firstContactCount += 1
                if rec.isFirstContactAfterSave {
                    firstContactAfterSaveCount += 1
                }
            } else {
                continuousCount += 1
            }
            if rec.usedLowLatencyPhase {
                lowLatencyPhaseCount += 1
            } else {
                normalPhaseCount += 1
            }
            if rec.immediatePresentationExpected {
                immediateExpectedCount += 1
            }
        }

        #if targetEnvironment(simulator)
        let report = PencilLatencyReport(
            appBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
            timestampISO: formatter.string(from: Date()),
            deviceModel: InkBenchmarkRunner.hardwareModelIdentifier(),
            systemVersion: UIDevice.current.systemVersion,
            screenMaxFps: screenMaxFps,
            requestedInputMode: requestedInputMode,
            activeFrameLoopLabel: activeFrameLoopLabel,
            measurementSupport: .simulatorUnsupported,
            supportNote: "iOS Simulator lacks hardware Apple Pencil timestamps and display scanout presentedTime. All simulator frames were excluded from physical latency stats.",
            thermalState: thermal,
            recordingDurationSec: durationSec,
            bufferCapacityFrames: capacity,
            truncatedFramesOverCap: truncatedFramesOverCap,
            totalPhysicalPencilFrames: 0,
            firstContactFrames: 0,
            firstContactAfterSaveFrames: 0,
            continuousHandwritingFrames: 0,
            excludedNonPencilTouches: excludedNonPencilTouches,
            excludedSimulatorFrames: capturedCount,
            presentedFrames: 0,
            skippedPresentations: 0,
            missingPresentations: 0,
            failedSubmissions: 0,
            drawableTimeoutSkips: drawableTimeoutSkips,
            invalidTimestamps: 0,
            longStallsOver200Ms: 0,
            maxStallMs: 0,
            lowLatencyPhaseFrames: lowLatencyPhaseCount,
            normalPhaseFrames: normalPhaseCount,
            immediatePresentationExpectedFrames: immediateExpectedCount,
            uiUpdateLinkPhaseDiagnostics: uiUpdateLinkPhaseDiagnostics,
            allLatestTouchToPresentedMs: emptyPct,
            allOldestTouchToPresentedMs: emptyPct,
            firstContactToPresentedMs: emptyPct,
            firstContactAfterSaveToPresentedMs: emptyPct,
            continuousLatestTouchToPresentedMs: emptyPct,
            continuousOldestTouchToPresentedMs: emptyPct,
            continuousNormalPhaseLatestMs: emptyPct,
            continuousLowLatencyPhaseLatestMs: emptyPct,
            touchToRenderStartMs: emptyPct,
            touchToRenderSubmitMs: emptyPct,
            renderSubmitToPresentedMs: emptyPct,
            activeFrameDtMs: emptyPct
        )
        emitReport(report)
        return report
        #else
        var presentedFrames = 0
        var skippedPresentations = 0
        var missingPresentations = 0
        var failedSubmissions = 0
        var invalidTimestamps = 0
        var longStallsOver200Ms = 0
        var maxStallMs: Double = 0

        var allLatest: [Double] = []
        var allOldest: [Double] = []
        var firstContact: [Double] = []
        var firstContactAfterSave: [Double] = []
        var continuousLatest: [Double] = []
        var continuousOldest: [Double] = []
        var normalLatest: [Double] = []
        var lowLatencyLatest: [Double] = []
        var touchToStart: [Double] = []
        var touchToSubmit: [Double] = []
        var submitToPresent: [Double] = []
        var activeFrameDt: [Double] = []

        allLatest.reserveCapacity(capturedCount)
        allOldest.reserveCapacity(capturedCount)
        continuousLatest.reserveCapacity(continuousCount)
        continuousOldest.reserveCapacity(continuousCount)
        touchToStart.reserveCapacity(capturedCount)
        touchToSubmit.reserveCapacity(capturedCount)
        submitToPresent.reserveCapacity(capturedCount)
        activeFrameDt.reserveCapacity(capturedCount)

        let timings = presentationCollector.snapshot(count: capturedCount)
        var drawableWait = [Double]()
        var gpuQueue = [Double]()
        var gpuDuration = [Double]()
        var displayWait = [Double]()
        var delivery = PencilDeliveryTiming()
        var comparison = PencilPreviewComparison()
        #if NOTATOR_PEN_PREVIEW
        var dispatch = previewMisses
        var rawGaps = [Double]()
        var tipErrors = [Double]()
        var worseByOne = 0
        #endif
        var contact = PencilFirstContact()
        var prevPresentedSessionId: UInt64 = 0
        var prevPresentedTime: CFTimeInterval = 0

        for i in 0..<capturedCount {
            let rec = frames[i]
            let timing = timings[i]
            // Keep the .36 preview-first series comparable. Report canvas successes
            // separately, without silently replacing a failed preview callback.
            let p = rec.usedPreview ? timing.previewPresented : timing.presented
            if rec.usedPreview {
                #if NOTATOR_PEN_PREVIEW
                dispatch.record(
                    leadPoints: simd_length(rec.lead) * rec.zoom,
                    latest: rec.latestTouchTimestamp, presented: p
                )
                #endif
                comparison.record(
                    latest: rec.latestTouchTimestamp, preview: p, canvas: timing.presented,
                    attempted: rec.canvasSubmit != nil
                )
            }
            if let submitted = rec.canvasSubmit, let stages = timing.intervals(submitted: submitted) {
                gpuQueue.append(stages.queue)
                gpuDuration.append(stages.gpu)
                displayWait.append(stages.display)
            }
            let firstVisible = contact.observe(
                stroke: rec.strokeSessionId, first: rec.isFirstContactAfterIdle,
                postSave: rec.isFirstContactAfterSave, earliest: rec.earliestTouchTimestamp,
                presented: p
            )
            if p < -1.5 {
                missingPresentations += 1
                continue
            }
            if p < 0 {
                failedSubmissions += 1
                continue
            }
            if p == 0 {
                skippedPresentations += 1
                continue
            }

            let latestT = rec.latestTouchTimestamp
            let earliestT = rec.earliestTouchTimestamp
            guard latestT > 0, earliestT > 0, p.isFinite, p >= latestT, p >= earliestT else {
                invalidTimestamps += 1
                continue
            }

            #if NOTATOR_PEN_PREVIEW
            if rec.usedPreview, rec.zoom > 0, let truth = tipPath.position(stroke: rec.strokeSessionId, at: p) {
                let raw = Double(simd_distance(rec.point, truth) * rec.zoom)
                let error = Double(simd_distance(rec.point + rec.lead, truth) * rec.zoom)
                if raw.isFinite && error.isFinite {
                    rawGaps.append(raw)
                    tipErrors.append(error)
                    if error > raw + 1 { worseByOne += 1 }
                }
            }
            #endif
            presentedFrames += 1
            // Retain ALL intervals including >= 200ms stalls without filtering.
            let latestMs = (p - latestT) * 1000.0
            let oldestMs = (p - earliestT) * 1000.0
            delivery.record(
                latest: latestT, delivery: rec.deliveryTime, submit: rec.renderSubmitTime,
                presented: p, continuous: !rec.isFirstContactAfterIdle
            )
            allLatest.append(latestMs)
            allOldest.append(oldestMs)

            if let firstVisible {
                firstContact.append(firstVisible.ms)
                if firstVisible.postSave { firstContactAfterSave.append(firstVisible.ms) }
            }
            drawableWait.append(rec.drawableWaitUs / 1000)
            if !rec.isFirstContactAfterIdle {
                if rec.usedLowLatencyPhase {
                    lowLatencyLatest.append(latestMs)
                } else {
                    normalLatest.append(latestMs)
                }
                continuousLatest.append(latestMs)
                continuousOldest.append(oldestMs)
            }

            if rec.renderStartTime >= latestT {
                touchToStart.append((rec.renderStartTime - latestT) * 1000.0)
            }
            if rec.renderSubmitTime > 0 && rec.renderSubmitTime >= latestT {
                touchToSubmit.append((rec.renderSubmitTime - latestT) * 1000.0)
            }
            if rec.renderSubmitTime > 0 && p >= rec.renderSubmitTime {
                submitToPresent.append((p - rec.renderSubmitTime) * 1000.0)
            }

            var frameStallMs = max(oldestMs, firstVisible?.ms ?? 0)
            if rec.strokeSessionId != 0 && rec.strokeSessionId == prevPresentedSessionId && p > prevPresentedTime {
                let dtMs = (p - prevPresentedTime) * 1000.0
                activeFrameDt.append(dtMs)
                if dtMs > frameStallMs {
                    frameStallMs = dtMs
                }
            }
            prevPresentedSessionId = rec.strokeSessionId
            prevPresentedTime = p

            if frameStallMs >= 200.0 {
                longStallsOver200Ms += 1
            }
            if frameStallMs > maxStallMs {
                maxStallMs = frameStallMs
            }
        }

        let support: LatencyMeasurementSupport
        var supportNote: String
        if capturedCount > 0 && presentedFrames == 0 && skippedPresentations == 0 && failedSubmissions == 0 && missingPresentations == capturedCount {
            support = .presentationCallbackUnavailable
            supportNote = "No Metal drawable presentation callbacks fired during the settle window."
        } else {
            support = .physicalHardware
            if capturedCount == 0 {
                if excludedNonPencilTouches > 0 {
                    supportNote = "No Apple Pencil touches recorded (\(excludedNonPencilTouches) finger touch events excluded)."
                } else {
                    supportNote = "No Apple Pencil touches recorded during this session."
                }
            } else {
                supportNote = "Measured physical UITouch.timestamp to CAMetalDrawable.presentedTime (intervals >= 200 ms retained)."
            }
        }

        if previewSubmissions > 0 {
            supportNote += " Includes first visible Pen segments. GPU intervals cover the standard canvas only."
        }

        let report = PencilLatencyReport(
            appBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
            timestampISO: formatter.string(from: Date()),
            deviceModel: InkBenchmarkRunner.hardwareModelIdentifier(),
            systemVersion: UIDevice.current.systemVersion,
            screenMaxFps: screenMaxFps,
            requestedInputMode: requestedInputMode,
            activeFrameLoopLabel: activeFrameLoopLabel,
            measurementSupport: support,
            supportNote: supportNote,
            thermalState: thermal,
            recordingDurationSec: durationSec,
            bufferCapacityFrames: capacity,
            truncatedFramesOverCap: truncatedFramesOverCap,
            totalPhysicalPencilFrames: capturedCount,
            firstContactFrames: firstContactCount,
            firstContactAfterSaveFrames: firstContactAfterSaveCount,
            continuousHandwritingFrames: continuousCount,
            excludedNonPencilTouches: excludedNonPencilTouches,
            excludedSimulatorFrames: 0,
            presentedFrames: presentedFrames,
            skippedPresentations: skippedPresentations,
            missingPresentations: missingPresentations,
            failedSubmissions: failedSubmissions,
            drawableTimeoutSkips: drawableTimeoutSkips,
            invalidTimestamps: invalidTimestamps,
            longStallsOver200Ms: longStallsOver200Ms,
            maxStallMs: maxStallMs,
            lowLatencyPhaseFrames: lowLatencyPhaseCount,
            normalPhaseFrames: normalPhaseCount,
            immediatePresentationExpectedFrames: immediateExpectedCount,
            uiUpdateLinkPhaseDiagnostics: uiUpdateLinkPhaseDiagnostics,
            allLatestTouchToPresentedMs: InkBenchmarkRunner.percentiles(allLatest),
            allOldestTouchToPresentedMs: InkBenchmarkRunner.percentiles(allOldest),
            firstContactToPresentedMs: InkBenchmarkRunner.percentiles(firstContact),
            firstContactAfterSaveToPresentedMs: InkBenchmarkRunner.percentiles(firstContactAfterSave),
            continuousLatestTouchToPresentedMs: InkBenchmarkRunner.percentiles(continuousLatest),
            continuousOldestTouchToPresentedMs: InkBenchmarkRunner.percentiles(continuousOldest),
            continuousNormalPhaseLatestMs: InkBenchmarkRunner.percentiles(normalLatest),
            continuousLowLatencyPhaseLatestMs: InkBenchmarkRunner.percentiles(lowLatencyLatest),
            touchToRenderStartMs: InkBenchmarkRunner.percentiles(touchToStart),
            touchToRenderSubmitMs: InkBenchmarkRunner.percentiles(touchToSubmit),
            renderSubmitToPresentedMs: InkBenchmarkRunner.percentiles(submitToPresent),
            activeFrameDtMs: InkBenchmarkRunner.percentiles(activeFrameDt),
            pipeline: PencilPipelineTiming(
                drawableWaitMs: InkBenchmarkRunner.percentiles(drawableWait),
                submitToGPUStartMs: InkBenchmarkRunner.percentiles(gpuQueue),
                gpuDurationMs: InkBenchmarkRunner.percentiles(gpuDuration),
                gpuEndToPresentedMs: InkBenchmarkRunner.percentiles(displayWait),
                recoveredFirstContacts: contact.recovered,
                lowLatencyRequestedUpdates: lowLatencyRequests,
                immediatePresentationRequestedUpdates: immediateRequests,
                touchToDeliveryMs: InkBenchmarkRunner.percentiles(delivery.toDeliveryMs),
                deliveryToSubmitMs: InkBenchmarkRunner.percentiles(delivery.toSubmitMs),
                continuousUnderTarget: delivery.continuousUnderTarget,
                previewSubmissions: previewSubmissions,
                continuousUnder8_33Ms: delivery.continuousUnder8_33Ms,
                previewComparison: previewSubmissions > 0 ? comparison : nil
            )
        )
        #if NOTATOR_PEN_PREVIEW
        if previewSubmissions > 0 || dispatch.busySlots > 0 || dispatch.missingDrawableOrCommand > 0 ||
            dispatch.outsideLayer > 0 || dispatch.hidden > 0 || previewArrivals.expired > 0 ||
            previewArrivals.before4Ms > 0 || previewArrivals.from4To12Ms > 0 {
            var measured = report
            measured.pipeline?.previewDispatch = dispatch
            measured.pipeline?.previewArrivals = previewArrivals
            if !rawGaps.isEmpty {
                measured.pipeline?.previewRawGapPt = InkBenchmarkRunner.percentiles(rawGaps)
                measured.pipeline?.previewTipErrorPt = InkBenchmarkRunner.percentiles(tipErrors)
                measured.pipeline?.previewWorseByOverOnePt = worseByOne
            }
            emitReport(measured)
            return measured
        }
        #endif
        emitReport(report)
        return report
        #endif
    }

    private func emitReport(_ report: PencilLatencyReport) {
        let compact = report.encodedJSON(pretty: false)
        Self.logger.notice("NOTATOR_PENCIL_LATENCY_JSON: \(compact, privacy: .public)")

        let pretty = report.encodedJSON(pretty: true)
        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let dest = docs.appendingPathComponent("notator-pencil-latency-latest.json")
            try? pretty.write(to: dest, atomically: true, encoding: .utf8)
        }
    }
}

// MARK: - On-device reports

// Export the displayed snapshot, even if a subsequent recording replaces the latest file.
private struct ReportFile<Report: Encodable & Sendable>: Transferable {
    let report: Report
    let name: String

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { file in
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            return try encoder.encode(file.report)
        }
        .suggestedFileName { $0.name.replacingOccurrences(of: ":", with: "-") + ".json" }
    }
}

private struct ShareReportButton<Report: Encodable & Sendable>: View {
    let report: Report
    let name: String

    var body: some View {
        ShareLink(item: ReportFile(report: report, name: name), preview: SharePreview("Notator report")) {
            Label("Share JSON", systemImage: "square.and.arrow.up")
        }
    }
}

struct BenchmarkResultsSheet: View {
    let report: InkBenchmarkReport
    var onRerun: (Bool) -> Void
    var onDismiss: () -> Void

    @State private var copiedJSON: Bool = false

    private var rerunLabel: some View {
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
                            Text("\(report.inputLoopMode.shortName) · \(report.screenMaxFps)Hz · \(report.thermalState)")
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
                        Text(report.handwriting == nil ? "Synthetic 120Hz Pipeline Breakdown" : "Simulated handwriting · 240 Hz input")
                            .font(NotatorTokens.Typography.popoverHeader)
                            .foregroundStyle(NotatorTokens.inkPrimary)

                        Divider().overlay(NotatorTokens.borderSubtle)

                        let screenBudgetMs = (1000.0 / Double(max(report.screenMaxFps, 1))) * 1.15
                        if let replay = report.handwriting {
                            statRow(replay.tool.capitalized, "\(replay.strokes) strokes · \(replay.samples) points")
                            statRow("Predictions / corrections", "\(replay.predictions) / \(replay.corrections)")
                            statRow("Palm contacts rejected", "\(replay.palmsRejected)")
                            statRow("Pan rollbacks / gestures allowed", "\(replay.pansRestored) / \(replay.gesturesAllowed)")
                            statRow("Gesture checks passed", "\(replay.contactsChecked - replay.contactFailures) / \(replay.contactsChecked)")
                        }
                        statRow("Page", report.usesPDF ? "Annotated PDF" : "Dotted paper")
                        statRow("Frame loop", report.activeFrameLoopLabel)
                        statRow(
                            String(format: "Dropped (%dHz, > %.1f ms)", report.screenMaxFps, screenBudgetMs),
                            "\(report.droppedForScreenHz) / \(report.totalFrames)"
                        )
                        statRow("Dropped > 9.5 ms", "\(report.droppedOver9_5Ms) / \(report.totalFrames)")
                        statRow("Dropped > 13.0 ms", "\(report.droppedOver13_0Ms) / \(report.totalFrames)")
                        statRow(
                            "Long stalls (>= 200 ms)",
                            "\(report.longStallsOver200Ms) (max \(String(format: "%.1f ms", report.frameDtMs.max)))",
                            accent: report.longStallsOver200Ms > 0 ? NotatorTokens.semanticDestructive : nil
                        )
                        statRow("Rust stroke_append", formatUs(report.rustAppendUs))
                        statRow("Rust est_patch (batched)", formatUs(report.rustEstPatchUs))
                        statRow("Rust predicted tail", formatUs(report.rustPredUs))
                        statRow("Tile raster CPU", formatUs(report.tileRasterCpuUs))
                        statRow("Total dirty tiles", "\(report.dirtyTilesTotal) (mid-stroke: \(report.dirtyTilesMidStroke))")
                        statRow("nextDrawable() wait", formatUs(report.nextDrawableWaitUs))
                        statRow("Metal encode + submit", formatUs(report.encodeSubmitUs))
                        statRow("GPU execution", formatMs(report.gpuMs))
                        statRow(
                            "Frame-Start -> Presented (Synthetic)",
                            report.presentationSupport.isSupported
                                ? formatMs(report.frameStartToPresentedMs)
                                : "N/A (\(report.presentationSupport.shortLabel))"
                        )
                        statRow(
                            "Missing / skipped / failed",
                            report.presentationSupport.isSupported
                                ? "\(report.missingPresentations) / \(report.skippedPresentations) / \(report.failedSubmissions)"
                                : "N/A (Simulator)",
                            accent: (report.missingPresentations + report.skippedPresentations + report.failedSubmissions) > 0
                                ? NotatorTokens.semanticDestructive
                                : nil
                        )
                        statRow("Pen-lift commit", formatUs(report.penLiftUs))
                        statRow("Blocking page save", formatUs(report.blockingSaveUs))
                        statRow("Workload validation failures", "\(report.validationFailures)")
                        Divider().overlay(NotatorTokens.borderSubtle)
                        Text("Render time by workload · p95").font(NotatorTokens.Typography.popoverHeader)
                        ForEach(report.workloads.filter { report.handwriting != nil || $0.samplesPerStroke == 1500 || $0.workload == "zoom" }, id: \.workload) { row in
                            let label = row.workload == "zoom"
                                ? (report.reduceMotionEnabled ? "Zoom · Reduce Motion" : "Zoom to width and back")
                                : "\(row.workload.capitalized) · 1,500 samples"
                            statRow(report.handwriting == nil ? label : row.workload,
                                    String(format: "%.2f ms", row.renderWallMs.p95))
                        }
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

                        Group {
                            if report.handwriting != nil {
                                Button { onRerun(false) } label: { rerunLabel }
                            } else {
                                Menu {
                                    Button("Run on paper") { onRerun(false) }
                                    Button("Run on PDF") { onRerun(true) }
                                } label: { rerunLabel }
                            }
                        }
                        .buttonStyle(NotatorPressButtonStyle())
                    }
                }
                .padding(20)
            }
            .background(NotatorTokens.surfaceDesk.ignoresSafeArea())
            .navigationTitle(report.handwriting == nil ? "120Hz Ink Benchmark" : "Handwriting Replay")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    ShareReportButton(report: report, name: "Notator-benchmark-\(report.timestampISO)")
                }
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

    private func statRow(_ label: String, _ value: String, accent: Color? = nil) -> some View {
        HStack {
            Text(label)
                .font(NotatorTokens.Typography.menuRow)
                .foregroundStyle(NotatorTokens.inkSecondary)
            Spacer()
            Text(value)
                .font(NotatorTokens.Typography.numericReadout)
                .foregroundStyle(accent ?? NotatorTokens.inkPrimary)
                .multilineTextAlignment(.trailing)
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

// MARK: - Opt-In Physical Pencil Latency Results Sheet

struct PencilLatencyResultsSheet: View {
    let report: PencilLatencyReport
    let currentInputMode: CanvasInputLoopMode
    var onToggleInputMode: (CanvasInputLoopMode) -> Void
    var onRecordAgain: () -> Void
    var onDismiss: () -> Void

    @State private var copiedJSON: Bool = false
    @State private var showRecipe: Bool = false

    private var alternateMode: CanvasInputLoopMode {
        currentInputMode == .metalDisplayLink ? .uiUpdateLinkLowLatency : .metalDisplayLink
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // Hero Summary Card
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .firstTextBaseline) {
                            if !report.measurementSupport.isSupported {
                                Text("Unavailable")
                                    .font(.system(.title, design: .serif).weight(.semibold))
                                    .foregroundStyle(NotatorTokens.semanticDestructive)
                            } else if report.allLatestTouchToPresentedMs.count > 0 {
                                Text(String(format: "%.2f ms", report.allLatestTouchToPresentedMs.p50))
                                    .font(.system(.largeTitle, design: .serif).weight(.semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(NotatorTokens.inkPrimary)
                            } else {
                                Text("No Samples")
                                    .font(.system(.title, design: .serif).weight(.semibold))
                                    .foregroundStyle(NotatorTokens.inkSecondary)
                            }

                            Spacer()

                            Text("\(report.requestedInputMode.shortName) · \(report.screenMaxFps)Hz · \(report.thermalState)")
                                .font(NotatorTokens.Typography.metadata)
                                .foregroundStyle(NotatorTokens.inkSecondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(NotatorTokens.surfaceControl))
                        }

                        if !report.measurementSupport.isSupported || report.totalPhysicalPencilFrames == 0 {
                            Text(report.supportNote)
                                .font(NotatorTokens.Typography.metadata)
                                .foregroundStyle(
                                    report.measurementSupport.isSupported
                                        ? NotatorTokens.inkSecondary
                                        : NotatorTokens.semanticDestructive
                                )
                        }

                        HStack(spacing: 10) {
                            metricBadge(
                                title: "First Contact (Idle)",
                                value: report.measurementSupport.isSupported
                                    ? formatP50P95Max(report.firstContactToPresentedMs)
                                    : "N/A (Sim)"
                            )
                            metricBadge(
                                title: "Continuous Writing",
                                value: report.measurementSupport.isSupported
                                    ? formatP50P95Max(report.continuousLatestTouchToPresentedMs)
                                    : "N/A (Sim)"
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

                    // Physical Latency Breakdown Card
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Physical UITouch -> Presented")
                            .font(NotatorTokens.Typography.popoverHeader)
                            .foregroundStyle(NotatorTokens.inkPrimary)

                        Divider().overlay(NotatorTokens.borderSubtle)

                        statRow("Status", report.measurementSupport.shortLabel)
                        statRow("Frame loop", report.activeFrameLoopLabel)
                        statRow("Duration", String(format: "%.1f s", report.recordingDurationSec))

                        if report.measurementSupport.isSupported {
                            statRow(
                                "All Pencil (latest -> present)",
                                formatP50P95P99(report.allLatestTouchToPresentedMs)
                            )
                            statRow(
                                "All Pencil (oldest -> present)",
                                formatP50P95P99(report.allOldestTouchToPresentedMs)
                            )
                            statRow(
                                "First contact (idle, n=\(report.firstContactToPresentedMs.count))",
                                formatP50P95Max(report.firstContactToPresentedMs)
                            )
                            if report.firstContactAfterSaveFrames > 0 || report.firstContactAfterSaveToPresentedMs.count > 0 {
                                statRow(
                                    "First contact (post-save, n=\(report.firstContactAfterSaveToPresentedMs.count))",
                                    formatP50P95Max(report.firstContactAfterSaveToPresentedMs)
                                )
                            }
                            statRow(
                                "Continuous (latest, n=\(report.continuousLatestTouchToPresentedMs.count))",
                                formatP50P95P99(report.continuousLatestTouchToPresentedMs)
                            )
                            statRow(
                                "Continuous (oldest queued)",
                                formatP50P95P99(report.continuousOldestTouchToPresentedMs)
                            )
                            if report.continuousLowLatencyPhaseLatestMs.count > 0 {
                                statRow("Continuous · low-latency phase", formatP50P95(report.continuousLowLatencyPhaseLatestMs))
                                statRow("Continuous · normal phase", formatP50P95(report.continuousNormalPhaseLatestMs))
                            }
                            statRow("Touch -> render start", formatP50P95(report.touchToRenderStartMs))
                            statRow("Touch -> commit", formatP50P95(report.touchToRenderSubmitMs))
                            statRow("Commit -> presented", formatP50P95(report.renderSubmitToPresentedMs))
                            if let pipeline = report.pipeline {
                                if report.continuousHandwritingFrames > 0 {
                                    if let hits = pipeline.continuousUnder8_33Ms {
                                        statRow("Under 8.33 ms", "\(hits) / \(report.continuousHandwritingFrames) attempts")
                                    }
                                    if let hits = pipeline.continuousUnderTarget {
                                        statRow("Under 16.67 ms", "\(hits) / \(report.continuousHandwritingFrames) attempts")
                                    }
                                }
                                if let input = pipeline.touchToDeliveryMs, let work = pipeline.deliveryToSubmitMs, input.count > 0 {
                                    statRow("Touch → canvas", formatP50P95(input))
                                    statRow("Canvas → commit", formatP50P95(work))
                                }
                                statRow("Drawable wait", formatP50P95(pipeline.drawableWaitMs))
                                if pipeline.gpuDurationMs.count > 0 {
                                    statRow("Commit → GPU start", formatP50P95(pipeline.submitToGPUStartMs))
                                    statRow("GPU work", formatP50P95(pipeline.gpuDurationMs))
                                    statRow("GPU end → display", formatP50P95(pipeline.gpuEndToPresentedMs))
                                }
                            }
                            statRow("Intra-stroke frame dt", formatP50P95Max(report.activeFrameDtMs))
                            statRow(
                                "Long stalls (>= 200 ms)",
                                "\(report.longStallsOver200Ms) (max \(String(format: "%.1f ms", report.maxStallMs)))",
                                accent: report.longStallsOver200Ms > 0 ? NotatorTokens.semanticDestructive : nil
                            )
                            statRow(
                                "Presented / total Pencil frames",
                                "\(report.presentedFrames) / \(report.totalPhysicalPencilFrames)"
                            )
                            statRow(
                                "Missing / skipped / failed",
                                "\(report.missingPresentations) / \(report.skippedPresentations) / \(report.failedSubmissions)",
                                accent: (report.missingPresentations + report.skippedPresentations + report.failedSubmissions) > 0
                                    ? NotatorTokens.semanticDestructive
                                    : nil
                            )
                            if report.drawableTimeoutSkips > 0 {
                                statRow(
                                    "UIUpdateLink drawable timeouts",
                                    "\(report.drawableTimeoutSkips)",
                                    accent: NotatorTokens.semanticDestructive
                                )
                            }
                            if report.invalidTimestamps > 0 {
                                statRow(
                                    "Invalid timestamp order",
                                    "\(report.invalidTimestamps)",
                                    accent: NotatorTokens.semanticDestructive
                                )
                            }
                        } else {
                            statRow("Excluded simulator frames", "\(report.excludedSimulatorFrames)")
                        }

                        if report.requestedInputMode == .uiUpdateLinkLowLatency ||
                            (report.uiUpdateLinkPhaseDiagnostics?.hasAnyInvocations == true)
                        {
                            statRow(
                                "Submitted frames (low-lat / normal)",
                                "\(report.lowLatencyPhaseFrames) / \(report.normalPhaseFrames)"
                            )
                            statRow(
                                "Submitted w/ immediate expected",
                                "\(report.immediatePresentationExpectedFrames)"
                            )
                            if let phases = report.uiUpdateLinkPhaseDiagnostics {
                                statRow(
                                    "Phase calls (before / after event)",
                                    "\(phases.beforeEventDispatchInvocations) / \(phases.afterEventDispatchInvocations)"
                                )
                                statRow(
                                    "Phase calls (low-lat / complete)",
                                    "\(phases.afterLowLatencyEventDispatchInvocations) / \(phases.afterUpdateCompleteInvocations)"
                                )
                                statRow(
                                    "Info (performing low-lat / immediate)",
                                    "\(phases.performingLowLatencyPhasesInvocations) / \(phases.immediatePresentationExpectedInvocations)"
                                )
                                statRow(
                                    "Deferred to low-lat (confirmed / checks)",
                                    "\(phases.lowLatencyEventDispatchConfirmedDeferrals) / \(phases.lowLatencyEventDispatchConfirmedChecks)"
                                )
                                Text("Phase calls count every UIUpdateLink callback entry before rendering or early returns (including idle, deferred, or non-Pencil updates); submitted frames count only rendered physical Pencil frames.")
                                    .font(NotatorTokens.Typography.metadata)
                                    .foregroundStyle(NotatorTokens.inkSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            } else {
                                Text("Phase-invocation counts unavailable for this legacy recording; counts above reflect submitted physical Pencil frames only.")
                                    .font(NotatorTokens.Typography.metadata)
                                    .foregroundStyle(NotatorTokens.inkSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        if report.excludedNonPencilTouches > 0 {
                            statRow("Excluded non-Pencil touches", "\(report.excludedNonPencilTouches)")
                        }
                        if report.truncatedFramesOverCap > 0 {
                            statRow(
                                "Bounded cap (\(report.bufferCapacityFrames)) overflow",
                                "\(report.truncatedFramesOverCap) frames"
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

                    // Collapsible Physical iPad A/B Comparison Recipe
                    DisclosureGroup(isExpanded: $showRecipe) {
                        VStack(alignment: .leading, spacing: 8) {
                            recipeStep("1.", "Use a Release build on a physical ProMotion iPad with Apple Pencil at nominal thermal state (never Simulator).")
                            recipeStep("2.", "Alternate between CAMetalDisplayLink and UIUpdateLink for 3–5 pairs of recordings.")
                            recipeStep("3.", "Each pass: pause ~1s idle, write 2 words (idle first contact), wait ~1s so autosave finishes, write 2 words (post-save first contact), then write continuous figure-8s/sentences for ~8s.")
                            recipeStep("4.", "Compare First Contact (idle & post-save), Continuous latest/oldest p50/p95/max, long stalls (>= 200 ms), and missing/skipped presentations via Copy JSON.")
                            recipeStep("5.", "Optional ground truth: film Pencil-on-glass tip-to-ink gap at 240 fps Slo-Mo to confirm visual lag tracks UITouch -> Presented.")
                        }
                        .padding(.top, 10)
                    } label: {
                        Label("Physical iPad A/B Comparison Recipe", systemImage: "ipad.and.applepencil")
                            .font(NotatorTokens.Typography.menuRow)
                            .foregroundStyle(NotatorTokens.inkPrimary)
                    }
                    .tint(NotatorTokens.accentPrimary)
                    .padding(16)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(NotatorTokens.surfacePopover)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(NotatorTokens.borderHairline, lineWidth: 1)
                    )

                    // Quick A/B Mode Switch + Copy / Record Actions
                    if CanvasInputLoopMode.isUIUpdateLinkSupportedByOS {
                        Button {
                            onToggleInputMode(alternateMode)
                        } label: {
                            Label(
                                "Switch to \(alternateMode.displayName) & Record",
                                systemImage: "arrow.left.arrow.right"
                            )
                            .font(NotatorTokens.Typography.menuRow)
                            .foregroundStyle(NotatorTokens.accentText)
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(NotatorTokens.accentSubtle)
                            )
                        }
                        .buttonStyle(NotatorPressButtonStyle())
                    }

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

                        Button(action: onRecordAgain) {
                            Label("Record Again", systemImage: "record.circle")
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
            .navigationTitle("Pencil Latency")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    ShareReportButton(report: report, name: "Notator-pencil-\(report.timestampISO)")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done", action: onDismiss)
                        .font(NotatorTokens.Typography.menuRow)
                        .foregroundStyle(NotatorTokens.accentText)
                }
            }
        }
    }

    private func recipeStep(_ num: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(num)
                .font(NotatorTokens.Typography.numericReadout)
                .foregroundStyle(NotatorTokens.accentText)
            Text(text)
                .font(NotatorTokens.Typography.metadata)
                .foregroundStyle(NotatorTokens.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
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

    private func statRow(_ label: String, _ value: String, accent: Color? = nil) -> some View {
        HStack {
            Text(label)
                .font(NotatorTokens.Typography.menuRow)
                .foregroundStyle(NotatorTokens.inkSecondary)
            Spacer()
            Text(value)
                .font(NotatorTokens.Typography.numericReadout)
                .foregroundStyle(accent ?? NotatorTokens.inkPrimary)
                .multilineTextAlignment(.trailing)
        }
        .frame(minHeight: 30)
    }

    private func formatP50P95(_ p: BenchmarkPercentiles) -> String {
        guard p.count > 0 else { return "—" }
        return String(format: "%.2f / %.2f ms", p.p50, p.p95)
    }

    private func formatP50P95P99(_ p: BenchmarkPercentiles) -> String {
        guard p.count > 0 else { return "—" }
        return String(format: "%.2f / %.2f / %.2f ms", p.p50, p.p95, p.p99)
    }

    private func formatP50P95Max(_ p: BenchmarkPercentiles) -> String {
        guard p.count > 0 else { return "—" }
        return String(format: "%.2f / %.2f / %.1f ms", p.p50, p.p95, p.max)
    }
}
