import CNotatorCore
import CoreGraphics
import Metal
import QuartzCore
import SwiftUI
import UIKit

/// Weak-target proxy breaking retain cycles for `CAMetalDisplayLink` (device) / `CADisplayLink` (simulator).
@MainActor
private final class DisplayLinkProxy: NSObject {
    weak var owner: MetalInkCanvasUIView?
    #if !targetEnvironment(simulator)
    var metalDisplayLink: CAMetalDisplayLink?
    #else
    var displayLink: CADisplayLink?
    #endif

    var isPaused: Bool {
        get {
            #if !targetEnvironment(simulator)
            return metalDisplayLink?.isPaused ?? true
            #else
            return displayLink?.isPaused ?? true
            #endif
        }
        set {
            #if !targetEnvironment(simulator)
            metalDisplayLink?.isPaused = newValue
            #else
            displayLink?.isPaused = newValue
            #endif
        }
    }

    #if targetEnvironment(simulator)
    @objc func tick(_ link: CADisplayLink) {
        owner?.handleSimulatorDisplayLink(link)
    }
    #endif

    func stop() {
        #if !targetEnvironment(simulator)
        metalDisplayLink?.invalidate()
        metalDisplayLink = nil
        #else
        displayLink?.invalidate()
        displayLink = nil
        #endif
    }
}

#if !targetEnvironment(simulator)
extension DisplayLinkProxy: CAMetalDisplayLinkDelegate {
    nonisolated func metalDisplayLink(
        _ link: CAMetalDisplayLink,
        needsUpdate update: CAMetalDisplayLink.Update
    ) {
        // CAMetalDisplayLink is scheduled strictly on RunLoop.main; assumeIsolated runs synchronously on main.
        nonisolated(unsafe) let linkRef = link
        nonisolated(unsafe) let updateRef = update
        MainActor.assumeIsolated {
            self.owner?.handleMetalDisplayLink(linkRef, update: updateRef)
        }
    }
}
#endif

/// Off-main-thread `CAMetalLayer.nextDrawable()` prefetcher for `UIUpdateLink` mode so the
/// main thread never blocks past `UIUpdateInfo.completionDeadlineTime` (per UIUpdateActionPhase.h).
final class AsyncDrawableFetcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.tobygodat.notator.drawableFetch", qos: .userInteractive)
    private let lock = NSLock()
    private let signalSem = DispatchSemaphore(value: 0)
    private let fetchRequest: DispatchSourceUserDataAdd
    private nonisolated(unsafe) weak var layer: CAMetalLayer?
    private nonisolated(unsafe) var readyDrawable: CAMetalDrawable?
    private var inFlight: Bool = false
    private var discardOnArrival: Bool = false
    private var mainThreadWaiting: Bool = false
    private var isStopped: Bool = false

    init(layer: CAMetalLayer) {
        self.layer = layer
        fetchRequest = DispatchSource.makeUserDataAddSource(queue: queue)
        fetchRequest.setEventHandler { [weak self] in self?.fetchDrawable() }
        fetchRequest.activate()
    }

    func prefetchIfNeeded() {
        lock.lock()
        if isStopped {
            lock.unlock()
            return
        }
        discardOnArrival = false
        if readyDrawable != nil || inFlight {
            lock.unlock()
            return
        }
        inFlight = true
        lock.unlock()
        fetchRequest.add(data: 1)
    }

    func acquire(maxWaitSeconds: CFTimeInterval) -> (drawable: CAMetalDrawable?, waitUs: Double, timedOut: Bool) {
        let t0 = CACurrentMediaTime()
        let waitNs = Int(min(max(maxWaitSeconds, 0), 0.010) * 1_000_000_000)
        let deadline = DispatchTime.now() + .nanoseconds(waitNs)
        lock.lock()
        if isStopped {
            lock.unlock()
            return (nil, 0.0, false)
        }
        discardOnArrival = false
        if let d = readyDrawable {
            readyDrawable = nil
            lock.unlock()
            return (d, 0.0, false)
        }
        if !inFlight {
            inFlight = true
            lock.unlock()
            fetchRequest.add(data: 1)
            lock.lock()
            if let d = readyDrawable {
                readyDrawable = nil
                lock.unlock()
                return (d, (CACurrentMediaTime() - t0) * 1_000_000.0, false)
            }
            if !inFlight {
                lock.unlock()
                return (nil, (CACurrentMediaTime() - t0) * 1_000_000.0, true)
            }
        }
        guard maxWaitSeconds > 0 else {
            lock.unlock()
            return (nil, 0.0, true)
        }
        mainThreadWaiting = true
        lock.unlock()

        let waitResult = signalSem.wait(timeout: deadline)
        lock.lock()
        if waitResult == .timedOut {
            if !mainThreadWaiting {
                // Publication raced the timeout. Consume its token before the next acquisition.
                _ = signalSem.wait(timeout: .now())
            }
            mainThreadWaiting = false
        }
        let drawable = readyDrawable
        readyDrawable = nil
        lock.unlock()

        let waitUs = (CACurrentMediaTime() - t0) * 1_000_000.0
        return (drawable, waitUs, drawable == nil)
    }

    func discardUnused() {
        lock.lock()
        readyDrawable = nil
        if inFlight {
            discardOnArrival = true
        }
        lock.unlock()
    }

    func stop(reusingLayer: Bool) {
        lock.lock()
        isStopped = true
        readyDrawable = nil
        discardOnArrival = true
        lock.unlock()
        fetchRequest.cancel()
        // A Metal display link cannot bind until manual acquisition has stopped.
        // Removing a dedicated canvas should never wait for nextDrawable().
        if reusingLayer { queue.sync {} }
    }

    private func fetchDrawable() {
        lock.lock()
        let stopped = isStopped
        lock.unlock()
        let fetched: CAMetalDrawable? = stopped ? nil : layer?.nextDrawable()
        lock.lock()
        inFlight = false
        if discardOnArrival || isStopped {
            discardOnArrival = false
            readyDrawable = nil
        } else {
            readyDrawable = fetched
        }
        if mainThreadWaiting {
            mainThreadWaiting = false
            signalSem.signal()
        }
        lock.unlock()
    }
}

/// iOS 18+ `UIUpdateLink` controller driving Notator's Metal render pass synchronized to
/// `afterEventDispatch` and `afterLowLatencyEventDispatch` without running a redundant display link.
@available(iOS 18.0, *)
@MainActor
private final class UIUpdateLinkController {
    weak var owner: MetalInkCanvasUIView?
    let updateLink: UIUpdateLink
    let drawableFetcher: AsyncDrawableFetcher
    var didRenderInCurrentUpdate: Bool = false
    var waitingForDrawable = false

    var isIdle: Bool {
        !updateLink.requiresContinuousUpdates
    }

    init(view: MetalInkCanvasUIView) {
        self.owner = view
        self.drawableFetcher = AsyncDrawableFetcher(layer: view.metalLayer)
        let link = UIUpdateLink(view: view)
        self.updateLink = link

        link.addAction(to: .afterUpdateScheduled) { [weak self] _, _ in
            guard let self, let owner = self.owner else { return }
            #if NOTATOR_PEN_PREVIEW
            owner.preparePenPreview()
            #endif
            self.updatePencilTiming(for: owner)
            if owner.shouldPrefetchDrawableForUIUpdate() {
                self.drawableFetcher.prefetchIfNeeded()
            }
        }

        // Register all phase actions BEFORE setting `requiresContinuousUpdates` (UIKit traps if
        // `requiresContinuousUpdates` is written on a `UIUpdateLink` with no phase actions yet).
        link.addAction(to: .beforeEventDispatch) { [weak self] _, _ in
            guard let self, let owner = self.owner else { return }
            owner.recordUIUpdatePhaseInvocation(.beforeEventDispatch)
            self.didRenderInCurrentUpdate = false
            self.waitingForDrawable = false
        }
        link.addAction(to: .afterEventDispatch) { [weak self] _, info in
            guard let self, let owner = self.owner else { return }
            #if NOTATOR_PEN_PREVIEW
            owner.penPreview?.finishDispatch()
            #endif
            owner.handleUIUpdatePhase(info: info, isLowLatencyPhase: false, controller: self)
        }
        link.addAction(to: .afterLowLatencyEventDispatch) { [weak self] _, info in
            guard let self, let owner = self.owner else { return }
            #if NOTATOR_PEN_PREVIEW
            owner.penPreview?.finishDispatch()
            #endif
            owner.handleUIUpdatePhase(info: info, isLowLatencyPhase: true, controller: self)
        }
        link.addAction(to: .beforeCATransactionCommit) { [weak self] _, info in
            self?.retryDrawable(beforeCommit: info, lowLatencyPhase: false)
        }
        link.addAction(to: .beforeLowLatencyCATransactionCommit) { [weak self] _, info in
            self?.retryDrawable(beforeCommit: info, lowLatencyPhase: true)
        }
        link.addAction(to: .afterUpdateComplete) { [weak self] _, _ in
            guard let self, let owner = self.owner else { return }
            #if NOTATOR_PEN_PREVIEW
            owner.penPreview?.finishDispatch()
            #endif
            owner.recordUIUpdatePhaseInvocation(.afterUpdateComplete)
            if self.waitingForDrawable {
                owner.recordUIUpdateDrawableTimeout()
            }
            // Keep one acquisition ahead while writing or moving. Releasing it at every
            // update leaves the next event phase racing a fresh nextDrawable() call.
            if owner.shouldPrefetchDrawableForUIUpdate() {
                self.drawableFetcher.prefetchIfNeeded()
            } else {
                self.drawableFetcher.discardUnused()
            }
            let shouldStayAwake = owner.shouldStayAwakeForDisplayLoop()
            if self.updateLink.requiresContinuousUpdates != shouldStayAwake {
                self.updateLink.requiresContinuousUpdates = shouldStayAwake
                if !shouldStayAwake {
                    owner.handleDisplayLoopEnteredIdle()
                }
            }
        }

        link.preferredFrameRateRange = CAFrameRateRange(minimum: 120, maximum: 120, preferred: 120)
        link.wantsLowLatencyEventDispatch = true
        link.wantsImmediatePresentation = true
        link.requiresContinuousUpdates = false
        link.isEnabled = false
    }

    private func retryDrawable(beforeCommit info: UIUpdateInfo, lowLatencyPhase: Bool) {
        guard waitingForDrawable, let owner,
              !lowLatencyPhase || !owner.isCameraMoving,
              info.completionDeadlineTime - CACurrentMediaTime() > 0.002 else { return }
        owner.renderFromUIUpdateLink(
            controller: self,
            info: info,
            frameTimestamp: info.modelTime,
            usedLowLatencyPhase: lowLatencyPhase,
            waitForDrawable: false
        )
    }

    func activate() {
        updateLink.isEnabled = true
    }

    func requestUpdate() {
        if let owner {
            updatePencilTiming(for: owner)
        }
        if !updateLink.isEnabled {
            updateLink.isEnabled = true
        }
        if !updateLink.requiresContinuousUpdates {
            updateLink.requiresContinuousUpdates = true
        }
    }

    private func updatePencilTiming(for owner: MetalInkCanvasUIView) {
        let enabled = !owner.isCameraMoving
        if updateLink.wantsImmediatePresentation != enabled {
            updateLink.wantsImmediatePresentation = enabled
        }
        if updateLink.wantsLowLatencyEventDispatch != enabled {
            updateLink.wantsLowLatencyEventDispatch = enabled
        }
    }

    func deactivate(reusingLayer: Bool) {
        #if NOTATOR_PEN_PREVIEW
        owner?.penPreview?.end()
        #endif
        updateLink.requiresContinuousUpdates = false
        updateLink.isEnabled = false
        drawableFetcher.stop(reusingLayer: reusingLayer)
        didRenderInCurrentUpdate = false
    }
}

/// High-frequency 240Hz Apple Pencil + locked 120Hz ProMotion Metal canvas (`CAMetalLayer`).
/// Strictly demand-driven: `CADisplayLink` locks at 120Hz ONLY while drawing, panning,
/// zooming, hovering, dissolving, or benchmarking, and pauses immediately on idle (0% GPU idle).
@MainActor
final class MetalInkCanvasUIView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }

    var metalLayer: CAMetalLayer {
        guard let layer = self.layer as? CAMetalLayer else {
            preconditionFailure("MetalInkCanvasUIView requires CAMetalLayer")
        }
        return layer
    }

    private let bridge: NotatorBridge
    private let renderer: MetalInkRenderer?
    private(set) var paperReveal: MetalInkRenderer.PaperReveal?
    private weak var store: NotatorStore?

    private static let pageGap: CGFloat = 24.0
    private static let pullToAddThreshold: CGFloat = 78.0

    private(set) var pages: [PageSummary]
    private(set) var pageLayouts: [PageLayoutFrame] = []
    private(set) var docSize: CGSize = CGSize(width: 612, height: 792)
    private var activePageIndexInStack: Int = 0
    private var currentNotebookId: String = ""
    private var programmaticScrollTargetPage: Int? = nil

    var currentPage: PageSummary

    var dockEdge: DockEdge = .bottom {
        didSet {
            if oldValue != dockEdge {
                handleViewportGeometryChangedIfNeeded()
            }
        }
    }

    var writingStripReservedBottomHeight: CGFloat = 0 {
        didSet {
            if abs(oldValue - writingStripReservedBottomHeight) > 0.5 {
                handleViewportGeometryChangedIfNeeded()
            }
        }
    }

    var isPrimaryStrokeActive: Bool {
        activeStylusTouch != nil
    }

    var toolSettings: ToolSettings {
        didSet {
            if oldValue != toolSettings {
                #if NOTATOR_PEN_PREVIEW
                if penPreview?.isActive == true { penPreview?.end() }
                #endif
                panGesture?.minimumNumberOfTouches = toolSettings.drawWithFinger ? 2 : 1
                writingStripTargetOverlay.isDrawWithFingerEnabled = toolSettings.drawWithFinger
                if oldValue.isRulerVisible != toolSettings.isRulerVisible {
                    updateRulerVisibility(toolSettings.isRulerVisible)
                }
                syncBrushToCore()
                if hoverState.isVisible || eraserContact != nil {
                    requestRedraw()
                }
            }
        }
    }

    // Demand-driven display link (paused when idle -> 0% GPU!)
    private var displayLinkProxy: DisplayLinkProxy?
    private var uiUpdateLinkBox: AnyObject?
    private(set) var inputLoopMode: CanvasInputLoopMode = .metalDisplayLink
    private var needsRender: Bool = true
    private var lastDisplayLinkTargetTimestamp: CFTimeInterval = 0
    private var lastRenderRequestTime: CFTimeInterval = 0
    private var scrollDirectionHint: Int = 1
    private var isPanning: Bool = false
    private var isPinching: Bool = false
    private var isPanFallbackPinching: Bool = false
    private var panTwoFingerStartDistance: CGFloat = 0
    private var isBenchmarkActive: Bool = false
    private(set) var benchmarkDrawableMisses = 0
    /// Brief ProMotion warm-stay window after pen lift (0% GPU work when `!needsRender`,
    /// avoids 120Hz -> 24Hz -> 120Hz ramp-up stutter between letters of a word).
    private var keepWarmUntil: CFTimeInterval = 0
    private var lastHoverMoveTime: CFTimeInterval = 0

    // Optional single-stroke O(1) incremental tile stamp queued for next render frame
    private var pendingFastStampRect: CGRect? = nil
    private var pendingFastStampPageId: String? = nil

    // Palm-rejection tracking (reverts accidental palm-heel nudges <180ms before Pencil lands)
    private var lastPencilLiftTime: CFTimeInterval = 0
    private var panBeganTime: CFTimeInterval = 0
    private var cameraOffsetBeforePan: CGPoint = .zero
    private var panCumulativeDistance: CGFloat = 0

    private var isAnyPinching: Bool {
        isPinching || isPanFallbackPinching
    }

    private enum AxisMotion: Equatable {
        case idle
        case decelerating(velocity: CGFloat)
        case springing(target: CGFloat, velocity: CGFloat, omega: CGFloat)
    }

    private enum ZoomMotion: Equatable {
        case idle
        case springing(target: CGFloat, velocity: CGFloat)
    }

    private enum PanAxisLock: Equatable {
        case undecided
        case vertical
        case horizontal
        case free
    }

    private struct PanPositionSample {
        let timestamp: CFTimeInterval
        let position: CGPoint
    }

    private struct OffsetBounds {
        let minX: CGFloat
        let maxX: CGFloat
        let minY: CGFloat
        let maxY: CGFloat

        var canScrollX: Bool { (maxX - minX) > 1.0 }
        var canScrollY: Bool { (maxY - minY) > 1.0 }

        func clamp(_ p: CGPoint) -> CGPoint {
            CGPoint(x: min(max(p.x, minX), maxX), y: min(max(p.y, minY), maxY))
        }

        func clampX(_ x: CGFloat) -> CGFloat {
            min(max(x, minX), maxX)
        }

        func clampY(_ y: CGFloat) -> CGFloat {
            min(max(y, minY), maxY)
        }

        func isXOutOfBounds(_ x: CGFloat, tolerance: CGFloat = 0.25) -> Bool {
            x < minX - tolerance || x > maxX + tolerance
        }

        func isYOutOfBounds(_ y: CGFloat, tolerance: CGFloat = 0.25) -> Bool {
            y < minY - tolerance || y > maxY + tolerance
        }

        func isOutOfBounds(_ p: CGPoint, tolerance: CGFloat = 0.25) -> Bool {
            isXOutOfBounds(p.x, tolerance: tolerance) || isYOutOfBounds(p.y, tolerance: tolerance)
        }
    }

    // Apple UIScrollView.DecelerationRate.normal = 0.998 per millisecond -> exact analytical decay constant.
    private static let scrollDecelK: CGFloat = -1000.0 * log(0.998)
    private static let maxPanVelocity: CGFloat = 6000.0
    private static let edgeBounceOmega: CGFloat = 18.0
    private static let settleSpringOmega: CGFloat = 21.0

    private var xMotion: AxisMotion = .idle
    private var yMotion: AxisMotion = .idle
    private var zoomMotion: ZoomMotion = .idle
    private var lastPhysicsTimestamp: CFTimeInterval = 0

    var isCameraPhysicsActive: Bool {
        xMotion != .idle || yMotion != .idle || zoomMotion != .idle
    }

    fileprivate var isCameraMoving: Bool {
        isPanning || isAnyPinching || isCameraPhysicsActive
    }

    var hasActiveTouch: Bool {
        activeStylusTouch != nil || !rulerTouches.isEmpty || isPanning || isAnyPinching
    }

    private var isUserInteracting: Bool { hasActiveTouch || isCameraPhysicsActive }

    // Optional live benchmark hooks (nil during normal writing)
    var benchmarkFrameTick: ((_ frameTimestamp: CFTimeInterval, _ now: CFTimeInterval) -> Int?)?
    var benchmarkRenderMetricsSink: ((_ frameId: Int, _ metrics: MetalInkRenderer.RenderMetrics) -> Void)?

    // Optional bounded opt-in physical Pencil latency diagnostics (nil when off -> zero hot-path overhead)
    private var pencilLatencyRecorder: PencilLatencyRecorder?
    private var pendingPencilLatencyBatch = PendingPencilTouchBatch()
    private var pencilStrokeSessionCounter: UInt64 = 0
    private var lastPencilStrokeEndTime: CFTimeInterval = 0

    // Camera, responsive screen-fit, and gesture tracking
    private(set) var camera = CanvasCamera()
    private(set) var fitPageZoom: CGFloat = 1.0
    private(set) var fitWidthZoom: CGFloat = 1.0
    private var hasInitializedCamera: Bool = false
    private var lastLayoutSize: CGSize = .zero
    private var lastSafeAreaInsets: UIEdgeInsets = .zero
    private var lastDockEdge: DockEdge = .bottom
    private var lastWritingStripReservedBottomHeight: CGFloat = 0

    // Single managed Writing Strip target-window overlay (hidden when strip is closed)
    private let writingStripTargetOverlay = WritingStripTargetOverlayView()
    private var writingStripTargetPageRect: CGRect? = nil
    private var writingStripTargetPageId: String? = nil

    // Pinch & pan continuous tracking (non-sticky zoom, zero finger-lift teleport)
    private var lockedTileZoom: CGFloat? = nil
    private var pinchStartZoom: CGFloat = 1.0
    private var rawPinchZoom: CGFloat = 1.0
    private var rawCameraOffset: CGPoint = .zero
    private var lastPinchCentroid: CGPoint = .zero
    private var lastPinchTimestamp: CFTimeInterval = 0
    private var pinchCentroidVelocity: CGPoint = .zero
    private var lastPinchTouchCount: Int = 0
    private var lastPanTouchCount: Int = 0
    private var panAxisLock: PanAxisLock = .undecided
    private var panAccumDelta: CGPoint = .zero
    private var panPerpAccum: CGFloat = 0
    private var panEffectiveAccum: CGPoint = .zero
    private var panVelocitySamples: [PanPositionSample] = []
    private var wasOutsideDetentBand: Bool = true
    private var lastSyncedZoomPercent: Int = 100
    private var lastZoomLabelUpdate: CFTimeInterval = 0

    // Pull-to-Add Page at bottom state
    private var wasPullToAddArmed: Bool = false

    // Active touch / stylus / lasso transform state
    private enum LassoDragMode: Equatable {
        case none
        case translate
        case scaleCorner(cornerIndex: Int) // 0=TL, 1=TR, 2=BR, 3=BL
        case rotate
    }

    #if NOTATOR_PEN_PREVIEW
    fileprivate var penPreview: PenTipPreview?

    fileprivate func preparePenPreview() {
        guard let penPreview, penPreview.isActive else { return }
        guard !isCameraMoving, !didSnapCurrentStroke, toolSettings.activeTool == .pen,
              !toolSettings.isRulerVisible, !isBenchmarkActive else {
            penPreview.end()
            return
        }
        penPreview.prepare(
            camera: camera, page: currentPage, origin: activePageLayout.docFrame.origin,
            recorder: pencilLatencyRecorder
        )
    }

    func previewPencilMovement() {
        guard isStrokeActive, let penPreview, penPreview.isActive, let touch = activeStylusTouch,
              touch.type == .pencil, touch.phase == .moved, touch.timestamp > penPreview.sampleTime else { return }
        let arrival = CACurrentMediaTime()
        guard !isCameraMoving, !didSnapCurrentStroke, !isBenchmarkActive else {
            penPreview.end()
            return
        }
        // Release the prepared draw before UIKit coalesces the full batch in touchesMoved.
        let location = touch.preciseLocation(in: self)
        let page = screenToActivePage(location)
        let contact = PenTipMotion.Contact(
            point: [Float(page.x), Float(page.y)], time: touch.timestamp,
            force: NotatorTouchInput.normalizeForce(force: touch.force, maximumPossibleForce: touch.maximumPossibleForce)
        )
        penPreview.draw(
            at: location, contact: contact, arrival: arrival, camera: camera, page: currentPage,
            origin: activePageLayout.docFrame.origin, predict: toolSettings.reduceLatency
        )
    }
    #endif
    private var activeStylusTouch: UITouch?
    private var isStrokeActive: Bool = false
    private var pendingCommittedDirtyRect: CGRect?
    private var lassoDragMode: LassoDragMode = .none
    private var lassoStartBounds: CGRect = .null
    private var lassoPivotPage: CGPoint = .zero
    private var lassoStartTouchPage: CGPoint = .zero
    private var lassoStartVectorLen: CGFloat = 1.0
    private var lassoStartAngle: CGFloat = 0.0
    private var lassoLastDetentIndex: Int? = nil
    private var lassoWasAtUnityScale: Bool = true
    private var activeStrokeStartTime: CFTimeInterval = 0
    private var lastStylusViewPoint: CGPoint = .zero
    private var didSnapCurrentStroke: Bool = false
    private let holdSnapTimer = HoldToSnapTimer()
    private var coalescedScratch: [NotatorInputSample] = []
    private var prediction = PencilPrediction()
    private var predictedScratch: [NotatorInputSample] = []
    private var estimatedScratch: [NotatorInputSample] = []
    private var lastReportedAutoFade: Bool = false
    private var didStartFingerStrokeForCurrentTap: Bool = false

    // 120Hz Translucent Straightedge / Ruler state
    private var straightedge = StraightedgeState()
    private var hasPositionedRulerOnce: Bool = false
    private var activeRulerSnapEdge: RulerSnapEdge = .none
    private var rulerTouches: [UITouch] = []
    private var rulerDragStartCenter: CGPoint = .zero
    private var rulerDragStartAngle: CGFloat = 0
    private var rulerTouchStartCentroid: CGPoint = .zero
    private var rulerTouchStartAngle: CGFloat = 0

    // Dissolve animations (140ms ease-out after Scribble-to-Erase lift)
    private var dissolvingGroups: [DissolvingVertices] = []

    // 120Hz hover state & graceful low-latency prediction tracking
    private var hoverState = PencilHoverState()
    private var eraserContact: CGPoint?

    var cursorState: PencilHoverState {
        guard toolSettings.activeTool == .eraser else { return hoverState }
        if let eraserContact {
            return PencilHoverState(eraserContact: eraserContact)
        }
        guard hoverState.isVisible, store?.canPreviewEraser(on: currentPage.id) == true else { return .init() }
        return hoverState
    }
    // Haptics (pre-prepared for frame-aligned tactile response)
    private let lightImpact = UIImpactFeedbackGenerator(style: .light)
    private let softImpact = UIImpactFeedbackGenerator(style: .soft)
    private let selectionFeedback = UISelectionFeedbackGenerator()

    // Gesture recognizers
    private var panGesture: UIPanGestureRecognizer!
    private var pinchGesture: UIPinchGestureRecognizer!
    private var twoFingerUndoTap: UITapGestureRecognizer!
    private var threeFingerRedoTap: UITapGestureRecognizer!
    private var singleFingerWakeTap: UITapGestureRecognizer!
    private var singleFingerDoubleTap: UITapGestureRecognizer!
    private var hoverGesture: UIHoverGestureRecognizer!

    init(
        store: NotatorStore,
        page: PageSummary
    ) {
        self.bridge = store.bridge
        self.renderer = store.renderer
        self.store = store
        let initialPages = store.activeNotebook?.pages ?? [page]
        self.pages = initialPages.isEmpty ? [page] : initialPages
        self.currentPage = page
        self.currentNotebookId = page.notebookId
        self.dockEdge = store.dockEdge
        self.lastDockEdge = store.dockEdge
        self.toolSettings = store.toolSettings
        if store.inputLoopMode == .uiUpdateLinkLowLatency, #available(iOS 18.0, *) {
            self.inputLoopMode = .uiUpdateLinkLowLatency
        } else {
            self.inputLoopMode = .metalDisplayLink
        }
        super.init(frame: .zero)
        holdSnapTimer.onHold = { [weak self] in self?.snapHeldStroke() }

        isMultipleTouchEnabled = true
        isOpaque = true
        contentMode = .redraw
        coalescedScratch.reserveCapacity(32)
        predictedScratch.reserveCapacity(16)
        estimatedScratch.reserveCapacity(32)
        panVelocitySamples.reserveCapacity(16)
        rulerTouches.reserveCapacity(2)

        rebuildPageLayouts()
        syncActivePageIndexFromCurrentPage()
        straightedge.isVisible = store.toolSettings.isRulerVisible

        configureMetalLayer()
        configureWritingStripTargetOverlay()
        configureGestures()
        configurePencilInteraction()
        if inputLoopMode == .metalDisplayLink {
            configureDisplayLink()
        }
        syncBrushToCore()

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: MetalInkCanvasUIView, _) in
            self.requestRedraw()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Layer & DisplayLink Configuration

    private func configureMetalLayer() {
        let ml = metalLayer
        ml.device = renderer?.device ?? MTLCreateSystemDefaultDevice()
        ml.pixelFormat = .bgra8Unorm
        ml.framebufferOnly = true
        ml.presentsWithTransaction = false
        configureDrawablePool()
        ml.contentsScale = UIScreen.main.scale
    }

    private func configureDrawablePool() {
        // UIUpdateLink prefetches its next drawable while the previous frame awaits presentation.
        metalLayer.maximumDrawableCount = inputLoopMode == .uiUpdateLinkLowLatency ? 3 : 2
    }

    private func configureWritingStripTargetOverlay() {
        writingStripTargetOverlay.frame = bounds
        writingStripTargetOverlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        writingStripTargetOverlay.isDrawWithFingerEnabled = toolSettings.drawWithFinger
        writingStripTargetOverlay.onDragViewDelta = { [weak self] deltaView, finished in
            guard let self else { return }
            let invZoom = 1.0 / max(self.camera.zoom, 0.01)
            let deltaPage = CGPoint(x: deltaView.x * invZoom, y: deltaView.y * invZoom)
            self.store?.applyWritingStripTargetDragDelta(deltaPage, finished: finished)
        }
        addSubview(writingStripTargetOverlay)
    }

    func updateWritingStripTargetRect(_ pageRect: CGRect?, pageId: String?) {
        writingStripTargetPageRect = pageRect
        writingStripTargetPageId = pageId
        syncWritingStripTargetOverlayFrame()
    }

    private func syncWritingStripTargetOverlayFrame() {
        guard let pageRect = writingStripTargetPageRect,
              let targetPageId = writingStripTargetPageId,
              targetPageId == currentPage.id,
              store?.isWritingStripVisible == true,
              bounds.width > 10,
              bounds.height > 10
        else {
            writingStripTargetOverlay.updateTarget(screenRect: nil, isAutoAdvanceEnabled: false)
            return
        }
        let tl = activePageToScreen(pageRect.origin)
        let br = activePageToScreen(CGPoint(x: pageRect.maxX, y: pageRect.maxY))
        let screenRect = CGRect(
            x: min(tl.x, br.x),
            y: min(tl.y, br.y),
            width: abs(br.x - tl.x),
            height: abs(br.y - tl.y)
        )
        writingStripTargetOverlay.updateTarget(
            screenRect: screenRect,
            isAutoAdvanceEnabled: store?.writingStripAutoAdvance ?? true
        )
    }

    /// Gently scrolls the main canvas only if `pageRect` is clipped outside the unobstructed viewport
    /// above the Writing Strip (no-op when the full page is already visible).
    func ensureActivePageRectVisible(_ pageRect: CGRect, animated: Bool = true) {
        guard bounds.width > 10, bounds.height > 10, !isPanning, !isPinching, activeStylusTouch == nil else {
            return
        }
        let usable = usableViewportRect()
        let margin: CGFloat = 12
        let safeUsable = usable.insetBy(dx: min(margin, usable.width * 0.1), dy: min(margin, usable.height * 0.1))
        let tl = activePageToScreen(pageRect.origin)
        let br = activePageToScreen(CGPoint(x: pageRect.maxX, y: pageRect.maxY))
        let screenRect = CGRect(x: tl.x, y: tl.y, width: br.x - tl.x, height: br.y - tl.y)

        var dx: CGFloat = 0
        if screenRect.minX < safeUsable.minX {
            dx = safeUsable.minX - screenRect.minX
        } else if screenRect.maxX > safeUsable.maxX {
            dx = safeUsable.maxX - screenRect.maxX
        }

        var dy: CGFloat = 0
        if screenRect.minY < safeUsable.minY {
            dy = safeUsable.minY - screenRect.minY
        } else if screenRect.maxY > safeUsable.maxY {
            dy = safeUsable.maxY - screenRect.maxY
        }

        guard abs(dx) > 1.0 || abs(dy) > 1.0 else { return }
        let raw = CGPoint(x: camera.offset.x + dx, y: camera.offset.y + dy)
        let targetOffset = clampedOffsetRange(for: camera.zoom).clamp(raw)
        guard hypot(targetOffset.x - camera.offset.x, targetOffset.y - camera.offset.y) > 1.0 else { return }
        animateOrApplyCamera(targetZoom: camera.zoom, targetOffset: targetOffset, animated: animated)
    }

    private func configureDisplayLink() {
        let proxy = DisplayLinkProxy()
        proxy.owner = self
        #if !targetEnvironment(simulator)
        let link = CAMetalDisplayLink(metalLayer: metalLayer)
        link.delegate = proxy
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 120, maximum: 120, preferred: 120)
        link.preferredFrameLatency = 1.0
        link.isPaused = true // Start idle (0% GPU) until first render request
        link.add(to: .main, forMode: .common)
        proxy.metalDisplayLink = link
        #else
        let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 120, maximum: 120, preferred: 120)
        link.isPaused = true // Start idle (0% GPU) until first render request
        link.add(to: .main, forMode: .common)
        proxy.displayLink = link
        #endif
        self.displayLinkProxy = proxy
    }

    /// When hosted inside `IsolatedInkCanvasHost` (`.id(store.inputLoopMode)`), SwiftUI recreates
    /// this view with a pristine `CAMetalLayer` on A/B input-loop switches so `CAMetalDisplayLink`
    /// and manual `nextDrawable()` never share a layer instance.
    var isSwappedOnInputModeChange: Bool = false

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            tearDownInputLoops()
        } else if inputLoopMode == .metalDisplayLink && displayLinkProxy == nil {
            configureDisplayLink()
        }
    }

    func tearDownInputLoops(retiringCanvas: Bool = false) {
        #if NOTATOR_PEN_PREVIEW
        penPreview?.detach()
        penPreview = nil
        #endif
        holdSnapTimer.cancel()
        if eraserContact != nil, let touch = activeStylusTouch {
            finishActiveStroke(cancelled: true, touch: touch, event: nil)
        }
        hoverState = .init()
        if store?.isBenchmarkRunning == true, store?.canvasView === self { store?.cancelBenchmark() }
        lastDisplayLinkTargetTimestamp = 0
        displayLinkProxy?.stop()
        displayLinkProxy = nil
        if #available(iOS 18.0, *), let ctrl = uiUpdateLinkBox as? UIUpdateLinkController {
            ctrl.deactivate(reusingLayer: !retiringCanvas)
        }
        uiUpdateLinkBox = nil
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { paperReveal = nil }
        if window != nil && inputLoopMode == .uiUpdateLinkLowLatency {
            if #available(iOS 18.0, *) {
                activateUIUpdateLinkIfPossible()
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = window?.screen.scale ?? UIScreen.main.scale
        metalLayer.contentsScale = scale
        let drawableW = max(1, (bounds.width * scale).rounded())
        let drawableH = max(1, (bounds.height * scale).rounded())
        if metalLayer.drawableSize.width != drawableW || metalLayer.drawableSize.height != drawableH {
            if #available(iOS 18.0, *), let ctrl = uiUpdateLinkBox as? UIUpdateLinkController {
                ctrl.drawableFetcher.discardUnused()
            }
            metalLayer.drawableSize = CGSize(width: drawableW, height: drawableH)
        }
        handleViewportGeometryChangedIfNeeded()
        store?.notebookZoom.openIfNeeded(currentNotebookId, coverID: store?.activeNotebook?.firstPageId, canvas: self)
        requestRedraw()
    }

    var visiblePageFrame: CGRect {
        let page = activePageLayout.docFrame
        return CGRect(
            origin: camera.pageToScreen(page.origin),
            size: CGSize(width: page.width * camera.zoom, height: page.height * camera.zoom)
        ).intersection(bounds)
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        handleViewportGeometryChangedIfNeeded()
    }

    // MARK: - Multi-Page Document Stack Layout & Coordinate Mapping

    func updateDocument(pages incomingPages: [PageSummary], activePage: PageSummary) {
        let resolvedPages = incomingPages.isEmpty ? [activePage] : incomingPages
        let isNotebookSwitch = (activePage.notebookId != currentNotebookId) ||
            (!currentNotebookId.isEmpty && activePage.notebookId != pages.first?.notebookId &&
             !pages.contains(where: { $0.id == activePage.id }))

        if isNotebookSwitch {
            paperReveal = nil
            stopCameraPhysics()
            lockedTileZoom = nil
            isPinching = false
            isPanFallbackPinching = false
            panTwoFingerStartDistance = 0
            hasInitializedCamera = false
            #if NOTATOR_PEN_PREVIEW
            penPreview?.end()
            #endif
            isStrokeActive = false
            pendingCommittedDirtyRect = nil
            pendingFastStampRect = nil
            pendingFastStampPageId = nil
            lassoDragMode = .none
            activeRulerSnapEdge = .none
            resetPullToAddIndicator()

            currentNotebookId = activePage.notebookId
            pages = resolvedPages
            currentPage = activePage
            rebuildPageLayouts()
            syncActivePageIndexFromCurrentPage()
            syncBrushToCore()

            if bounds.width > 10 && bounds.height > 10 {
                restoreNotebookPosition()
                hasInitializedCamera = true
                recordViewportGeometry()
            }
            renderer?.tileCache.prunePages(keeping: [activePage.id])
            renderer?.pdfTextureCache.evictAll()
            requestRedraw()
            return
        }

        // Tool changes and page navigation normally share the existing page array.
        if currentPage.id != activePage.id { paperReveal = nil }
        let layoutsChanged = resolvedPages != pages
        guard layoutsChanged || activePage != currentPage else { return }
        let prevActivePage = currentPage
        currentPage = activePage
        if layoutsChanged {
            invalidateChangedPages(resolvedPages)
            pages = resolvedPages
            rebuildPageLayouts()
        }
        syncActivePageIndexFromCurrentPage()

        if bounds.width > 10 && bounds.height > 10 {
            let metrics = computeFitMetrics(for: usableViewportRect(), viewportWidth: bounds.width)
            fitPageZoom = metrics.fitPage
            fitWidthZoom = metrics.fitWidth
        }

        if prevActivePage.paperSurface != activePage.paperSurface ||
            prevActivePage.hasPDFBackground != activePage.hasPDFBackground
        {
            syncBrushToCore()
        }

        if layoutsChanged {
            requestRedraw()
        }
    }

    private func invalidateChangedPages(_ incoming: [PageSummary]) {
        let previous = Dictionary(uniqueKeysWithValues: pages.map { ($0.id, $0) })
        for page in incoming {
            guard let old = previous[page.id] else { continue }
            let pdfChanged = old.pdfAssetId != page.pdfAssetId ||
                old.pdfPageIndex != page.pdfPageIndex ||
                old.widthPoints != page.widthPoints ||
                old.heightPoints != page.heightPoints
            if pdfChanged || old.paperSurface != page.paperSurface ||
                old.template != page.template || old.rightMarginPoints != page.rightMarginPoints {
                if page.id == currentPage.id { pendingCommittedDirtyRect = nil }
                renderer?.tileCache.invalidatePage(page.id, requiresImmediateRefresh: old.paperSurface != page.paperSurface)
                if pdfChanged {
                    renderer?.pdfTextureCache.invalidatePage(page.id)
                }
            }
        }
    }

    private func rebuildPageLayouts() {
        let list = pages.isEmpty ? [currentPage] : pages
        let maxW = list.reduce(CGFloat(100)) { max($0, CGFloat($1.canvasWidthPoints)) }
        var layouts: [PageLayoutFrame] = []
        layouts.reserveCapacity(list.count)
        var cursorY: CGFloat = 0
        for (idx, p) in list.enumerated() {
            let w = CGFloat(max(p.canvasWidthPoints, 100))
            let h = CGFloat(max(p.heightPoints, 100))
            let x = (maxW - w) * 0.5
            layouts.append(
                PageLayoutFrame(
                    page: p,
                    docFrame: CGRect(x: x, y: cursorY, width: w, height: h),
                    index: idx
                )
            )
            cursorY += h
            if idx + 1 < list.count {
                cursorY += Self.pageGap
            }
        }
        pageLayouts = layouts
        docSize = CGSize(width: maxW, height: max(cursorY, 100))
    }

    private func syncActivePageIndexFromCurrentPage() {
        let index = currentPage.pageIndex
        if pageLayouts.indices.contains(index), pageLayouts[index].page.id == currentPage.id {
            activePageIndexInStack = index
        } else if let idx = pageLayouts.firstIndex(where: { $0.page.id == currentPage.id }) {
            activePageIndexInStack = idx
        } else {
            activePageIndexInStack = min(max(activePageIndexInStack, 0), max(pageLayouts.count - 1, 0))
        }
    }

    private var activePageLayout: PageLayoutFrame {
        if pageLayouts.indices.contains(activePageIndexInStack),
           pageLayouts[activePageIndexInStack].page.id == currentPage.id
        {
            return pageLayouts[activePageIndexInStack]
        }
        if let found = pageLayouts.first(where: { $0.page.id == currentPage.id }) {
            return found
        }
        if let first = pageLayouts.first {
            return first
        }
        return PageLayoutFrame(
            page: currentPage,
            docFrame: CGRect(
                x: 0,
                y: 0,
                width: CGFloat(max(currentPage.canvasWidthPoints, 100)),
                height: CGFloat(max(currentPage.heightPoints, 100))
            ),
            index: 0
        )
    }

    @inline(__always)
    private func screenToActivePage(_ viewPt: CGPoint) -> CGPoint {
        let docPt = camera.screenToPage(viewPt)
        let origin = activePageLayout.docFrame.origin
        return CGPoint(x: docPt.x - origin.x, y: docPt.y - origin.y)
    }

    @inline(__always)
    private func activePageToScreen(_ pagePt: CGPoint) -> CGPoint {
        let origin = activePageLayout.docFrame.origin
        return camera.pageToScreen(CGPoint(x: pagePt.x + origin.x, y: pagePt.y + origin.y))
    }

    private func hitTestPageLayout(forDocPoint docPt: CGPoint) -> PageLayoutFrame? {
        guard !pageLayouts.isEmpty else { return nil }
        let candidate = pageLayouts.firstPageEnding(atOrAfter: docPt.y)
        if candidate < pageLayouts.endIndex, pageLayouts[candidate].docFrame.contains(docPt) {
            return pageLayouts[candidate]
        }
        // Nearest page by clamped Euclidean distance when touching in the gap or margin
        var best = pageLayouts[0]
        var bestDistSq = CGFloat.greatestFiniteMagnitude
        for layout in pageLayouts {
            let f = layout.docFrame
            let cx = min(max(docPt.x, f.minX), f.maxX)
            let cy = min(max(docPt.y, f.minY), f.maxY)
            let dx = docPt.x - cx
            let dy = docPt.y - cy
            let dSq = dx * dx + dy * dy
            if dSq < bestDistSq {
                bestDistSq = dSq
                best = layout
            }
        }
        return best
    }

    private func syncActivePageForViewportCenter(deferPageOpen: Bool = false) {
        guard activeStylusTouch == nil, !isStrokeActive, lassoDragMode == .none, programmaticScrollTargetPage == nil else {
            return
        }
        guard pageLayouts.count > 1, bounds.height > 10 else { return }

        let centerDocY = camera.screenToPage(CGPoint(x: bounds.midX, y: bounds.midY)).y
        guard let targetIndex = pageLayouts.nearestPageIndex(toY: centerDocY),
              targetIndex != activePageIndexInStack else { return }
        activePageIndexInStack = targetIndex
        currentPage = pageLayouts[targetIndex].page
        let metrics = computeFitMetrics(for: usableViewportRect(), viewportWidth: bounds.width)
        fitPageZoom = metrics.fitPage
        fitWidthZoom = metrics.fitWidth
        if deferPageOpen || isCameraMoving {
            // Avoid synchronous SQLite reads or thumbnail invalidation mid-scroll; commit once settled.
            store?.updateVisiblePageIndexDuringScroll(index: targetIndex)
        } else {
            store?.syncActivePageFromScroll(index: targetIndex)
        }
    }

    // MARK: - Demand-Driven Rendering & Public Store Contract

    var activeFrameLoopLabel: String {
        if inputLoopMode == .uiUpdateLinkLowLatency {
            if #available(iOS 18.0, *) {
                #if targetEnvironment(simulator)
                return "UIUpdateLink (Simulator — no HW low-latency)"
                #else
                return "UIUpdateLink (low latency requested, \(metalLayer.maximumDrawableCount) drawables)"
                #endif
            }
        }
        #if targetEnvironment(simulator)
        return "CADisplayLink (Simulator fallback)"
        #else
        return "CAMetalDisplayLink (latency 1.0, 2 drawables)"
        #endif
    }

    private var isDisplayLoopIdle: Bool {
        if inputLoopMode == .uiUpdateLinkLowLatency {
            if #available(iOS 18.0, *), let ctrl = uiUpdateLinkBox as? UIUpdateLinkController {
                return ctrl.isIdle
            }
        }
        return displayLinkProxy?.isPaused ?? true
    }

    func setInputLoopMode(_ mode: CanvasInputLoopMode) {
        let effectiveMode: CanvasInputLoopMode = if mode == .uiUpdateLinkLowLatency, #available(iOS 18.0, *) {
            .uiUpdateLinkLowLatency
        } else {
            .metalDisplayLink
        }
        guard effectiveMode != inputLoopMode else { return }
        inputLoopMode = effectiveMode

        if effectiveMode == .uiUpdateLinkLowLatency {
            // Invalidate and detach CAMetalDisplayLink completely; QuartzCore forbids calling
            // `CAMetalLayer.nextDrawable()` while a CAMetalDisplayLink is bound to the layer.
            displayLinkProxy?.stop()
            displayLinkProxy = nil
            configureDrawablePool()
            if #available(iOS 18.0, *) {
                activateUIUpdateLinkIfPossible()
            }
        } else {
            if #available(iOS 18.0, *), let ctrl = uiUpdateLinkBox as? UIUpdateLinkController {
                ctrl.deactivate(reusingLayer: true)
            }
            uiUpdateLinkBox = nil
            configureDrawablePool()
            if displayLinkProxy == nil {
                configureDisplayLink()
            }
            if needsRender || shouldStayAwakeForDisplayLoop() {
                displayLinkProxy?.isPaused = false
            }
        }
        requestRedraw()
    }

    @available(iOS 18.0, *)
    private func activateUIUpdateLinkIfPossible() {
        displayLinkProxy?.stop()
        displayLinkProxy = nil
        guard window != nil else { return }
        #if NOTATOR_PEN_PREVIEW
        if penPreview == nil, let renderer, traitCollection.userInterfaceIdiom == .pad, store?.isScratchPaper != true {
            penPreview = PenTipPreview(canvas: self, renderer: renderer)
        }
        #endif
        let ctrl: UIUpdateLinkController
        if let existing = uiUpdateLinkBox as? UIUpdateLinkController {
            ctrl = existing
        } else {
            ctrl = UIUpdateLinkController(view: self)
            uiUpdateLinkBox = ctrl
        }
        ctrl.activate()
        if needsRender || shouldStayAwakeForDisplayLoop() {
            ctrl.requestUpdate()
        }
    }

    func attachPencilLatencyRecorder(_ recorder: PencilLatencyRecorder?) {
        #if NOTATOR_PEN_PREVIEW
        // An armed command retains the callback for its original recording.
        if pencilLatencyRecorder !== recorder { penPreview?.finishDispatch() }
        #endif
        pendingPencilLatencyBatch.reset()
        pencilLatencyRecorder = recorder
        if let recorder {
            if !isBenchmarkActive {
                renderer?.onFramePresented = recorder.makePresentedCallback
                renderer?.onPencilGPUCompleted = recorder.makeGPUCallback
            }
        } else if !isBenchmarkActive {
            renderer?.onFramePresented = nil
            renderer?.onPencilGPUCompleted = nil
        }
    }

    func setBenchmarkActive(_ active: Bool) {
        isBenchmarkActive = active
        if active {
            benchmarkDrawableMisses = 0
            requestRedraw()
        }
    }

    func requestRedraw() {
        needsRender = true
        lastRenderRequestTime = CACurrentMediaTime()
        if inputLoopMode == .uiUpdateLinkLowLatency {
            if #available(iOS 18.0, *), let ctrl = uiUpdateLinkBox as? UIUpdateLinkController {
                ctrl.requestUpdate()
            }
            return
        }
        if displayLinkProxy?.isPaused == true {
            lastDisplayLinkTargetTimestamp = 0
            displayLinkProxy?.isPaused = false
        }
    }

    func invalidateDirtyRect(
        _ rect: NotatorRect,
        pageId: String? = nil,
        requiresImmediateRefresh: Bool = false
    ) {
        flushPendingFastStampToInvalidation()
        let targetPageId = pageId ?? currentPage.id
        if !rect.isEmpty {
            renderer?.tileCache.invalidate(
                pageId: targetPageId,
                dirtyPageRect: rect.cgRect.insetBy(dx: -8, dy: -8),
                requiresImmediateRefresh: requiresImmediateRefresh
            )
        }
        requestRedraw()
    }

    func commitStrokeDirtyRect(_ rect: NotatorRect, canFastStamp: Bool, pageId: String? = nil) {
        guard !rect.isEmpty else {
            requestRedraw()
            return
        }
        let targetPageId = pageId ?? currentPage.id
        if canFastStamp && pendingFastStampRect == nil {
            pendingFastStampRect = rect.cgRect
            pendingFastStampPageId = targetPageId
            requestRedraw()
        } else {
            invalidateDirtyRect(rect, pageId: targetPageId, requiresImmediateRefresh: true)
        }
    }

    private func flushPendingFastStampToInvalidation() {
        if let pending = pendingFastStampRect {
            let targetPageId = pendingFastStampPageId ?? currentPage.id
            pendingFastStampRect = nil
            pendingFastStampPageId = nil
            renderer?.tileCache.invalidate(
                pageId: targetPageId,
                dirtyPageRect: pending.insetBy(dx: -8, dy: -8),
                requiresImmediateRefresh: true
            )
        }
    }

    /// Tracks whether an active stroke is in progress (real stylus or benchmark).
    /// While active, delayed committed-stroke tile invalidations are coalesced into
    /// `pendingCommittedDirtyRect` and flushed on pen lift/cancel to keep mid-stroke
    /// tile rasterization at 0.
    func setStrokeActive(_ active: Bool) {
        isStrokeActive = active
        if !active {
            flushPendingCommittedDirtyRect()
            handleViewportGeometryChangedIfNeeded()
        }
    }

    func handleCommittedDirtyRect(_ rect: NotatorRect, deferIfStrokeActive: Bool = true) {
        guard !rect.isEmpty else {
            requestRedraw()
            return
        }
        if deferIfStrokeActive && isStrokeActive {
            let cg = rect.cgRect
            if let existing = pendingCommittedDirtyRect {
                pendingCommittedDirtyRect = existing.union(cg)
            } else {
                pendingCommittedDirtyRect = cg
            }
            requestRedraw()
        } else {
            invalidateDirtyRect(rect)
        }
    }

    func flushPendingCommittedDirtyRect() {
        guard let pending = pendingCommittedDirtyRect else { return }
        pendingCommittedDirtyRect = nil
        guard !pending.isNull && !pending.isEmpty else { return }
        renderer?.tileCache.invalidate(
            pageId: currentPage.id,
            dirtyPageRect: pending.insetBy(dx: -8, dy: -8)
        )
        requestRedraw()
    }

    func invalidateAllTiles(pageId: String? = nil) {
        if let pageId {
            if pageId == pendingFastStampPageId {
                pendingFastStampRect = nil
                pendingFastStampPageId = nil
            }
            if pageId == currentPage.id {
                pendingCommittedDirtyRect = nil
            }
            renderer?.tileCache.invalidatePage(pageId)
        } else {
            pendingFastStampRect = nil
            pendingFastStampPageId = nil
            pendingCommittedDirtyRect = nil
            if pageLayouts.isEmpty {
                renderer?.tileCache.invalidatePage(currentPage.id)
            } else {
                for layout in pageLayouts {
                    renderer?.tileCache.invalidatePage(layout.page.id)
                }
            }
        }
        requestRedraw()
    }

    func scrollToPage(at index: Int, animated: Bool = true) {
        if let storePages = store?.activeNotebook?.pages, !storePages.isEmpty, storePages != pages {
            pages = storePages
            rebuildPageLayouts()
        }
        guard pageLayouts.indices.contains(index) else { return }
        let layout = pageLayouts[index]
        currentPage = layout.page
        activePageIndexInStack = index

        guard bounds.width > 10, bounds.height > 10 else {
            requestRedraw()
            return
        }

        let usable = usableViewportRect()
        let metrics = computeFitMetrics(for: usable, viewportWidth: bounds.width)
        fitPageZoom = metrics.fitPage
        fitWidthZoom = metrics.fitWidth

        let targetZoom = min(max(camera.zoom, minAllowedZoom), maxAllowedZoom)
        let scaledH = layout.docFrame.height * targetZoom
        let targetTopY = scaledH <= usable.height
            ? usable.minY + (usable.height - scaledH) * 0.5
            : usable.minY
        // Keep the reading column where possible when jumping between different paper widths.
        let leading = -layout.docFrame.minX * targetZoom
        let trailing = bounds.width - layout.docFrame.maxX * targetZoom
        let raw = CGPoint(
            x: min(max(camera.offset.x, min(leading, trailing)), max(leading, trailing)),
            y: targetTopY - layout.docFrame.minY * targetZoom
        )
        let targetOffset = clampedOffsetRange(for: targetZoom).clamp(raw)
        programmaticScrollTargetPage = animated ? index : nil
        animateOrApplyCamera(targetZoom: targetZoom, targetOffset: targetOffset, animated: animated)
        if !isCameraPhysicsActive {
            programmaticScrollTargetPage = nil
        }
    }

    func revealRightMargin(addedWidth: CGFloat) {
        guard bounds.width > 10, bounds.height > 10 else { return }
        stopCameraPhysics()
        let usable = usableViewportRect()
        let zoom = min(camera.zoom, usable.width / (addedWidth + 80))
        let offset = CGPoint(
            x: usable.maxX - activePageLayout.docFrame.maxX * zoom,
            y: usable.midY - (usable.midY - camera.offset.y) * zoom / camera.zoom
        )
        animateOrApplyCamera(
            targetZoom: zoom,
            targetOffset: clampedOffsetRange(for: zoom).clamp(offset),
            animated: window != nil && !UIAccessibility.isReduceMotionEnabled
        )
    }

    var activePageScreenFrame: CGRect {
        CGRect(origin: activePageToScreen(.zero), size: CGSize(
            width: CGFloat(currentPage.canvasWidthPoints) * camera.zoom,
            height: CGFloat(currentPage.heightPoints) * camera.zoom
        ))
    }

    func viewportCenterInActivePage() -> CGPoint {
        let usable = usableViewportRect()
        let localPt = screenToActivePage(CGPoint(x: usable.midX, y: usable.midY))
        let maxW = max(CGFloat(currentPage.canvasWidthPoints) - 16, 16)
        let maxH = max(CGFloat(currentPage.heightPoints) - 16, 16)
        return CGPoint(
            x: min(max(localPt.x, 16), maxW),
            y: min(max(localPt.y, 16), maxH)
        )
    }

    func updateRulerVisibility(_ visible: Bool) {
        let wasVisible = straightedge.isVisible
        straightedge.isVisible = visible
        if visible && (!hasPositionedRulerOnce || straightedge.center == .zero) && bounds.width > 10 && bounds.height > 10 {
            let usable = usableViewportRect()
            straightedge.center = CGPoint(x: usable.midX, y: usable.midY)
            straightedge.length = min(max(bounds.width * 0.72, 420), 820)
            straightedge.angle = 0
            straightedge.isSnappedToDetent = true
            hasPositionedRulerOnce = true
        }
        if !visible {
            activeRulerSnapEdge = .none
            rulerTouches.removeAll(keepingCapacity: true)
        }
        if wasVisible != visible || visible {
            requestRedraw()
        }
    }

    func refreshLassoBoundsOverlay() {
        notifyLassoBounds()
        requestRedraw()
    }

    func resetZoomToFit(animated: Bool = true) {
        fitPageToViewport(animated: animated, persistPreference: true)
    }

    func fitToWidth(animated: Bool = true, focusViewPoint: CGPoint? = nil) {
        fitToWidth(animated: animated, focusViewPoint: focusViewPoint, persistPreference: true)
    }

    private func applyPreferredFitMode(animated: Bool) {
        if store?.preferredFitMode == .fitWidth {
            fitToWidth(animated: animated, focusViewPoint: nil, persistPreference: false)
        } else {
            fitPageToViewport(animated: animated, persistPreference: false)
        }
    }

    func position(in notebookID: String) -> NotebookPosition? {
        guard notebookID == currentNotebookId, hasInitializedCamera, fitPageZoom > 0 else { return nil }
        let usable = usableViewportRect()
        let fitsPage = writingStripReservedBottomHeight > 0.5
            ? abs(camera.zoom - fitPageZoom) < max(0.02 * fitPageZoom, 0.015)
            : camera.zoom == fitPageZoom
        return NotebookPosition(
            pageID: currentPage.id,
            pageCenter: screenToActivePage(CGPoint(x: usable.midX, y: usable.midY)),
            relativeZoom: fitsPage ? 1.0 : camera.zoom / fullViewportFitZoom,
            fitsPage: fitsPage
        )
    }

    private var fullViewportFitZoom: CGFloat {
        guard writingStripReservedBottomHeight > 0.5 else { return fitPageZoom }
        return computeFitMetrics(for: usableViewportRect(excludingWritingStrip: true), viewportWidth: bounds.width).fitPage
    }

    private func restoreNotebookPosition() {
        guard let position = store?.position(for: currentNotebookId),
              position.pageID == currentPage.id, position.relativeZoom.isFinite,
              position.pageCenter.x.isFinite, position.pageCenter.y.isFinite else {
            applyPreferredFitMode(animated: false)
            return
        }
        let usable = usableViewportRect()
        let metrics = computeFitMetrics(for: usable, viewportWidth: bounds.width)
        fitPageZoom = metrics.fitPage
        fitWidthZoom = metrics.fitWidth
        let fitsPage = position.fitsPage ?? (position.relativeZoom == 1)
        let savedZoom = fitsPage ? fitPageZoom : position.relativeZoom * fullViewportFitZoom
        let zoom = min(max(savedZoom, minAllowedZoom), maxAllowedZoom)
        let origin = activePageLayout.docFrame.origin
        let offset = CGPoint(
            x: usable.midX - (origin.x + position.pageCenter.x) * zoom,
            y: usable.midY - (origin.y + position.pageCenter.y) * zoom
        )
        animateOrApplyCamera(targetZoom: zoom, targetOffset: clampedOffsetRange(for: zoom).clamp(offset), animated: false)
    }

    func fitToWidth(animated: Bool, focusViewPoint: CGPoint?, persistPreference: Bool) {
        if persistPreference {
            store?.setPreferredFitMode(.fitWidth)
        }
        guard bounds.width > 10, bounds.height > 10 else { return }
        let usable = usableViewportRect()
        let metrics = computeFitMetrics(for: usable, viewportWidth: bounds.width)
        fitPageZoom = metrics.fitPage
        fitWidthZoom = metrics.fitWidth

        let layout = activePageLayout
        let targetZoom = min(max(fitWidthZoom, minAllowedZoom), maxAllowedZoom)
        let scaledW = layout.docFrame.width * targetZoom
        let scaledH = layout.docFrame.height * targetZoom
        let flushX = (bounds.width - scaledW) * 0.5 - layout.docFrame.minX * targetZoom
        let targetOffset: CGPoint
        if let focus = focusViewPoint {
            let docPt = camera.screenToPage(focus)
            let raw = CGPoint(
                x: flushX,
                y: focus.y - docPt.y * targetZoom
            )
            targetOffset = clampedOffsetRange(for: targetZoom).clamp(raw)
        } else {
            let pageTopY = scaledH <= usable.height
                ? usable.minY + (usable.height - scaledH) * 0.5
                : usable.minY
            let raw = CGPoint(
                x: flushX,
                y: pageTopY - layout.docFrame.minY * targetZoom
            )
            targetOffset = clampedOffsetRange(for: targetZoom).clamp(raw)
        }

        animateOrApplyCamera(targetZoom: targetZoom, targetOffset: targetOffset, animated: animated)
    }

    private var minAllowedZoom: CGFloat {
        max(fitPageZoom * CanvasCamera.minZoom, 0.05)
    }

    private var maxAllowedZoom: CGFloat {
        let normal = max(fitPageZoom * CanvasCamera.maxZoom, fitWidthZoom * 3.5)
        guard currentPage.rightMarginPoints > 0 else { return normal }
        // A growing sheet should never force small handwriting to stay zoomed out.
        return max(normal, bounds.width / CGFloat(max(currentPage.widthPoints, 100)) * 3.5)
    }

    func usableViewportRect(excludingWritingStrip: Bool) -> CGRect {
        usableViewportRect(
            size: nil,
            safeArea: nil,
            dockEdge: nil,
            writingStripBottomInset: excludingWritingStrip ? 0 : writingStripReservedBottomHeight
        )
    }

    private func usableViewportRect(
        size: CGSize? = nil,
        safeArea: UIEdgeInsets? = nil,
        dockEdge: DockEdge? = nil,
        writingStripBottomInset: CGFloat? = nil
    ) -> CGRect {
        let viewSize = size ?? bounds.size
        if store?.isScratchPaper == true {
            return CGRect(origin: .zero, size: viewSize).insetBy(dx: 10, dy: 10)
        }
        let sa = safeArea ?? safeAreaInsets
        let edge = dockEdge ?? self.dockEdge
        let stripBottom = max(writingStripBottomInset ?? self.writingStripReservedBottomHeight, 0)
        let deskMargin: CGFloat = 24
        let chromeInset = NotatorTokens.Layout.chromeInset
        let topPill = NotatorTokens.Layout.topPillHeight
        let dockHeight = NotatorTokens.Layout.penDockHeight

        var top = sa.top + chromeInset + topPill + 20
        var bottom = max(sa.bottom + deskMargin, deskMargin) + stripBottom
        var left = max(sa.left + deskMargin, deskMargin)
        var right = max(sa.right + deskMargin, deskMargin)

        let sideDockAllowance = chromeInset + dockHeight + 16
        switch edge {
        case .bottom:
            bottom = sa.bottom + chromeInset + dockHeight + 20 + stripBottom
        case .top:
            top = sa.top + DockPlacement.topInset(width: viewSize.width - sa.left - sa.right) + dockHeight + 20
        case .floating:
            break
        case .left:
            left = max(sa.left, 0) + sideDockAllowance
        case .right:
            right = max(sa.right, 0) + sideDockAllowance
        }

        let w = max(viewSize.width - left - right, 100)
        let h = max(viewSize.height - top - bottom, 100)
        return CGRect(x: left, y: top, width: w, height: h)
    }

    private func computeFitMetrics(
        for usable: CGRect,
        viewportWidth: CGFloat? = nil
    ) -> (fitPage: CGFloat, fitWidth: CGFloat) {
        let pageW = CGFloat(max(currentPage.canvasWidthPoints, 100))
        let pageH = CGFloat(max(currentPage.heightPoints, 100))
        let fullW = max(viewportWidth ?? bounds.width, usable.width)
        let fitPage = min(usable.width / pageW, usable.height / pageH)
        let fitWidth = fullW / pageW
        return (fitPage, fitWidth)
    }

    private func centeredOffset(for zoom: CGFloat, in usable: CGRect) -> CGPoint {
        let layout = activePageLayout
        let scaledW = layout.docFrame.width * zoom
        let scaledH = layout.docFrame.height * zoom
        let raw = CGPoint(
            x: usable.minX + (usable.width - scaledW) * 0.5 - layout.docFrame.minX * zoom,
            y: usable.minY + (usable.height - scaledH) * 0.5 - layout.docFrame.minY * zoom
        )
        return clampedOffsetRange(for: zoom).clamp(raw)
    }

    func fitPageToViewport(animated: Bool = false, persistPreference: Bool = false) {
        if persistPreference {
            store?.setPreferredFitMode(.fitPage)
        }
        guard bounds.width > 10, bounds.height > 10 else { return }
        let usable = usableViewportRect()
        let metrics = computeFitMetrics(for: usable, viewportWidth: bounds.width)
        fitPageZoom = metrics.fitPage
        fitWidthZoom = metrics.fitWidth
        let targetZoom = fitPageZoom
        let targetOffset = centeredOffset(for: targetZoom, in: usable)
        animateOrApplyCamera(targetZoom: targetZoom, targetOffset: targetOffset, animated: animated)
    }

    private func animateOrApplyCamera(
        targetZoom: CGFloat,
        targetOffset: CGPoint,
        animated: Bool,
        initialOffsetVelocity: CGPoint = .zero
    ) {
        let zoomNeedsAnim = abs(camera.zoom - targetZoom) > 0.001
        let xNeedsAnim = abs(camera.offset.x - targetOffset.x) > 0.25 || abs(initialOffsetVelocity.x) > 12.0
        let yNeedsAnim = abs(camera.offset.y - targetOffset.y) > 0.25 || abs(initialOffsetVelocity.y) > 12.0
        let shouldAnimate = animated && !UIAccessibility.isReduceMotionEnabled &&
            (zoomNeedsAnim || xNeedsAnim || yNeedsAnim)

        if shouldAnimate {
            if zoomNeedsAnim {
                lockedTileZoom = lockedTileZoom ?? camera.zoom
                store?.isZoomInteracting = true
                zoomMotion = .springing(target: targetZoom, velocity: 0)
            } else {
                camera.zoom = targetZoom
                zoomMotion = .idle
            }
            xMotion = xNeedsAnim
                ? .springing(target: targetOffset.x, velocity: initialOffsetVelocity.x, omega: Self.settleSpringOmega)
                : .idle
            if !xNeedsAnim { camera.offset.x = targetOffset.x }
            yMotion = yNeedsAnim
                ? .springing(target: targetOffset.y, velocity: initialOffsetVelocity.y, omega: Self.settleSpringOmega)
                : .idle
            if !yNeedsAnim { camera.offset.y = targetOffset.y }
            lastPhysicsTimestamp = 0
            requestRedraw()
        } else {
            xMotion = .idle
            yMotion = .idle
            zoomMotion = .idle
            lockedTileZoom = nil
            camera.zoom = targetZoom
            camera.offset = targetOffset
            rawPinchZoom = targetZoom
            rawCameraOffset = targetOffset
            store?.isZoomInteracting = false
            syncZoomToStore(quantizedOnly: false)
            if hasInitializedCamera {
                store?.rememberCanvasPosition()
            }
            if bridge.lassoSelectedCount() > 0 {
                notifyLassoBounds()
            }
            requestRedraw()
        }
    }

    private func recordViewportGeometry() {
        lastLayoutSize = bounds.size
        lastSafeAreaInsets = safeAreaInsets
        lastDockEdge = dockEdge
        lastWritingStripReservedBottomHeight = writingStripReservedBottomHeight
    }

    private func handleViewportGeometryChangedIfNeeded() {
        guard bounds.width > 10, bounds.height > 10 else { return }

        if !hasInitializedCamera {
            restoreNotebookPosition()
            hasInitializedCamera = true
            recordViewportGeometry()
            if straightedge.isVisible && !hasPositionedRulerOnce {
                updateRulerVisibility(true)
            }
            store?.triggerLaunchBenchmarkIfRequested()
            return
        }

        let geometryChanged = bounds.size != lastLayoutSize ||
            safeAreaInsets != lastSafeAreaInsets ||
            dockEdge != lastDockEdge ||
            abs(writingStripReservedBottomHeight - lastWritingStripReservedBottomHeight) > 0.5
        guard geometryChanged else { return }
        guard activeStylusTouch == nil && !isStrokeActive && !isPanning && !isAnyPinching else { return }

        let oldUsable = usableViewportRect(
            size: lastLayoutSize.width > 10 ? lastLayoutSize : bounds.size,
            safeArea: lastSafeAreaInsets,
            dockEdge: lastDockEdge,
            writingStripBottomInset: lastWritingStripReservedBottomHeight
        )
        let previousFit = computeFitMetrics(for: oldUsable, viewportWidth: lastLayoutSize.width)
        let wasAtFitPage = abs(camera.zoom - previousFit.fitPage) < max(0.02 * previousFit.fitPage, 0.015)
        let wasAtFitWidth = !wasAtFitPage &&
            abs(camera.zoom - previousFit.fitWidth) < max(0.02 * previousFit.fitWidth, 0.015)

        recordViewportGeometry()

        let newUsable = usableViewportRect()
        let newMetrics = computeFitMetrics(for: newUsable, viewportWidth: bounds.width)
        fitPageZoom = newMetrics.fitPage
        fitWidthZoom = newMetrics.fitWidth

        stopCameraPhysics()
        lockedTileZoom = nil

        if wasAtFitPage {
            camera.zoom = fitPageZoom
            camera.offset = centeredOffset(for: fitPageZoom, in: newUsable)
        } else if wasAtFitWidth {
            let oldCenter = CGPoint(x: oldUsable.midX, y: oldUsable.midY)
            let centerDoc = camera.screenToPage(oldCenter)
            let layout = activePageLayout
            camera.zoom = min(max(fitWidthZoom, minAllowedZoom), maxAllowedZoom)
            let scaledW = layout.docFrame.width * camera.zoom
            let anchored = CGPoint(
                x: (bounds.width - scaledW) * 0.5 - layout.docFrame.minX * camera.zoom,
                y: newUsable.midY - centerDoc.y * camera.zoom
            )
            camera.offset = clampedOffsetRange(for: camera.zoom).clamp(anchored)
        } else {
            let oldCenter = CGPoint(x: oldUsable.midX, y: oldUsable.midY)
            let centerDoc = camera.screenToPage(oldCenter)
            camera.zoom = min(max(camera.zoom, minAllowedZoom), maxAllowedZoom)
            let newCenter = CGPoint(x: newUsable.midX, y: newUsable.midY)
            let anchored = CGPoint(
                x: newCenter.x - centerDoc.x * camera.zoom,
                y: newCenter.y - centerDoc.y * camera.zoom
            )
            camera.offset = clampedOffsetRange(for: camera.zoom).clamp(anchored)
        }

        if straightedge.isVisible {
            straightedge.center = clampRulerCenter(straightedge.center)
        }

        rawPinchZoom = camera.zoom
        rawCameraOffset = camera.offset
        syncZoomToStore(quantizedOnly: false)
        if bridge.lassoSelectedCount() > 0 {
            notifyLassoBounds()
        }
        requestRedraw()
    }

    private func stopCameraPhysics() {
        programmaticScrollTargetPage = nil
        guard isCameraPhysicsActive else { return }
        xMotion = .idle
        yMotion = .idle
        zoomMotion = .idle
        lastPhysicsTimestamp = 0
        if lockedTileZoom != nil && !isAnyPinching {
            lockedTileZoom = nil
            requestRedraw()
        }
        if !isAnyPinching {
            store?.isZoomInteracting = false
        }
    }

    private func finishCameraSettle() {
        programmaticScrollTargetPage = nil
        let hadLockedZoom = lockedTileZoom != nil
        lockedTileZoom = nil
        store?.isZoomInteracting = false
        rawPinchZoom = camera.zoom
        rawCameraOffset = camera.offset
        syncZoomToStore(quantizedOnly: false)
        Task { [weak self] in
            guard let self, let store, store.canvasView === self, !isCameraMoving, !isStrokeActive else { return }
            store.commitActivePageOpenIfNeeded()
            store.rememberCanvasPosition()
        }
        if bridge.lassoSelectedCount() > 0 {
            notifyLassoBounds()
        }
        if hadLockedZoom || currentPage.hasPDFBackground {
            // Re-rasterize crisp high-DPI LOD tiles / trigger Tier 2 PDF detail upgrade once settled.
            needsRender = true
        }
    }

    private func syncZoomToStore(quantizedOnly: Bool) {
        let rel = camera.zoom / max(fitPageZoom, 0.01)
        let pct = Int(round(rel * 100))
        let now = CACurrentMediaTime()
        // The Metal camera updates every frame. The zoom label can update at 30 Hz.
        guard !quantizedOnly ||
                (pct != lastSyncedZoomPercent && now - lastZoomLabelUpdate >= 1.0 / 30.0)
        else { return }
        lastZoomLabelUpdate = now
        lastSyncedZoomPercent = pct
        if store?.currentRelativeZoom != rel {
            store?.currentRelativeZoom = rel
        }
    }

    private func clampedOffsetRange(for zoom: CGFloat) -> OffsetBounds {
        let u = usableViewportRect()
        let vw = max(bounds.width, 1)
        let scaledW = docSize.width * zoom
        let scaledH = docSize.height * zoom

        let minX: CGFloat
        let maxX: CGFloat
        if scaledW <= u.width {
            let cx = u.minX + (u.width - scaledW) * 0.5
            minX = cx
            maxX = cx
        } else if scaledW <= vw + 0.5 {
            // Fit Width (and near-Fit-Width): page borders stay flush/centered against iPad edges with zero horizontal wobble.
            let cx = (vw - scaledW) * 0.5
            minX = cx
            maxX = cx
        } else {
            minX = vw - scaledW
            maxX = 0
        }

        let firstPageH = (pageLayouts.first?.docFrame.height ?? CGFloat(currentPage.heightPoints)) * zoom
        let lastPageH = (pageLayouts.last?.docFrame.height ?? CGFloat(currentPage.heightPoints)) * zoom
        let topPad = max(0, (u.height - firstPageH) * 0.5)
        let bottomPad = max(0, (u.height - lastPageH) * 0.5)

        let minY: CGFloat
        let maxY: CGFloat
        if scaledH <= u.height {
            let cy = u.minY + (u.height - scaledH) * 0.5
            minY = cy
            maxY = cy
        } else {
            maxY = u.minY + topPad
            minY = u.maxY - bottomPad - scaledH
        }

        return OffsetBounds(minX: minX, maxX: maxX, minY: minY, maxY: maxY)
    }

    private func rubberBandOffset(_ raw: CGPoint, in range: OffsetBounds) -> CGPoint {
        let dimX = max(bounds.width * 0.55, 220)
        let dimY = max(bounds.height * 0.55, 220)

        let x: CGFloat
        if raw.x < range.minX {
            x = range.minX - NotatorTokens.Motion.rubberband(offset: range.minX - raw.x, dimension: dimX, c: 0.48)
        } else if raw.x > range.maxX {
            x = range.maxX + NotatorTokens.Motion.rubberband(offset: raw.x - range.maxX, dimension: dimX, c: 0.48)
        } else {
            x = raw.x
        }

        let y: CGFloat
        if raw.y < range.minY {
            y = range.minY - NotatorTokens.Motion.rubberband(offset: range.minY - raw.y, dimension: dimY, c: 0.48)
        } else if raw.y > range.maxY {
            y = range.maxY + NotatorTokens.Motion.rubberband(offset: raw.y - range.maxY, dimension: dimY, c: 0.48)
        } else {
            y = raw.y
        }

        return CGPoint(x: x, y: y)
    }

    private func rubberBandZoom(_ raw: CGFloat) -> CGFloat {
        let minZ = minAllowedZoom
        let maxZ = maxAllowedZoom
        if raw < minZ {
            let over = log(max(minZ / max(raw, 0.01), 1.0))
            let damped = NotatorTokens.Motion.rubberband(offset: over, dimension: 0.9, c: 0.35)
            return minZ * exp(-damped)
        } else if raw > maxZ {
            let over = log(max(raw / maxZ, 1.0))
            let damped = NotatorTokens.Motion.rubberband(offset: over, dimension: 0.9, c: 0.35)
            return maxZ * exp(damped)
        }
        return raw
    }

    private static func stepCriticallyDampedSpring(
        value: inout CGFloat,
        velocity: inout CGFloat,
        target: CGFloat,
        omega: CGFloat,
        dt: CGFloat
    ) {
        let x0 = value - target
        let expTerm = exp(-omega * dt)
        let c = velocity + omega * x0
        value = target + (x0 + c * dt) * expTerm
        velocity = (velocity - omega * c * dt) * expTerm
    }

    private static func initialAxisMotion(
        position: CGFloat,
        velocity: CGFloat,
        minBound: CGFloat,
        maxBound: CGFloat
    ) -> AxisMotion {
        let tol: CGFloat = 0.25
        if position < minBound - tol {
            // If flicking strongly inward enough to clear the boundary, let momentum glide into the page.
            if velocity > 80.0 && (maxBound - minBound) > 1.0 &&
                (position + velocity / scrollDecelK) > minBound
            {
                return .decelerating(velocity: velocity)
            }
            let vHand = max(min(velocity * 0.50, 2200), -2200)
            return .springing(target: minBound, velocity: vHand, omega: edgeBounceOmega)
        }
        if position > maxBound + tol {
            if velocity < -80.0 && (maxBound - minBound) > 1.0 &&
                (position + velocity / scrollDecelK) < maxBound
            {
                return .decelerating(velocity: velocity)
            }
            let vHand = max(min(velocity * 0.50, 2200), -2200)
            return .springing(target: maxBound, velocity: vHand, omega: edgeBounceOmega)
        }
        if abs(velocity) > 25.0 && (maxBound - minBound) > 1.0 {
            return .decelerating(velocity: velocity)
        }
        return .idle
    }

    private static func stepAxisMotion(
        motion: AxisMotion,
        position: inout CGFloat,
        minBound: CGFloat,
        maxBound: CGFloat,
        dt: CGFloat
    ) -> AxisMotion {
        switch motion {
        case .idle:
            return .idle

        case .decelerating(var velocity):
            let decay = exp(-scrollDecelK * dt)
            let step = velocity * (1.0 - decay) / scrollDecelK
            position += step
            velocity *= decay

            if position < minBound && velocity <= 0 {
                let vImpact = max(velocity * 0.48, -2200)
                return .springing(target: minBound, velocity: vImpact, omega: edgeBounceOmega)
            }
            if position > maxBound && velocity >= 0 {
                let vImpact = min(velocity * 0.48, 2200)
                return .springing(target: maxBound, velocity: vImpact, omega: edgeBounceOmega)
            }
            if abs(velocity) < 8.0 {
                if position < minBound - 0.25 {
                    return .springing(target: minBound, velocity: 0, omega: edgeBounceOmega)
                }
                if position > maxBound + 0.25 {
                    return .springing(target: maxBound, velocity: 0, omega: edgeBounceOmega)
                }
                return .idle
            }
            return .decelerating(velocity: velocity)

        case .springing(let target, var velocity, let omega):
            stepCriticallyDampedSpring(
                value: &position,
                velocity: &velocity,
                target: target,
                omega: omega,
                dt: dt
            )
            if abs(position - target) < 0.2 && abs(velocity) < 8.0 {
                position = target
                return .idle
            }
            return .springing(target: target, velocity: velocity, omega: omega)
        }
    }

    private func stepCameraPhysics(targetTimestamp: CFTimeInterval, frameDuration: CFTimeInterval) {
        guard isCameraPhysicsActive else { return }
        let rawDt: CFTimeInterval = if lastPhysicsTimestamp > 0 {
            targetTimestamp - lastPhysicsTimestamp
        } else {
            frameDuration > 0 ? frameDuration : (1.0 / 120.0)
        }
        let dt = CGFloat(min(max(rawDt, 1.0 / 240.0), 1.0 / 30.0))
        lastPhysicsTimestamp = targetTimestamp

        if case .springing(let targetZoom, var zoomVel) = zoomMotion {
            Self.stepCriticallyDampedSpring(
                value: &camera.zoom,
                velocity: &zoomVel,
                target: targetZoom,
                omega: Self.settleSpringOmega,
                dt: dt
            )
            syncZoomToStore(quantizedOnly: true)
            if abs(camera.zoom - targetZoom) < 0.0008 && abs(zoomVel) < 0.01 {
                camera.zoom = targetZoom
                zoomMotion = .idle
            } else {
                zoomMotion = .springing(target: targetZoom, velocity: zoomVel)
            }
        }

        let range = clampedOffsetRange(for: camera.zoom)
        xMotion = Self.stepAxisMotion(
            motion: xMotion,
            position: &camera.offset.x,
            minBound: range.minX,
            maxBound: range.maxX,
            dt: dt
        )
        yMotion = Self.stepAxisMotion(
            motion: yMotion,
            position: &camera.offset.y,
            minBound: range.minY,
            maxBound: range.maxY,
            dt: dt
        )

        syncActivePageForViewportCenter(deferPageOpen: true)

        if !isCameraPhysicsActive {
            finishCameraSettle()
        }
        if bridge.lassoSelectedCount() > 0 {
            notifyLassoBounds()
        }
        needsRender = true
    }

    // A continuing animation is due once per display update. Only fresh input
    // or a missed frame should ask the low-latency phase for another drawable.
    private var hasCanvasAnimation: Bool {
        paperReveal != nil || !dissolvingGroups.isEmpty
    }

    fileprivate func shouldPrefetchDrawableForUIUpdate() -> Bool {
        needsRender || isUserInteracting || isBenchmarkActive || hasCanvasAnimation
    }

    fileprivate func shouldStayAwakeForDisplayLoop() -> Bool {
        let now = CACurrentMediaTime()
        return shouldPrefetchDrawableForUIUpdate() || now < keepWarmUntil ||
            (hoverState.isVisible && now - max(lastHoverMoveTime, lastRenderRequestTime) < 0.25)
    }

    fileprivate func handleDisplayLoopEnteredIdle() {
        renderer?.trimIdleMemory()
    }

    fileprivate func recordUIUpdateDrawableTimeout() {
        pencilLatencyRecorder?.recordDrawableTimeoutSkip()
    }

    func recordUIUpdatePhaseInvocation(
        _ phase: UIUpdateLinkInstalledPhase,
        isPerformingLowLatencyPhases: Bool = false,
        isImmediatePresentationExpected: Bool = false
    ) {
        guard !isBenchmarkActive, let latencyRecorder = pencilLatencyRecorder else { return }
        latencyRecorder.recordUIUpdatePhaseInvocation(
            phase,
            isPerformingLowLatencyPhases: isPerformingLowLatencyPhases,
            isImmediatePresentationExpected: isImmediatePresentationExpected
        )
    }

    @available(iOS 18.0, *)
    fileprivate func handleUIUpdatePhase(
        info: UIUpdateInfo,
        isLowLatencyPhase: Bool,
        controller: UIUpdateLinkController
    ) {
        if !isBenchmarkActive, let latencyRecorder = pencilLatencyRecorder {
            if !isLowLatencyPhase {
                latencyRecorder.recordTimingRequests(
                    lowLatency: controller.updateLink.wantsLowLatencyEventDispatch,
                    immediate: controller.updateLink.wantsImmediatePresentation
                )
            }
            latencyRecorder.recordUIUpdatePhaseInvocation(
                isLowLatencyPhase ? .afterLowLatencyEventDispatch : .afterEventDispatch,
                isPerformingLowLatencyPhases: info.isPerformingLowLatencyPhases,
                isImmediatePresentationExpected: info.isImmediatePresentationExpected
            )
        }

        let modelTime = info.modelTime

        if !isLowLatencyPhase {
            let hasStylusActivity = !isBenchmarkActive && !isCameraMoving &&
                (activeStylusTouch != nil || isStrokeActive || hoverState.isVisible)
            let hasWorkToRender = needsRender || isCameraPhysicsActive || hasCanvasAnimation || isBenchmarkActive
            // Only query `isLowLatencyEventDispatchConfirmed` when we have active stylus work and
            // intend to defer rendering to `afterLowLatencyEventDispatch` (per UIUpdateInfo.h).
            if hasWorkToRender && hasStylusActivity && !info.isPerformingLowLatencyPhases {
                let lowLatencyConfirmed = info.isLowLatencyEventDispatchConfirmed
                pencilLatencyRecorder?.recordUIUpdateLowLatencyConfirmedDecision(confirmed: lowLatencyConfirmed)
                if lowLatencyConfirmed {
                    controller.drawableFetcher.prefetchIfNeeded()
                    return
                }
            }
            guard hasWorkToRender else { return }
            renderFromUIUpdateLink(
                controller: controller,
                info: info,
                frameTimestamp: modelTime,
                usedLowLatencyPhase: false
            )
        } else {
            guard !isCameraMoving else { return }
            let hasWorkToRender = needsRender ||
                (!controller.didRenderInCurrentUpdate && (isCameraPhysicsActive || hasCanvasAnimation || isBenchmarkActive))
            guard hasWorkToRender else { return }
            renderFromUIUpdateLink(
                controller: controller,
                info: info,
                frameTimestamp: modelTime,
                usedLowLatencyPhase: true
            )
        }
    }

    @available(iOS 18.0, *)
    fileprivate func renderFromUIUpdateLink(
        controller: UIUpdateLinkController,
        info: UIUpdateInfo,
        frameTimestamp: CFTimeInterval,
        usedLowLatencyPhase: Bool,
        waitForDrawable: Bool = true
    ) {
        let now = CACurrentMediaTime()
        let maxWait = waitForDrawable ? min(max(info.completionDeadlineTime - now - 0.002, 0), 0.0035) : 0
        let fetch = controller.drawableFetcher.acquire(maxWaitSeconds: maxWait)

        controller.waitingForDrawable = fetch.drawable == nil
        guard let drawable = fetch.drawable else {
            if pendingPencilLatencyBatch.hasInput {
                if let slot = pendingPencilLatencyBatch.previewSlot {
                    pencilLatencyRecorder?.recordDrawableWait(slotId: slot, waitUs: fetch.waitUs)
                } else {
                    pendingPencilLatencyBatch.drawableWaitUs += fetch.waitUs
                }
            }
            if isBenchmarkActive { benchmarkDrawableMisses += 1 }
            // Retain the Pencil batch through a missed frame so the reported latency includes the delay.
            needsRender = true
            return
        }

        let expectedW = Int(metalLayer.drawableSize.width.rounded())
        let expectedH = Int(metalLayer.drawableSize.height.rounded())
        if expectedW > 0 && expectedH > 0 &&
            (drawable.texture.width != expectedW || drawable.texture.height != expectedH)
        {
            needsRender = true
            return
        }

        controller.didRenderInCurrentUpdate = true
        // Overlap acquisition of the next surface with this frame's encoding. Only
        // keep one request outstanding, and release it on lift in afterUpdateComplete.
        if isStrokeActive {
            controller.drawableFetcher.prefetchIfNeeded()
        }
        stepFrameAndRender(
            frameTimestamp: frameTimestamp,
            cameraTimestamp: frameTimestamp,
            frameDuration: 1.0 / 120.0,
            now: now,
            preacquiredDrawable: drawable,
            preacquiredDrawableWaitUs: fetch.waitUs,
            usedLowLatencyPhase: usedLowLatencyPhase,
            immediatePresentationExpected: info.isImmediatePresentationExpected,
            pause: {}
        )
    }

    #if !targetEnvironment(simulator)
    func handleMetalDisplayLink(_ link: CAMetalDisplayLink, update: CAMetalDisplayLink.Update) {
        guard inputLoopMode == .metalDisplayLink else {
            link.isPaused = true
            return
        }
        let now = CACurrentMediaTime()
        let targetTs = update.targetTimestamp
        let frameDur: CFTimeInterval = if lastDisplayLinkTargetTimestamp > 0 && targetTs > lastDisplayLinkTargetTimestamp {
            min(max(targetTs - lastDisplayLinkTargetTimestamp, 1.0 / 240.0), 1.0 / 30.0)
        } else {
            1.0 / 120.0
        }
        lastDisplayLinkTargetTimestamp = targetTs

        // Acquire `update.drawable` lazily inside `render()` so non-rendering ticks never touch
        // or drop an unpresented drawable on the double-buffered swapchain.
        stepFrameAndRender(
            frameTimestamp: targetTs,
            cameraTimestamp: update.targetPresentationTimestamp,
            frameDuration: frameDur,
            now: now,
            acquireDrawable: { update.drawable },
            pause: {
                self.lastDisplayLinkTargetTimestamp = 0
                link.isPaused = true
            }
        )
    }
    #else
    func handleSimulatorDisplayLink(_ link: CADisplayLink) {
        guard inputLoopMode == .metalDisplayLink else {
            link.isPaused = true
            return
        }
        let now = CACurrentMediaTime()
        let frameDur = link.targetTimestamp > link.timestamp
            ? (link.targetTimestamp - link.timestamp)
            : link.duration

        stepFrameAndRender(
            frameTimestamp: link.timestamp,
            cameraTimestamp: link.targetTimestamp,
            frameDuration: frameDur,
            now: now,
            acquireDrawable: nil,
            pause: {
                self.lastDisplayLinkTargetTimestamp = 0
                link.isPaused = true
            }
        )
    }
    #endif

    private func stepFrameAndRender(
        frameTimestamp: CFTimeInterval,
        cameraTimestamp: CFTimeInterval,
        frameDuration: CFTimeInterval,
        now: CFTimeInterval,
        preacquiredDrawable: CAMetalDrawable? = nil,
        acquireDrawable: (() -> CAMetalDrawable?)? = nil,
        preacquiredDrawableWaitUs: Double = 0,
        usedLowLatencyPhase: Bool = false,
        immediatePresentationExpected: Bool = false,
        pause: () -> Void
    ) {
        // Drive synthetic 240Hz->120Hz benchmark workload when active
        var benchmarkFrameId: Int = -1
        if isBenchmarkActive, let tick = benchmarkFrameTick {
            if let fid = tick(frameTimestamp, now) {
                benchmarkFrameId = fid
            }
            needsRender = true
        }

        stepCameraPhysics(targetTimestamp: cameraTimestamp, frameDuration: frameDuration)

        // Prune finished dissolve animations
        let hadDissolves = !dissolvingGroups.isEmpty
        dissolvingGroups.removeAll { $0.progress(at: now) >= 1.0 }

        if needsRender || hadDissolves || paperReveal != nil {
            needsRender = false
            drawFrame(
                now: now,
                preacquiredDrawable: preacquiredDrawable,
                acquireDrawable: acquireDrawable,
                preacquiredDrawableWaitUs: preacquiredDrawableWaitUs,
                benchmarkFrameId: benchmarkFrameId,
                usedLowLatencyPhase: usedLowLatencyPhase,
                immediatePresentationExpected: immediatePresentationExpected
            )
        }

        // Pause immediately when completely idle -> 0% GPU/CPU usage!
        let shouldStayAwake = shouldStayAwakeForDisplayLoop()
        if !shouldStayAwake {
            pause()
            renderer?.trimIdleMemory()
        }
    }

    func finishPaperReveal() {
        guard paperReveal != nil else { return }
        paperReveal = nil
        requestRedraw()
    }

    func beginPaperReveal(to surface: NotatorTokens.PaperSurface, allPages: Bool, at now: CFTimeInterval) {
        guard let renderer, window != nil, !isUserInteracting, !isStrokeActive,
              !isBenchmarkActive, pendingFastStampRect == nil else {
            paperReveal = nil
            return
        }
        let visible = camera.visiblePageRect(viewSize: bounds.size)
        var changed = Set<String>()
        for layout in pageLayouts.dropFirst(pageLayouts.firstPageEnding(atOrAfter: visible.minY)) {
            if layout.docFrame.minY > visible.maxY { break }
            if (allPages || layout.page.id == currentPage.id), layout.page.paperSurface != surface,
               layout.docFrame.intersects(visible) {
                changed.insert(layout.page.id)
            }
        }
        guard !changed.isEmpty else { return }
        let frame = frameState(now: now)
        paperReveal = renderer.capturePaper(in: frame, pages: changed, destination: surface,
                                            reduceMotion: UIAccessibility.isReduceMotionEnabled)
    }

    private func frameState(now: CFTimeInterval, fastStampRect: CGRect? = nil, fastStampPageId: String? = nil,
                            effectivePresentationFrameId: Int = -1) -> MetalInkRenderer.FrameState {
        let isDark = traitCollection.userInterfaceStyle == .dark
        let deskHex: UInt32 = isDark ? 0x141413 : 0xF2F0E8
        return MetalInkRenderer.FrameState(
            page: currentPage,
            pageLayouts: pageLayouts,
            activePageIndex: activePageIndexInStack,
            camera: camera,
            viewSize: bounds.size,
            contentScale: metalLayer.contentsScale,
            deskColor: Color.rgbaFloat(hex: deskHex),
            bridge: bridge,
            dissolvingVertices: dissolvingGroups,
            hoverState: cursorState,
            straightedge: straightedge,
            isDarkAppearance: isDark,
            toolSettings: toolSettings,
            currentTime: now,
            paperReveal: paperReveal,
            lockedTileZoom: lockedTileZoom,
            isWriting: isStrokeActive,
            allowTilePrefetch: !isStrokeActive && !isCameraMoving,
            pruneCache: store?.isScratchPaper != true,
            allowPDFDetailUpgrade: !isCameraMoving && !isStrokeActive,
            scrollDirectionHint: scrollDirectionHint,
            fastStampDirtyRect: fastStampRect,
            fastStampPageId: fastStampPageId,
            benchmarkFrameId: effectivePresentationFrameId
        )
    }

    private func drawFrame(
        now: CFTimeInterval,
        preacquiredDrawable: CAMetalDrawable? = nil,
        acquireDrawable: (() -> CAMetalDrawable?)? = nil,
        preacquiredDrawableWaitUs: Double = 0,
        benchmarkFrameId: Int = -1,
        usedLowLatencyPhase: Bool = false,
        immediatePresentationExpected: Bool = false
    ) {
        guard let renderer else { return }
        let fastStampRect = pendingFastStampRect
        let fastStampPageId = pendingFastStampPageId
        pendingFastStampRect = nil
        pendingFastStampPageId = nil

        var effectivePresentationFrameId = benchmarkFrameId
        var recordedLatencySlotId: Int = -1
        if !isBenchmarkActive, let latencyRecorder = pencilLatencyRecorder, pendingPencilLatencyBatch.hasInput {
            let batch = pendingPencilLatencyBatch
            pendingPencilLatencyBatch.reset()
            recordedLatencySlotId = batch.previewSlot ?? latencyRecorder.beginFrame(
                batch: batch,
                renderStartTime: now,
                usedLowLatencyPhase: usedLowLatencyPhase,
                immediatePresentationExpected: immediatePresentationExpected
            )
            if recordedLatencySlotId >= 0 {
                effectivePresentationFrameId = recordedLatencySlotId
            }
        }

        if let reveal = paperReveal,
           reveal.camera != camera || reveal.viewSize != bounds.size || isUserInteracting || isStrokeActive ||
            isBenchmarkActive || reveal.progress(at: now) >= 1 ||
            (!reveal.reduceMotion && UIAccessibility.isReduceMotionEnabled) {
            paperReveal = nil
        }
        let state = frameState(now: now, fastStampRect: fastStampRect, fastStampPageId: fastStampPageId,
                               effectivePresentationFrameId: effectivePresentationFrameId)
        var metrics = renderer.render(
            into: metalLayer,
            preacquiredDrawable: preacquiredDrawable,
            acquireDrawable: acquireDrawable,
            state: state
        )
        if metrics.deferredForGPU {
            pendingFastStampRect = fastStampRect
            pendingFastStampPageId = fastStampPageId
            if isBenchmarkActive { benchmarkDrawableMisses += 1 }
        }
        if metrics.deferredForGPU || metrics.hasRemainingDirtyTiles {
            needsRender = true
        }
        if writingStripTargetPageRect != nil {
            syncWritingStripTargetOverlayFrame()
        }
        if preacquiredDrawable != nil && preacquiredDrawableWaitUs > 0 {
            metrics.nextDrawableWaitUs = preacquiredDrawableWaitUs
        }
        if recordedLatencySlotId >= 0 {
            pencilLatencyRecorder?.recordFrameSubmitted(
                slotId: recordedLatencySlotId,
                submitTime: metrics.submittedAt,
                drawableWaitUs: metrics.nextDrawableWaitUs
            )
        }
        if isBenchmarkActive {
            benchmarkRenderMetricsSink?(benchmarkFrameId, metrics)
        }
    }

    private func syncBrushToCore() {
        bridge.setBrush(toolSettings.toCBrushConfig(for: currentPage.paperSurface))
    }

    // MARK: - Gesture Recognizers (Palm Rejection, Pan, Pinch Zoom, 2/3-Finger Undo/Redo, 120Hz Hover)

    private func configureGestures() {
        // Pan (direct touch only — 1 finger by default, 2 fingers when "Draw with Finger" is ON)
        panGesture = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        panGesture.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        panGesture.minimumNumberOfTouches = toolSettings.drawWithFinger ? 2 : 1
        panGesture.maximumNumberOfTouches = 2
        panGesture.delaysTouchesBegan = false
        panGesture.delegate = self
        addGestureRecognizer(panGesture)

        // 2-finger pinch zoom (50%..500% with magnetic detent at 100% fit-width; supports fingers & trackpad, rejects Pencil)
        pinchGesture = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinchGesture.allowedTouchTypes = [
            NSNumber(value: UITouch.TouchType.direct.rawValue),
            NSNumber(value: UITouch.TouchType.indirect.rawValue),
            NSNumber(value: UITouch.TouchType.indirectPointer.rawValue),
        ]
        pinchGesture.delaysTouchesBegan = false
        pinchGesture.delegate = self
        addGestureRecognizer(pinchGesture)

        // 2-finger tap = Undo
        twoFingerUndoTap = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap))
        twoFingerUndoTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        twoFingerUndoTap.numberOfTouchesRequired = 2
        twoFingerUndoTap.numberOfTapsRequired = 1
        twoFingerUndoTap.delaysTouchesBegan = false
        twoFingerUndoTap.cancelsTouchesInView = false
        twoFingerUndoTap.delegate = self
        addGestureRecognizer(twoFingerUndoTap)

        // 3-finger tap = Redo
        threeFingerRedoTap = UITapGestureRecognizer(target: self, action: #selector(handleThreeFingerTap))
        threeFingerRedoTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        threeFingerRedoTap.numberOfTouchesRequired = 3
        threeFingerRedoTap.numberOfTapsRequired = 1
        threeFingerRedoTap.delaysTouchesBegan = false
        threeFingerRedoTap.cancelsTouchesInView = false
        threeFingerRedoTap.delegate = self
        addGestureRecognizer(threeFingerRedoTap)

        // Single finger tap wakes auto-faded floating chrome (or clears lasso) without stealing finger-draw dots
        singleFingerWakeTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
        singleFingerWakeTap.allowedTouchTypes = [
            NSNumber(value: UITouch.TouchType.direct.rawValue),
            NSNumber(value: UITouch.TouchType.pencil.rawValue)
        ]
        // A finger tap can also be an ink dot. Let the canvas finish that stroke.
        singleFingerWakeTap.cancelsTouchesInView = false
        singleFingerWakeTap.delaysTouchesEnded = false
        singleFingerWakeTap.numberOfTouchesRequired = 1
        singleFingerWakeTap.numberOfTapsRequired = 1
        singleFingerWakeTap.delaysTouchesBegan = false
        singleFingerWakeTap.cancelsTouchesInView = false
        singleFingerWakeTap.delegate = self
        addGestureRecognizer(singleFingerWakeTap)

        // Single finger double-tap smoothly toggles Fit Page <-> Fit Width (zero delay on 2-finger Undo!)
        singleFingerDoubleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleFingerDoubleTap(_:)))
        singleFingerDoubleTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        singleFingerDoubleTap.numberOfTouchesRequired = 1
        singleFingerDoubleTap.numberOfTapsRequired = 2
        singleFingerDoubleTap.delaysTouchesBegan = false
        singleFingerDoubleTap.cancelsTouchesInView = false
        singleFingerDoubleTap.delegate = self
        addGestureRecognizer(singleFingerDoubleTap)

        singleFingerWakeTap.require(toFail: singleFingerDoubleTap)

        // 120Hz Apple Pencil hover preview
        hoverGesture = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
        addGestureRecognizer(hoverGesture)
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === singleFingerDoubleTap {
            return shouldAcceptDoubleTap()
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    private func shouldAcceptDoubleTap() -> Bool {
        guard !toolSettings.drawWithFinger, store?.spaceInsertionPageID == nil,
              activeStylusTouch == nil,
              rulerTouches.isEmpty,
              bridge.lassoSelectedCount() == 0
        else { return false }
        if let store, store.activePopover != .none || store.isSqueezePaletteVisible {
            return false
        }
        return true
    }

    private func configurePencilInteraction() {
        let interaction = UIPencilInteraction()
        interaction.delegate = self
        addInteraction(interaction)
    }

    private func resolvePanAxisLock(range: OffsetBounds) {
        guard panAxisLock == .undecided else { return }
        let ax = abs(panAccumDelta.x)
        let ay = abs(panAccumDelta.y)
        let dist = hypot(ax, ay)
        guard dist >= 5.0 else { return }

        if !range.canScrollX && range.canScrollY {
            // Flush Fit Width / non-horizontally-scrollable zoom: strongly prefer pure vertical scrolling
            // so the page borders remain rock-steady against the iPad bezels.
            panAxisLock = (ax > ay * 2.2) ? .horizontal : .vertical
        } else if !range.canScrollY && range.canScrollX {
            panAxisLock = (ay > ax * 2.2) ? .vertical : .horizontal
        } else if !range.canScrollX && !range.canScrollY {
            panAxisLock = (ay >= ax) ? .vertical : .horizontal
        } else {
            // Both axes scrollable (zoomed in past Fit Width): generous vertical (~34.5°) and horizontal (~32°)
            // directional lock cones so downward reading/scrolling stays dead-straight, while deliberate diagonals stay free.
            if ay >= ax * 1.45 {
                panAxisLock = .vertical
            } else if ax >= ay * 1.60 {
                panAxisLock = .horizontal
            } else {
                panAxisLock = .free
            }
        }
    }

    private func recordPanSample(timestamp: CFTimeInterval, effectiveDelta: CGPoint) {
        panEffectiveAccum.x += effectiveDelta.x
        panEffectiveAccum.y += effectiveDelta.y
        panVelocitySamples.append(PanPositionSample(timestamp: timestamp, position: panEffectiveAccum))
        let cutoff = timestamp - 0.095
        while panVelocitySamples.count > 2, let first = panVelocitySamples.first, first.timestamp < cutoff {
            panVelocitySamples.removeFirst()
        }
    }

    private func estimatePanReleaseVelocity(now: CFTimeInterval, fallback: CGPoint) -> CGPoint {
        var vx: CGFloat = 0
        var vy: CGFloat = 0

        if let last = panVelocitySamples.last {
            // If finger paused > 65ms before lifting, treat as deliberate stop (zero coast).
            if (now - last.timestamp) <= 0.065 {
                let targetWindowStart = last.timestamp - 0.055
                var anchor = panVelocitySamples[0]
                for sample in panVelocitySamples {
                    if sample.timestamp <= targetWindowStart {
                        anchor = sample
                    } else {
                        break
                    }
                }
                let dt = last.timestamp - anchor.timestamp
                if dt >= 0.008 {
                    vx = (last.position.x - anchor.position.x) / CGFloat(dt)
                    vy = (last.position.y - anchor.position.y) / CGFloat(dt)
                } else {
                    vx = fallback.x
                    vy = fallback.y
                }
            }
        } else {
            vx = fallback.x
            vy = fallback.y
        }

        switch panAxisLock {
        case .vertical:
            vx = 0
        case .horizontal:
            vy = 0
        case .free, .undecided:
            break
        }

        return CGPoint(
            x: min(max(vx, -Self.maxPanVelocity), Self.maxPanVelocity),
            y: min(max(vy, -Self.maxPanVelocity), Self.maxPanVelocity)
        )
    }

    private func resetPullToAddIndicator() {
        wasPullToAddArmed = false
        if let store {
            if store.pullToAddProgress != 0 {
                store.pullToAddProgress = 0
            }
            if store.isPullToAddArmed {
                store.isPullToAddArmed = false
            }
        }
    }

    private func updatePullToAddProgress(rawOffsetY: CGFloat, minY: CGFloat) {
        if rawOffsetY < minY && !isAnyPinching {
            let pullDist = minY - rawOffsetY
            let progress = min(max(pullDist / Self.pullToAddThreshold, 0), 1)
            let armed = pullDist >= Self.pullToAddThreshold
            if let store {
                if abs(store.pullToAddProgress - progress) > 0.005 ||
                    (progress == 0 && store.pullToAddProgress != 0) ||
                    (progress >= 1 && store.pullToAddProgress < 1)
                {
                    store.pullToAddProgress = progress
                }
                if store.isPullToAddArmed != armed {
                    store.isPullToAddArmed = armed
                }
            }
            if armed && !wasPullToAddArmed {
                wasPullToAddArmed = true
                softImpact.impactOccurred(intensity: 0.65)
            } else if !armed && wasPullToAddArmed {
                wasPullToAddArmed = false
            }
        } else if wasPullToAddArmed || (store?.pullToAddProgress ?? 0) > 0 {
            resetPullToAddIndicator()
        }
    }

    private func cancelDirectFingerStrokeIfActive() {
        if let active = activeStylusTouch, active.type == .direct {
            finishActiveStroke(cancelled: true, touch: active, event: nil)
        }
    }

    private func twoFingerGeometry(from recognizer: UIGestureRecognizer) -> (centroid: CGPoint, distance: CGFloat)? {
        guard recognizer.numberOfTouches >= 2 else { return nil }
        let p0 = recognizer.location(ofTouch: 0, in: self)
        let p1 = recognizer.location(ofTouch: 1, in: self)
        return (
            centroid: CGPoint(x: (p0.x + p1.x) * 0.5, y: (p0.y + p1.y) * 0.5),
            distance: hypot(p1.x - p0.x, p1.y - p0.y)
        )
    }

    private func beginPinchState(centroid: CGPoint, touchCount: Int) {
        stopCameraPhysics()
        lockedTileZoom = camera.zoom
        pinchStartZoom = camera.zoom
        rawPinchZoom = camera.zoom
        rawCameraOffset = camera.offset
        lastPinchCentroid = centroid
        lastPinchTimestamp = CACurrentMediaTime()
        pinchCentroidVelocity = .zero
        lastPinchTouchCount = touchCount
        wasOutsideDetentBand = abs(camera.zoom / max(fitPageZoom, 0.01) - 1.0) > 0.03
        resetPullToAddIndicator()
        softImpact.prepare()
        store?.isZoomInteracting = true
        store?.dismissPopoverIfNeeded()
    }

    private func applyPinchUpdate(centroid: CGPoint, cumulativeScale: CGFloat, now: CFTimeInterval) {
        let panDelta = CGPoint(
            x: centroid.x - lastPinchCentroid.x,
            y: centroid.y - lastPinchCentroid.y
        )
        if abs(panDelta.y) > 1.0 {
            scrollDirectionHint = panDelta.y < 0 ? 1 : -1
        }
        let dt = now - lastPinchTimestamp
        if dt > 0.001 && dt < 0.1 {
            let instVx = panDelta.x / CGFloat(dt)
            let instVy = panDelta.y / CGFloat(dt)
            pinchCentroidVelocity = CGPoint(
                x: pinchCentroidVelocity.x * 0.65 + instVx * 0.35,
                y: pinchCentroidVelocity.y * 0.65 + instVy * 0.35
            )
        }
        lastPinchCentroid = centroid
        lastPinchTimestamp = now

        // Cumulative unclamped pinch scale -> zero sticky 100% detent trap!
        let prevRaw = rawPinchZoom
        rawPinchZoom = max(pinchStartZoom * cumulativeScale, 0.02)

        // Subtle non-trapping haptic tick when crossing 1.0x Fit Page
        let rel = rawPinchZoom / max(fitPageZoom, 0.01)
        let prevRel = prevRaw / max(fitPageZoom, 0.01)
        let crossedFit = (prevRel < 1.0 && rel >= 1.0) || (prevRel > 1.0 && rel <= 1.0)
        if wasOutsideDetentBand && (crossedFit || abs(rel - 1.0) < 0.012) {
            softImpact.impactOccurred(intensity: 0.55)
            wasOutsideDetentBand = false
        } else if abs(rel - 1.0) > 0.05 {
            wasOutsideDetentBand = true
        }

        let prevZoom = camera.zoom
        let nextZoom = rubberBandZoom(rawPinchZoom)

        // Keep exact page point under live 2-finger centroid + smooth rubber-band past edges
        rawCameraOffset.x += panDelta.x
        rawCameraOffset.y += panDelta.y
        let zoomRatio = nextZoom / max(prevZoom, 0.0001)
        rawCameraOffset.x = centroid.x - (centroid.x - rawCameraOffset.x) * zoomRatio
        rawCameraOffset.y = centroid.y - (centroid.y - rawCameraOffset.y) * zoomRatio

        camera.zoom = nextZoom
        let range = clampedOffsetRange(for: nextZoom)
        camera.offset = rubberBandOffset(rawCameraOffset, in: range)

        syncZoomToStore(quantizedOnly: true)
        syncActivePageForViewportCenter()
        if bridge.lassoSelectedCount() > 0 {
            notifyLassoBounds()
        }
        requestRedraw()
    }

    private func endPinchSession(keepPanningIfSingleFinger: Bool) {
        defer { handleViewportGeometryChangedIfNeeded() }
        lastPinchTouchCount = 0

        // Rebase simultaneous pan gesture if 1 finger remains down -> zero teleport
        panGesture.setTranslation(.zero, in: self)
        lastPanTouchCount = keepPanningIfSingleFinger ? 0 : panGesture.numberOfTouches
        rawCameraOffset = camera.offset

        var targetZoom = min(max(rawPinchZoom, minAllowedZoom), maxAllowedZoom)
        // Gentle 100% snap ONLY on release when within ±2% of Fit Page
        if abs(targetZoom / max(fitPageZoom, 0.01) - 1.0) <= 0.02 {
            targetZoom = fitPageZoom
        }

        let zoomRatio = targetZoom / max(camera.zoom, 0.0001)
        let anchoredOffset = CGPoint(
            x: lastPinchCentroid.x - (lastPinchCentroid.x - camera.offset.x) * zoomRatio,
            y: lastPinchCentroid.y - (lastPinchCentroid.y - camera.offset.y) * zoomRatio
        )
        let range = clampedOffsetRange(for: targetZoom)
        let targetOffset = range.clamp(anchoredOffset)

        let needsBounce = abs(targetZoom - camera.zoom) > 0.001 ||
            hypot(targetOffset.x - camera.offset.x, targetOffset.y - camera.offset.y) > 0.5

        if needsBounce && !keepPanningIfSingleFinger {
            animateOrApplyCamera(
                targetZoom: targetZoom,
                targetOffset: targetOffset,
                animated: true,
                initialOffsetVelocity: CGPoint(
                    x: min(max(pinchCentroidVelocity.x, -3000), 3000),
                    y: min(max(pinchCentroidVelocity.y, -3000), 3000)
                )
            )
        } else {
            // Unlock high-DPI LOD tiles immediately on clean settle
            lockedTileZoom = nil
            let recentVel = (CACurrentMediaTime() - lastPinchTimestamp) < 0.08 ? pinchCentroidVelocity : .zero
            let vx = min(max(recentVel.x, -3500), 3500)
            let vy = min(max(recentVel.y, -3500), 3500)
            if !keepPanningIfSingleFinger && !isPanning && hypot(vx, vy) > 40 {
                xMotion = Self.initialAxisMotion(
                    position: camera.offset.x,
                    velocity: vx,
                    minBound: range.minX,
                    maxBound: range.maxX
                )
                yMotion = Self.initialAxisMotion(
                    position: camera.offset.y,
                    velocity: vy,
                    minBound: range.minY,
                    maxBound: range.maxY
                )
                zoomMotion = .idle
                lastPhysicsTimestamp = 0
                store?.isZoomInteracting = false
                syncZoomToStore(quantizedOnly: false)
            } else if !keepPanningIfSingleFinger {
                finishCameraSettle()
            } else {
                store?.isZoomInteracting = false
                syncZoomToStore(quantizedOnly: false)
            }
            requestRedraw()
        }
    }

    private func shouldCancelNavigation(_ recognizer: UIGestureRecognizer) -> Bool {
        recognizer.state == .cancelled || recognizer.state == .failed ||
            (recognizer.state == .ended && (activeStylusTouch != nil || !rulerTouches.isEmpty))
    }

    private func settleCancelledNavigation() {
        guard !isCameraMoving else { return }
        finishCameraSettle()
        handleViewportGeometryChangedIfNeeded()
        recoverOutOfBoundsIfIdle()
        requestRedraw()
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        if shouldCancelNavigation(recognizer) {
            guard isPanning else { return }
            isPanning = false
            isPanFallbackPinching = false
            resetPullToAddIndicator()
            settleCancelledNavigation()
            return
        }
        // When finger drawing is toggled ON, require 2 fingers for panning so 1 finger can draw
        if toolSettings.drawWithFinger && recognizer.numberOfTouches < 2 && recognizer.state == .began {
            return
        }
        guard activeStylusTouch?.type != .pencil, rulerTouches.isEmpty else { return }
        if recognizer.numberOfTouches >= 2 {
            cancelDirectFingerStrokeIfActive()
        } else if activeStylusTouch != nil {
            return
        }

        switch recognizer.state {
        case .began:
            isPanning = true
            isPanFallbackPinching = false
            let now = CACurrentMediaTime()
            panBeganTime = now
            cameraOffsetBeforePan = camera.offset
            panCumulativeDistance = 0
            lastPanTouchCount = recognizer.numberOfTouches
            let initial = recognizer.translation(in: self)
            recognizer.setTranslation(.zero, in: self)
            panAxisLock = .undecided
            panAccumDelta = initial
            panPerpAccum = 0
            panEffectiveAccum = .zero
            panVelocitySamples.removeAll(keepingCapacity: true)
            panVelocitySamples.append(PanPositionSample(timestamp: now, position: .zero))
            resetPullToAddIndicator()
            softImpact.prepare()
            panTwoFingerStartDistance = twoFingerGeometry(from: recognizer)?.distance ?? 0
            if !isPinching {
                stopCameraPhysics()
                rawCameraOffset = camera.offset
                resolvePanAxisLock(range: clampedOffsetRange(for: camera.zoom))
            }
            store?.dismissPopoverIfNeeded()

        case .changed:
            let touchCount = recognizer.numberOfTouches
            // A broad thumb can be rejected by pan but still count toward the pinch.
            // Hand back to pan only once pinch also reports one remaining finger.
            if isPinching && (lastPinchTouchCount != 1 || touchCount != 1 || toolSettings.drawWithFinger) {
                recognizer.setTranslation(.zero, in: self)
                resetPullToAddIndicator()
                lastPanTouchCount = touchCount
                return
            }

            // Rebase baseline whenever finger count changes mid-gesture -> zero finger-lift teleport!
            if touchCount != lastPanTouchCount || isPinching {
                let wasPinching = isAnyPinching
                isPanFallbackPinching = false
                recognizer.setTranslation(.zero, in: self)
                rawCameraOffset = camera.offset
                panAxisLock = .undecided
                panAccumDelta = .zero
                panPerpAccum = 0
                panEffectiveAccum = .zero
                panVelocitySamples.removeAll(keepingCapacity: true)
                panVelocitySamples.append(PanPositionSample(timestamp: CACurrentMediaTime(), position: .zero))
                if let twoFinger = twoFingerGeometry(from: recognizer) {
                    panTwoFingerStartDistance = twoFinger.distance
                    lastPinchCentroid = twoFinger.centroid
                    lastPinchTimestamp = CACurrentMediaTime()
                    pinchCentroidVelocity = .zero
                } else {
                    panTwoFingerStartDistance = 0
                    if wasPinching {
                        isPinching = false
                        endPinchSession(keepPanningIfSingleFinger: touchCount == 1)
                    }
                }
                lastPanTouchCount = touchCount
                return
            }

            // Staggered 2-finger pinch fallback: if Finger 1 started scrolling before Finger 2 landed
            // (so UIKit's UIPinchGestureRecognizer failed on touch 1), seamlessly zoom from the 2 pan touches.
            if touchCount >= 2, let twoFinger = twoFingerGeometry(from: recognizer) {
                let now = CACurrentMediaTime()
                if panTwoFingerStartDistance < 16 {
                    panTwoFingerStartDistance = twoFinger.distance
                } else {
                    let scale = max(twoFinger.distance / panTwoFingerStartDistance, 0.05)
                    let distanceChange = abs(twoFinger.distance - panTwoFingerStartDistance)
                    if !isPanFallbackPinching && (distanceChange >= 7 || abs(scale - 1) >= 0.04) {
                        isPanFallbackPinching = true
                        beginPinchState(centroid: twoFinger.centroid, touchCount: touchCount)
                    }
                    if isPanFallbackPinching {
                        applyPinchUpdate(centroid: twoFinger.centroid, cumulativeScale: scale, now: now)
                        recognizer.setTranslation(.zero, in: self)
                        return
                    }
                }
            }

            let delta = recognizer.translation(in: self)
            recognizer.setTranslation(.zero, in: self)
            panCumulativeDistance += hypot(delta.x, delta.y)
            let range = clampedOffsetRange(for: camera.zoom)

            if panAxisLock == .undecided {
                panAccumDelta.x += delta.x
                panAccumDelta.y += delta.y
                resolvePanAxisLock(range: range)
            } else if panAxisLock == .vertical && range.canScrollX {
                // Deliberate sideways pull (>42pt perpendicular) breaks vertical lock smoothly without jumping.
                if abs(delta.x) > abs(delta.y) * 1.35 {
                    panPerpAccum += delta.x
                    if abs(panPerpAccum) > 42.0 {
                        panAxisLock = .free
                        panPerpAccum = 0
                    }
                } else {
                    panPerpAccum *= 0.85
                }
            } else if panAxisLock == .horizontal && range.canScrollY {
                if abs(delta.y) > abs(delta.x) * 1.35 {
                    panPerpAccum += delta.y
                    if abs(panPerpAccum) > 42.0 {
                        panAxisLock = .free
                        panPerpAccum = 0
                    }
                } else {
                    panPerpAccum *= 0.85
                }
            }

            let effectiveDelta: CGPoint = switch panAxisLock {
            case .vertical:
                CGPoint(x: 0, y: delta.y)
            case .horizontal:
                CGPoint(x: delta.x, y: 0)
            case .free:
                delta
            case .undecided:
                // Hold tiny sub-5pt jitter strictly along dominant axis until lock resolves.
                abs(panAccumDelta.y) >= abs(panAccumDelta.x)
                    ? CGPoint(x: 0, y: delta.y)
                    : CGPoint(x: delta.x, y: 0)
            }

            if abs(effectiveDelta.y) > 1.0 {
                scrollDirectionHint = effectiveDelta.y < 0 ? 1 : -1
            }

            recordPanSample(timestamp: CACurrentMediaTime(), effectiveDelta: effectiveDelta)
            rawCameraOffset.x += effectiveDelta.x
            rawCameraOffset.y += effectiveDelta.y
            camera.offset = rubberBandOffset(rawCameraOffset, in: range)
            updatePullToAddProgress(rawOffsetY: rawCameraOffset.y, minY: range.minY)
            syncActivePageForViewportCenter()
            if bridge.lassoSelectedCount() > 0 {
                notifyLassoBounds()
            }
            requestRedraw()

        case .ended:
            guard isPanning else { return }
            defer { handleViewportGeometryChangedIfNeeded() }
            let wasFallbackPinching = isPanFallbackPinching
            isPanning = false
            isPanFallbackPinching = false
            lastPanTouchCount = 0
            panTwoFingerStartDistance = 0
            let triggerPullToAdd = (recognizer.state == .ended) && wasPullToAddArmed && !isPinching && !wasFallbackPinching
            resetPullToAddIndicator()

            if triggerPullToAdd {
                panAxisLock = .undecided
                panAccumDelta = .zero
                panPerpAccum = 0
                panVelocitySamples.removeAll(keepingCapacity: true)
                store?.addPageFromPullGesture()
                return
            }

            if wasFallbackPinching && !isPinching {
                endPinchSession(keepPanningIfSingleFinger: false)
            } else if !isPinching {
                let now = CACurrentMediaTime()
                let vel = estimatePanReleaseVelocity(now: now, fallback: recognizer.velocity(in: self))
                let clampedZoom = min(max(camera.zoom, minAllowedZoom), maxAllowedZoom)
                let zoomOutOfBounds = abs(clampedZoom - camera.zoom) > 0.001
                let range = clampedOffsetRange(for: clampedZoom)

                xMotion = Self.initialAxisMotion(
                    position: camera.offset.x,
                    velocity: vel.x,
                    minBound: range.minX,
                    maxBound: range.maxX
                )
                yMotion = Self.initialAxisMotion(
                    position: camera.offset.y,
                    velocity: vel.y,
                    minBound: range.minY,
                    maxBound: range.maxY
                )
                zoomMotion = zoomOutOfBounds
                    ? .springing(target: clampedZoom, velocity: 0)
                    : .idle
                if zoomOutOfBounds {
                    lockedTileZoom = lockedTileZoom ?? camera.zoom
                }

                if isCameraPhysicsActive {
                    lastPhysicsTimestamp = 0
                    requestRedraw()
                } else {
                    rawCameraOffset = camera.offset
                    syncActivePageForViewportCenter()
                    store?.commitActivePageOpenIfNeeded()
                    store?.rememberCanvasPosition()
                    requestRedraw()
                }
            } else {
                requestRedraw()
            }
            panAxisLock = .undecided
            panAccumDelta = .zero
            panPerpAccum = 0
            panVelocitySamples.removeAll(keepingCapacity: true)

        default:
            break
        }
    }

    @objc private func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
        if shouldCancelNavigation(recognizer) {
            guard isPinching else { return }
            isPinching = false
            if isPanning {
                endPinchSession(keepPanningIfSingleFinger: true)
            } else {
                settleCancelledNavigation()
            }
            return
        }
        guard activeStylusTouch?.type != .pencil, rulerTouches.isEmpty else { return }
        cancelDirectFingerStrokeIfActive()

        switch recognizer.state {
        case .began:
            let takingOver = isPanFallbackPinching
            isPanFallbackPinching = false
            isPinching = true
            let centroid = twoFingerGeometry(from: recognizer)?.centroid ?? recognizer.location(in: self)
            beginPinchState(centroid: centroid, touchCount: recognizer.numberOfTouches)
            // UIKit can deliver a short pinch's entire change on recognition.
            // Only rebase when the two-finger pan already applied that distance.
            if takingOver {
                recognizer.scale = 1
            } else if recognizer.scale != 1 {
                applyPinchUpdate(centroid: centroid, cumulativeScale: recognizer.scale, now: CACurrentMediaTime())
            }

        case .changed:
            // Support direct 2+ finger pinches AND indirect trackpad pinches (`numberOfTouches == 0`).
            let touchCount = recognizer.numberOfTouches
            guard touchCount >= 2 || touchCount == 0 else {
                lastPinchTouchCount = touchCount
                return
            }

            let centroid = twoFingerGeometry(from: recognizer)?.centroid ?? recognizer.location(in: self)
            let now = CACurrentMediaTime()

            // Lazily begin if `.began` was ever skipped (e.g., cancelled direct finger touch).
            if !isPinching {
                isPanFallbackPinching = false
                isPinching = true
                beginPinchState(centroid: centroid, touchCount: touchCount)
                recognizer.scale = 1.0
                return
            }

            // If finger count transitioned (e.g. 1 -> 2), rebase anchor and scale baseline smoothly.
            if touchCount >= 2 && lastPinchTouchCount < 2 {
                lastPinchTouchCount = touchCount
                lastPinchCentroid = centroid
                lastPinchTimestamp = now
                pinchStartZoom = rawPinchZoom
                recognizer.scale = 1.0
                return
            }
            lastPinchTouchCount = touchCount

            applyPinchUpdate(centroid: centroid, cumulativeScale: recognizer.scale, now: now)

        case .ended:
            guard isPinching else { return }
            isPinching = false
            let continuingPan = isPanning && panGesture.numberOfTouches == 1 && !toolSettings.drawWithFinger
            endPinchSession(keepPanningIfSingleFinger: continuingPan)

        default:
            break
        }
    }

    @objc private func handleSingleFingerDoubleTap(_ recognizer: UITapGestureRecognizer) {
        guard shouldAcceptDoubleTap(), bounds.width > 10, bounds.height > 10 else { return }
        let usable = usableViewportRect()
        let metrics = computeFitMetrics(for: usable)
        fitPageZoom = metrics.fitPage
        fitWidthZoom = metrics.fitWidth
        let fitOffset = centeredOffset(for: fitPageZoom, in: usable)
        let offsetDrift = hypot(camera.offset.x - fitOffset.x, camera.offset.y - fitOffset.y)
        let rel = camera.zoom / max(fitPageZoom, 0.01)
        softImpact.impactOccurred(intensity: 0.5)

        if abs(rel - 1.0) > 0.04 || offsetDrift > 8.0 {
            resetZoomToFit(animated: true)
        } else if fitWidthZoom > fitPageZoom * 1.12 {
            fitToWidth(animated: true, focusViewPoint: recognizer.location(in: self))
        } else {
            let focus = recognizer.location(in: self)
            let docPt = camera.screenToPage(focus)
            let targetZoom = min(fitPageZoom * 1.8, maxAllowedZoom)
            let raw = CGPoint(x: focus.x - docPt.x * targetZoom, y: focus.y - docPt.y * targetZoom)
            let targetOffset = clampedOffsetRange(for: targetZoom).clamp(raw)
            animateOrApplyCamera(targetZoom: targetZoom, targetOffset: targetOffset, animated: true)
        }
    }

    @objc private func handleTwoFingerTap() {
        if let active = activeStylusTouch, active.type == .direct, lassoDragMode == .none {
            finishActiveStroke(cancelled: true, touch: active, event: nil)
        }
        guard activeStylusTouch == nil, rulerTouches.isEmpty else { return }
        selectionFeedback.selectionChanged()
        store?.performUndo(showWhisperIfHidden: true)
    }

    @objc private func handleThreeFingerTap() {
        if let active = activeStylusTouch, active.type == .direct, lassoDragMode == .none {
            finishActiveStroke(cancelled: true, touch: active, event: nil)
        }
        guard activeStylusTouch == nil, rulerTouches.isEmpty else { return }
        selectionFeedback.selectionChanged()
        store?.performRedo(showWhisperIfHidden: true)
    }

    @objc private func handleSingleTap(_ recognizer: UITapGestureRecognizer) {
        guard activeStylusTouch == nil, rulerTouches.isEmpty else { return }
        if let store, store.spaceInsertionPageID != nil {
            let point = screenToActivePage(recognizer.location(in: self))
            store.insertSpace(at: point, on: currentPage.id)
            return
        }
        if didStartFingerStrokeForCurrentTap {
            didStartFingerStrokeForCurrentTap = false
            return
        }
        if bridge.lassoSelectedCount() > 0 {
            let tapPt = recognizer.location(in: self)
            if hitTestLassoHandle(viewPoint: tapPt) == .none {
                bridge.lassoClear()
                store?.lassoSelectedCount = 0
                store?.lassoSelectionScreenRect = nil
                requestRedraw()
                store?.notifyWritingStripContentChanged()
            }
        }
        store?.wakeChromeFromTap()
    }

    @objc private func handleHover(_ recognizer: UIHoverGestureRecognizer) {
        switch recognizer.state {
        case .began, .changed:
            guard eraserContact == nil else { return }
            let now = CACurrentMediaTime()
            let rawViewPt = recognizer.location(in: self)
            let rawZ = min(max(recognizer.zOffset, 0.0), 1.0)
            let rawAlt = recognizer.altitudeAngle
            let rawAz = recognizer.azimuthAngle(in: self)
            let rawRoll: CGFloat
            if #available(iOS 17.5, *) {
                rawRoll = recognizer.rollAngle
            } else {
                rawRoll = 0
            }

            // Adaptive hover EMA: eliminates raw 10-12mm electromagnetic hover jitter while keeping
            // near-instant responsiveness as the Pencil descends toward the glass.
            if hoverState.isVisible && recognizer.state == .changed {
                let posAlpha: CGFloat = rawZ < 0.25 ? 0.86 : 0.54
                let angAlpha: CGFloat = 0.42
                hoverState.viewPosition = CGPoint(
                    x: hoverState.viewPosition.x + (rawViewPt.x - hoverState.viewPosition.x) * posAlpha,
                    y: hoverState.viewPosition.y + (rawViewPt.y - hoverState.viewPosition.y) * posAlpha
                )
                hoverState.zOffset += (rawZ - hoverState.zOffset) * 0.55
                hoverState.altitude += (rawAlt - hoverState.altitude) * angAlpha
                let dAz = atan2(sin(rawAz - hoverState.azimuth), cos(rawAz - hoverState.azimuth))
                hoverState.azimuth += dAz * angAlpha
                let dRoll = atan2(sin(rawRoll - hoverState.rollAngle), cos(rawRoll - hoverState.rollAngle))
                hoverState.rollAngle += dRoll * angAlpha
            } else {
                hoverState.isVisible = true
                hoverState.viewPosition = rawViewPt
                hoverState.zOffset = rawZ
                hoverState.altitude = rawAlt
                hoverState.azimuth = rawAz
                hoverState.rollAngle = rawRoll
            }

            lastHoverMoveTime = now

            // Pre-warm ProMotion 120Hz before touch-down as Apple Pencil descends within ~5mm of glass!
            if hoverState.zOffset < 0.45 {
                keepWarmUntil = max(keepWarmUntil, now + 0.35)
            }

            requestRedraw()

        case .ended, .cancelled, .failed:
            hoverState.isVisible = false
            requestRedraw()

        default:
            break
        }
    }

    // MARK: - Straightedge / Ruler Direct Touch Helpers

    private func clampRulerCenter(_ center: CGPoint) -> CGPoint {
        let margin: CGFloat = 36
        let minX = margin
        let maxX = max(bounds.width - margin, margin)
        let minY = margin
        let maxY = max(bounds.height - margin, margin)
        return CGPoint(
            x: min(max(center.x, minX), maxX),
            y: min(max(center.y, minY), maxY)
        )
    }

    private func rebaseRulerTouchBaseline() {
        rulerDragStartCenter = straightedge.center
        rulerDragStartAngle = straightedge.angle
        if rulerTouches.count == 1 {
            rulerTouchStartCentroid = rulerTouches[0].location(in: self)
        } else if rulerTouches.count >= 2 {
            let p0 = rulerTouches[0].location(in: self)
            let p1 = rulerTouches[1].location(in: self)
            rulerTouchStartCentroid = CGPoint(x: (p0.x + p1.x) * 0.5, y: (p0.y + p1.y) * 0.5)
            rulerTouchStartAngle = atan2(p1.y - p0.y, p1.x - p0.x)
        }
    }

    private func handleRulerTouchesMoved() {
        guard straightedge.isVisible, !rulerTouches.isEmpty else { return }
        if rulerTouches.count == 1 {
            let p0 = rulerTouches[0].location(in: self)
            straightedge.center = clampRulerCenter(
                CGPoint(
                    x: rulerDragStartCenter.x + (p0.x - rulerTouchStartCentroid.x),
                    y: rulerDragStartCenter.y + (p0.y - rulerTouchStartCentroid.y)
                )
            )
        } else if rulerTouches.count >= 2 {
            let p0 = rulerTouches[0].location(in: self)
            let p1 = rulerTouches[1].location(in: self)
            let centroid = CGPoint(x: (p0.x + p1.x) * 0.5, y: (p0.y + p1.y) * 0.5)
            let currAngle = atan2(p1.y - p0.y, p1.x - p0.x)
            straightedge.center = clampRulerCenter(
                CGPoint(
                    x: rulerDragStartCenter.x + (centroid.x - rulerTouchStartCentroid.x),
                    y: rulerDragStartCenter.y + (centroid.y - rulerTouchStartCentroid.y)
                )
            )
            let rawAngle = rulerDragStartAngle + (currAngle - rulerTouchStartAngle)
            if straightedge.applyMagneticAngleSnap(rawAngle: rawAngle) {
                softImpact.impactOccurred(intensity: 0.6)
            }
        }
        requestRedraw()
    }

    // MARK: - Lasso Transform Handle Hit-Testing & Math

    private func hitTestLassoHandle(viewPoint: CGPoint) -> LassoDragMode {
        guard bridge.lassoSelectedCount() > 0 else { return .none }
        let rawBounds = bridge.lassoSelectedBounds().cgRect
        guard !rawBounds.isNull, !rawBounds.isEmpty else { return .none }

        let boxPage = rawBounds.insetBy(dx: -8, dy: -8)
        let tl = activePageToScreen(CGPoint(x: boxPage.minX, y: boxPage.minY))
        let tr = activePageToScreen(CGPoint(x: boxPage.maxX, y: boxPage.minY))
        let br = activePageToScreen(CGPoint(x: boxPage.maxX, y: boxPage.maxY))
        let bl = activePageToScreen(CGPoint(x: boxPage.minX, y: boxPage.maxY))
        let rotKnob = CGPoint(x: (tl.x + tr.x) * 0.5, y: tl.y - 22.0)

        let hitRadius: CGFloat = 22.0
        if hypot(viewPoint.x - rotKnob.x, viewPoint.y - rotKnob.y) <= hitRadius {
            return .rotate
        }

        var bestCorner: Int? = nil
        var bestDist = hitRadius
        let d0 = hypot(viewPoint.x - tl.x, viewPoint.y - tl.y)
        if d0 <= bestDist { bestDist = d0; bestCorner = 0 }
        let d1 = hypot(viewPoint.x - tr.x, viewPoint.y - tr.y)
        if d1 <= bestDist { bestDist = d1; bestCorner = 1 }
        let d2 = hypot(viewPoint.x - br.x, viewPoint.y - br.y)
        if d2 <= bestDist { bestDist = d2; bestCorner = 2 }
        let d3 = hypot(viewPoint.x - bl.x, viewPoint.y - bl.y)
        if d3 <= bestDist { bestCorner = 3 }

        if let cornerIdx = bestCorner {
            return .scaleCorner(cornerIndex: cornerIdx)
        }

        let screenBox = CGRect(
            x: min(tl.x, br.x),
            y: min(tl.y, br.y),
            width: abs(br.x - tl.x),
            height: abs(br.y - tl.y)
        ).insetBy(dx: -10, dy: -10)
        if screenBox.contains(viewPoint) {
            return .translate
        }
        return .none
    }

    private func beginLassoDrag(mode: LassoDragMode, touch: UITouch, pagePt: CGPoint) {
        let bounds = bridge.lassoSelectedBounds().cgRect
        guard !bounds.isNull, !bounds.isEmpty else { return }

        activeStylusTouch = touch
        lassoDragMode = mode
        lassoStartBounds = bounds
        lassoStartTouchPage = pagePt
        lassoLastDetentIndex = 0
        lassoWasAtUnityScale = true
        hoverState.isVisible = false
        softImpact.prepare()
        store?.cancelPendingPageSave()
        store?.dismissPopoverIfNeeded()

        switch mode {
        case .translate:
            lassoPivotPage = CGPoint(x: bounds.midX, y: bounds.midY)
        case .rotate:
            lassoPivotPage = CGPoint(x: bounds.midX, y: bounds.midY)
            lassoStartAngle = atan2(pagePt.y - lassoPivotPage.y, pagePt.x - lassoPivotPage.x)
        case .scaleCorner(let cornerIndex):
            if bounds.width < 4 || bounds.height < 4 {
                lassoPivotPage = CGPoint(x: bounds.midX, y: bounds.midY)
            } else {
                switch cornerIndex {
                case 0: lassoPivotPage = CGPoint(x: bounds.maxX, y: bounds.maxY) // TL -> anchor BR
                case 1: lassoPivotPage = CGPoint(x: bounds.minX, y: bounds.maxY) // TR -> anchor BL
                case 2: lassoPivotPage = CGPoint(x: bounds.minX, y: bounds.minY) // BR -> anchor TL
                default: lassoPivotPage = CGPoint(x: bounds.maxX, y: bounds.minY) // BL -> anchor TR
                }
            }
            lassoStartVectorLen = max(hypot(pagePt.x - lassoPivotPage.x, pagePt.y - lassoPivotPage.y), 8.0)
        case .none:
            break
        }

        requestRedraw()
    }

    private func updateLassoDrag(pagePt: CGPoint) {
        let dirty: NotatorRect
        switch lassoDragMode {
        case .translate:
            let dx = Float(pagePt.x - lassoStartTouchPage.x)
            let dy = Float(pagePt.y - lassoStartTouchPage.y)
            dirty = bridge.lassoTransform(
                pivotX: Float(lassoPivotPage.x),
                pivotY: Float(lassoPivotPage.y),
                scaleX: 1.0,
                scaleY: 1.0,
                rotationRad: 0.0,
                dx: dx,
                dy: dy
            )

        case .scaleCorner:
            let currLen = max(hypot(pagePt.x - lassoPivotPage.x, pagePt.y - lassoPivotPage.y), 2.0)
            var scale = min(max(currLen / max(lassoStartVectorLen, 1.0), 0.15), 8.0)
            if abs(scale - 1.0) <= 0.03 {
                scale = 1.0
                if !lassoWasAtUnityScale {
                    lassoWasAtUnityScale = true
                    softImpact.impactOccurred(intensity: 0.45)
                }
            } else if abs(scale - 1.0) > 0.06 {
                lassoWasAtUnityScale = false
            }
            dirty = bridge.lassoTransform(
                pivotX: Float(lassoPivotPage.x),
                pivotY: Float(lassoPivotPage.y),
                scaleX: Float(scale),
                scaleY: Float(scale),
                rotationRad: 0.0,
                dx: 0.0,
                dy: 0.0
            )

        case .rotate:
            let currAngle = atan2(pagePt.y - lassoPivotPage.y, pagePt.x - lassoPivotPage.x)
            var deltaAngle = (currAngle - lassoStartAngle).remainder(dividingBy: 2.0 * .pi)
            let detentStep = CGFloat.pi / 12.0 // 15° steps; every 3rd step is a 45° cardinal detent
            let nearestIdx = Int((deltaAngle / detentStep).rounded())
            let nearestAngle = CGFloat(nearestIdx) * detentStep
            let isMajorDetent = (nearestIdx % 3 == 0)
            let threshold: CGFloat = (isMajorDetent ? 4.5 : 2.2) * .pi / 180.0
            if abs(deltaAngle - nearestAngle) <= threshold {
                deltaAngle = nearestAngle
                if lassoLastDetentIndex != nearestIdx {
                    lassoLastDetentIndex = nearestIdx
                    softImpact.impactOccurred(intensity: isMajorDetent ? 0.65 : 0.40)
                }
            } else {
                lassoLastDetentIndex = nil
            }
            dirty = bridge.lassoTransform(
                pivotX: Float(lassoPivotPage.x),
                pivotY: Float(lassoPivotPage.y),
                scaleX: 1.0,
                scaleY: 1.0,
                rotationRad: Float(deltaAngle),
                dx: 0.0,
                dy: 0.0
            )

        case .none:
            return
        }

        invalidateDirtyRect(dirty, pageId: currentPage.id)
        store?.notifyWritingStripContentChanged()
        notifyLassoBounds()
    }

    // MARK: - Direct 240Hz Apple Pencil Touch Pipeline

    private func acceptsDrawingTouch(_ touch: UITouch) -> Bool {
        if touch.type == .pencil { return true }
        return toolSettings.drawWithFinger && touch.type == .direct
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let deliveryTime = pencilLatencyRecorder == nil ? 0 : CACurrentMediaTime()
        store?.finishPaperReveal()
        store?.notebookZoom.interruptOpen(on: self)
        // Instant interruption: any touch (Pencil or finger) halts coasting/springing immediately
        if isCameraPhysicsActive {
            stopCameraPhysics()
            // A tap can stop a page jump without ever starting a pan. Ink chooses its
            // own page by contact point below, even when two sheets are visible.
            if !touches.contains(where: acceptsDrawingTouch) {
                syncActivePageForViewportCenter(deferPageOpen: true)
                finishCameraSettle()
                requestRedraw()
            }
        }

        // Wait for a completed tap. Panning or lifting a palm must never move ink.
        if store?.spaceInsertionPageID != nil { return }

        // 1. Direct finger touches on the visible straightedge take priority for ruler drag/rotate
        //    (independently of Apple Pencil so left hand can position ruler while Pencil draws along it).
        if straightedge.isVisible {
            var addedRulerTouch = false
            for touch in touches where touch.type == .direct && touch !== activeStylusTouch {
                if rulerTouches.count >= 2 || rulerTouches.contains(touch) { continue }
                let pt = touch.location(in: self)
                let pad: CGFloat = rulerTouches.isEmpty ? 14.0 : 160.0
                if straightedge.contains(viewPoint: pt, padding: pad) {
                    rulerTouches.append(touch)
                    addedRulerTouch = true
                }
            }
            if addedRulerTouch {
                rebaseRulerTouchBaseline()
                softImpact.prepare()
                store?.dismissPopoverIfNeeded()
                requestRedraw()
            }
        }

        let activeDirectCount = (event?.allTouches ?? touches).reduce(into: 0) { count, touch in
            if touch.type == .direct && touch.phase != .ended && touch.phase != .cancelled &&
                !rulerTouches.contains(touch)
            {
                count += 1
            }
        }

        // If a second direct finger lands during a finger stroke, cancel the transient stroke
        // so 2-finger pan/pinch/undo and 3-finger redo work without leaving stray ink dots.
        if let active = activeStylusTouch,
           active.type == .direct,
           lassoDragMode == .none,
           touches.contains(where: { $0 !== active && $0.type == .direct && !rulerTouches.contains($0) })
        {
            finishActiveStroke(cancelled: true, touch: active, event: nil)
            return
        }

        guard activeStylusTouch == nil, !(store?.isWritingStripStrokeActive ?? false) else { return }

        // 2. Lasso transform handles / selection drag (accepts Pencil OR single direct finger tapping selection/handles)
        if toolSettings.activeTool == .lasso && bridge.lassoSelectedCount() > 0 {
            if let lassoTouch = touches.first(where: {
                ($0.type == .pencil || ($0.type == .direct && activeDirectCount <= 1)) && !rulerTouches.contains($0)
            }) {
                let viewPt = lassoTouch.location(in: self)
                let hitMode = hitTestLassoHandle(viewPoint: viewPt)
                if hitMode != .none {
                    if lassoTouch.type == .pencil {
                        panGesture.isEnabled = false
                        panGesture.isEnabled = true
                        pinchGesture.isEnabled = false
                        pinchGesture.isEnabled = true
                    }
                    guard store?.commitActivePageOpenIfNeeded(for: currentPage.id) == true else { return }
                    let pagePt = screenToActivePage(viewPt)
                    beginLassoDrag(mode: hitMode, touch: lassoTouch, pagePt: pagePt)
                    return
                }
            }
        }

        // 3. Strict palm rejection: ignore direct palm touches when Pencil is active or finger drawing is off
        didStartFingerStrokeForCurrentTap = false
        guard let touch = touches.first(where: { acceptsDrawingTouch($0) && !rulerTouches.contains($0) }) else {
            return
        }

        guard touch.type != .direct || activeDirectCount < 2 else { return }

        // When drawing with finger, tapping while a popover or squeeze palette is open should
        // dismiss it cleanly rather than dropping an accidental ink dot onto the page.
        if touch.type == .direct,
           let store,
           store.activePopover != .none || store.isSqueezePaletteVisible
        {
            store.dismissPopoverIfNeeded()
            store.isSqueezePaletteVisible = false
            return
        }
        if touch.type == .direct {
            didStartFingerStrokeForCurrentTap = true
        }

        let now = CACurrentMediaTime()
        // Restore the camera if a palm nudged it just before Pencil touch-down.
        if touch.type == .pencil {
            // Cold contact has no preceding active frame to prefetch a drawable.
            if #available(iOS 18.0, *), let controller = uiUpdateLinkBox as? UIUpdateLinkController {
                controller.drawableFetcher.prefetchIfNeeded()
            }
            if PalmRejection.restoresPan(
                panning: isPanning, pinching: isAnyPinching,
                elapsed: now - panBeganTime, distance: panCumulativeDistance
            ) {
                camera.offset = cameraOffsetBeforePan
                rawCameraOffset = cameraOffsetBeforePan
                resetPullToAddIndicator()
            }
            panGesture.isEnabled = false
            panGesture.isEnabled = true
            pinchGesture.isEnabled = false
            pinchGesture.isEnabled = true
            singleFingerDoubleTap.isEnabled = false
            singleFingerDoubleTap.isEnabled = true
        }

        let viewPt = touch.location(in: self)

        // Seamless multi-page writing: hit-test touched page and ensure it is open in Rust BEFORE strokeBegin!
        let docPt = camera.screenToPage(viewPt)
        if let hitLayout = hitTestPageLayout(forDocPoint: docPt),
           hitLayout.index != activePageIndexInStack || hitLayout.page.id != currentPage.id
        {
            flushPendingFastStampToInvalidation()
            activePageIndexInStack = hitLayout.index
            currentPage = hitLayout.page
            let metrics = computeFitMetrics(for: usableViewportRect(), viewportWidth: bounds.width)
            fitPageZoom = metrics.fitPage
            fitWidthZoom = metrics.fitWidth
            store?.updateVisiblePageIndexDuringScroll(index: hitLayout.index)
        }
        guard store?.commitActivePageOpenIfNeeded(for: currentPage.id) == true else { return }

        // Clear any lingering lasso selection if starting a new lasso loop outside the selection
        if toolSettings.activeTool == .lasso && bridge.lassoSelectedCount() > 0 {
            bridge.lassoClear()
            store?.lassoSelectedCount = 0
            store?.lassoSelectionScreenRect = nil
        }

        // Detect straightedge snap edge on stroke start (240Hz zero-alloc edge lock for drawing tools)
        let canSnapToRuler = toolSettings.activeTool == .pen ||
            toolSettings.activeTool == .pencil ||
            toolSettings.activeTool == .highlighter
        if straightedge.isVisible && canSnapToRuler {
            activeRulerSnapEdge = straightedge.detectSnapEdge(viewPoint: viewPt, threshold: 20)
        } else {
            activeRulerSnapEdge = .none
        }

        let wasDisplayLoopIdleBeforeTouch = isDisplayLoopIdle
        activeStylusTouch = touch
        lassoDragMode = .none
        hoverState.isVisible = false
        activeStrokeStartTime = now
        didSnapCurrentStroke = false
        lastReportedAutoFade = false

        // Zero-latency ink-on-glass: cancel pending save and dismiss open popover immediately
        store?.cancelPendingPageSave()
        store?.dismissPopoverIfNeeded()

        lastStylusViewPoint = viewPt
        setStrokeActive(true)
        syncBrushToCore()

        let coalescedBegan = event?.coalescedTouches(for: touch)
        if toolSettings.activeTool == .eraser {
            eraserContact = (coalescedBegan?.last ?? touch).preciseLocation(in: self)
        }
        let res: NotatorStrokeUpdateResult
        if let coalesced = coalescedBegan, coalesced.count > 1 {
            let s0 = makeInputSample(from: coalesced[0], isPredicted: false)
            prediction.begin(s0)
            _ = bridge.strokeBegin(s0, zoom: camera.zoom)
            coalescedScratch.removeAll(keepingCapacity: true)
            for idx in 1..<coalesced.count {
                let s = makeInputSample(from: coalesced[idx], isPredicted: false)
                prediction.record(s)
                coalescedScratch.append(s)
            }
            res = bridge.strokeAppend(coalescedScratch)
        } else {
            let sample = makeInputSample(from: touch, isPredicted: false)
            prediction.begin(sample)
            res = bridge.strokeBegin(sample, zoom: camera.zoom)
        }
        #if NOTATOR_PEN_PREVIEW
        if touch.type == .pencil, toolSettings.activeTool == .pen, !isBenchmarkActive,
           store?.isScratchPaper != true, penPreview != nil, inputLoopMode == .uiUpdateLinkLowLatency, !toolSettings.isRulerVisible {
            PenPreviewApplication.activeCanvas = self
            penPreview?.begin(at: viewPt, timestamp: touch.timestamp)
        }
        #endif
        if let latencyRecorder = pencilLatencyRecorder, !isBenchmarkActive {
            if touch.type == .pencil {
                pencilStrokeSessionCounter &+= 1
                let nowTs = activeStrokeStartTime
                let idleGap = lastPencilStrokeEndTime == 0 || (nowTs - lastPencilStrokeEndTime) >= 0.25
                let isFirstContactAfterIdle = wasDisplayLoopIdleBeforeTouch || idleGap
                let lastSaveTs = store?.lastPageSaveCompletedTime ?? 0
                let isAfterSave = isFirstContactAfterIdle &&
                    lastSaveTs > 0 &&
                    lastSaveTs >= lastPencilStrokeEndTime &&
                    (nowTs - lastSaveTs) < 3.0
                recordPencilLatencyTimestamps(
                    touch: touch, deliveryTime: deliveryTime,
                    coalesced: coalescedBegan,
                    isFirstContactAfterIdle: isFirstContactAfterIdle,
                    isFirstContactAfterSave: isAfterSave
                )
            } else {
                latencyRecorder.recordExcludedNonPencilTouch()
            }
        }
        handleStrokeUpdate(res, viewPoint: viewPt)
        scheduleHoldToSnapCheck()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        let viewDelivery = pencilLatencyRecorder == nil ? 0 : CACurrentMediaTime()
        if !rulerTouches.isEmpty {
            for rTouch in rulerTouches where touches.contains(rTouch) {
                handleRulerTouchesMoved()
                break
            }
        }

        guard let touch = activeStylusTouch, touches.contains(touch) else { return }

        let viewPt = touch.location(in: self)
        let effectiveViewPt = activeRulerSnapEdge != .none
            ? straightedge.project(viewPoint: viewPt, onto: activeRulerSnapEdge)
            : viewPt
        let pagePt = screenToActivePage(effectiveViewPt)

        if lassoDragMode != .none {
            updateLassoDrag(pagePt: pagePt)
            return
        }

        // Capture full 240Hz coalesced samples (reusing pre-allocated scratch buffer -> 0 heap allocs)
        coalescedScratch.removeAll(keepingCapacity: true)
        let coalescedMoved = event?.coalescedTouches(for: touch)
        if toolSettings.activeTool == .eraser {
            eraserContact = (coalescedMoved?.last ?? touch).preciseLocation(in: self)
        }
        if let coalesced = coalescedMoved, !coalesced.isEmpty {
            for cTouch in coalesced {
                coalescedScratch.append(makeInputSample(from: cTouch, isPredicted: false))
            }
        } else {
            coalescedScratch.append(makeInputSample(from: touch, isPredicted: false))
        }
        let res = bridge.strokeAppend(coalescedScratch)

        if let latencyRecorder = pencilLatencyRecorder, !isBenchmarkActive {
            if touch.type == .pencil {
                #if NOTATOR_PEN_PREVIEW
                let deliveryTime = penPreview?.sampleTime == coalescedScratch.last?.timestamp && (penPreview?.arrivalTime ?? 0) > 0
                    ? (penPreview?.arrivalTime ?? viewDelivery) : viewDelivery
                #else
                let deliveryTime = viewDelivery
                #endif
                recordPencilLatencyTimestamps(
                    touch: touch, deliveryTime: deliveryTime,
                    coalesced: coalescedMoved,
                    isFirstContactAfterIdle: false,
                    isFirstContactAfterSave: false
                )
            } else {
                latencyRecorder.recordExcludedNonPencilTouch()
            }
        }

        #if NOTATOR_PEN_PREVIEW
        if #available(iOS 18.0, *), let penPreview, penPreview.isActive, touch.type == .pencil,
           let slot = penPreview.confirm(
               touch: touch, in: self, samples: coalescedScratch,
               bridge: bridge, batch: pendingPencilLatencyBatch, recorder: pencilLatencyRecorder
           ) {
            pendingPencilLatencyBatch.previewSlot = slot
        }
        #endif
        predictedScratch.removeAll(keepingCapacity: true)
        if toolSettings.reduceLatency {
            if let predicted = event?.predictedTouches(for: touch) {
                for pTouch in predicted {
                    guard pTouch.timestamp - touch.timestamp <= 1.0 / 60.0,
                          predictedScratch.count < 8 else { break }
                    predictedScratch.append(makeInputSample(from: pTouch, isPredicted: true))
                }
            }
            if let fallback = prediction.bridgeGap(
                after: coalescedScratch, zoom: camera.zoom, hasPrediction: !predictedScratch.isEmpty
            ) {
                predictedScratch.append(fallback)
            }
        }
        _ = bridge.strokeSetPredicted(predictedScratch)

        // Track movement in screen points for zoom-independent 350ms Hold-to-Snap stationary detector
        let dist = hypot(viewPt.x - lastStylusViewPoint.x, viewPt.y - lastStylusViewPoint.y)
        if dist > 3.5 {
            lastStylusViewPoint = viewPt
            if !didSnapCurrentStroke {
                scheduleHoldToSnapCheck()
            }
        }

        handleStrokeUpdate(res, viewPoint: viewPt)
    }

    override func touchesEstimatedPropertiesUpdated(_ touches: Set<UITouch>) {
        guard store?.isBenchmarkRunning != true else { return }
        // Batch delayed wireless Apple Pencil force/altitude/azimuth packets into ONE FFI call.
        // Only invalidate cached committed tiles when `committed_changed != 0`; active-stroke-only
        // updates trigger `requestRedraw()` with ZERO mid-stroke tile invalidations!
        estimatedScratch.removeAll(keepingCapacity: true)
        for touch in touches {
            guard touch.estimationUpdateIndex != nil else { continue }
            estimatedScratch.append(makeInputSample(from: touch, isPredicted: false))
        }
        guard !estimatedScratch.isEmpty else { return }

        let res = bridge.updateEstimatedSamples(estimatedScratch)
        if res.committed_changed != 0 && !res.dirty_rect.isEmpty {
            handleCommittedDirtyRect(res.dirty_rect, deferIfStrokeActive: true)
            if activeStylusTouch == nil {
                store?.scheduleDebouncedPageSave()
            }
            store?.notifyWritingStripContentChanged()
        } else if res.active_changed != 0 {
            requestRedraw()
            store?.notifyWritingStripContentChanged()
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if !rulerTouches.isEmpty {
            let before = rulerTouches.count
            rulerTouches.removeAll { touches.contains($0) }
            if rulerTouches.count != before {
                if !rulerTouches.isEmpty {
                    rebaseRulerTouchBaseline()
                }
                requestRedraw()
            }
        }
        if let touch = activeStylusTouch, touches.contains(touch) {
            finishActiveStroke(cancelled: false, touch: touch, event: event)
            return
        }
        recoverOutOfBoundsIfIdle()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if !rulerTouches.isEmpty {
            let before = rulerTouches.count
            rulerTouches.removeAll { touches.contains($0) }
            if rulerTouches.count != before {
                if !rulerTouches.isEmpty {
                    rebaseRulerTouchBaseline()
                }
                requestRedraw()
            }
        }
        if let touch = activeStylusTouch, touches.contains(touch) {
            finishActiveStroke(cancelled: true, touch: touch, event: event)
            return
        }
        recoverOutOfBoundsIfIdle()
    }

    private func recoverOutOfBoundsIfIdle() {
        guard !isPanning, !isAnyPinching, activeStylusTouch == nil, rulerTouches.isEmpty, !isCameraPhysicsActive else {
            return
        }
        let zoom = min(max(camera.zoom, minAllowedZoom), maxAllowedZoom)
        let range = clampedOffsetRange(for: zoom)
        guard zoom != camera.zoom || range.isOutOfBounds(camera.offset) else { return }
        let anchor = lastPinchCentroid
        let ratio = zoom / camera.zoom
        let offset = CGPoint(
            x: anchor.x + (camera.offset.x - anchor.x) * ratio,
            y: anchor.y + (camera.offset.y - anchor.y) * ratio
        )
        animateOrApplyCamera(targetZoom: zoom, targetOffset: range.clamp(offset), animated: true)
    }

    private func finishActiveStroke(cancelled: Bool, touch: UITouch, event: UIEvent?) {
        let deliveryTime = pencilLatencyRecorder == nil ? 0 : CACurrentMediaTime()
        defer {
            store?.finishTemporaryEraserStroke()
            recoverOutOfBoundsIfIdle()
        }
        holdSnapTimer.cancel()
        let now = CACurrentMediaTime()
        if touch.type == .pencil {
            lastPencilLiftTime = now
        }
        // Keep ProMotion display link warm for 450ms between letters/words (0% GPU while `!needsRender`).
        keepWarmUntil = now + 0.45
        #if NOTATOR_PEN_PREVIEW
        penPreview?.end()
        if PenPreviewApplication.activeCanvas === self { PenPreviewApplication.activeCanvas = nil }
        #endif
        activeStylusTouch = nil
        eraserContact = nil
        lastReportedAutoFade = false

        if lassoDragMode != .none {
            defer { handleViewportGeometryChangedIfNeeded() }
            lassoDragMode = .none
            activeRulerSnapEdge = .none
            let committed = bridge.lassoCommitTransform()
            if committed {
                store?.scheduleDebouncedPageSave()
                store?.refreshUndoRedoState()
            } else {
                store?.resumePendingPageSaveIfNeeded()
            }
            requestRedraw()
            store?.notifyWritingStripContentChanged()
            notifyLassoBounds()
            return
        }

        if cancelled {
            pendingPencilLatencyBatch.reset()
            activeRulerSnapEdge = .none
            let dirty = bridge.strokeCancel()
            setStrokeActive(false)
            invalidateDirtyRect(dirty, pageId: currentPage.id)
            store?.notifyWritingStripContentChanged()
            store?.resumePendingPageSaveIfNeeded()
            return
        }

        // Flush final real touch sample(s) before committing (while ruler snap lock is still active)
        let coalescedEnded = event?.coalescedTouches(for: touch)
        coalescedScratch.removeAll(keepingCapacity: true)
        if let coalesced = coalescedEnded, !coalesced.isEmpty {
            for cTouch in coalesced {
                coalescedScratch.append(makeInputSample(from: cTouch, isPredicted: false))
            }
        } else {
            coalescedScratch.append(makeInputSample(from: touch, isPredicted: false))
        }
        let tailRes = bridge.strokeAppend(coalescedScratch)
        if pencilLatencyRecorder != nil && !isBenchmarkActive && touch.type == .pencil {
            recordPencilLatencyTimestamps(
                touch: touch, deliveryTime: deliveryTime,
                coalesced: (coalescedEnded?.isEmpty == false) ? coalescedEnded : nil,
                isFirstContactAfterIdle: false,
                isFirstContactAfterSave: false
            )
        }
        if touch.type == .pencil {
            lastPencilStrokeEndTime = CACurrentMediaTime()
        }
        activeRulerSnapEdge = .none

        let scribbleSnapshotVertices = tailRes.scribble_active != 0 ? bridge.snapshotScribbleHighlightVertices() : []
        let res = bridge.strokeEnd()
        setStrokeActive(false)

        // Scribble-to-Erase committed -> trigger 140ms dissolve + soft haptic!
        if res.erased_by_scribble != 0 {
            if !scribbleSnapshotVertices.isEmpty {
                dissolvingGroups.append(
                    DissolvingVertices(
                        vertices: scribbleSnapshotVertices,
                        startTime: CACurrentMediaTime()
                    )
                )
            }
            softImpact.impactOccurred(intensity: 0.75)
        }

        if res.committed_changed != 0 {
            let canFastStamp = (res.erased_by_scribble == 0) &&
                (toolSettings.activeTool == .pen || toolSettings.activeTool == .pencil) &&
                !bridge.lastCommittedStrokeIsHighlighter()
            commitStrokeDirtyRect(res.dirty_rect, canFastStamp: canFastStamp, pageId: currentPage.id)
            store?.scheduleDebouncedPageSave()
        } else {
            requestRedraw()
            store?.resumePendingPageSaveIfNeeded()
        }
        store?.notifyWritingStripContentChanged()

        store?.refreshUndoRedoState()

        if toolSettings.activeTool == .lasso {
            notifyLassoBounds()
        } else if toolSettings.activeTool == .eraser && toolSettings.eraserAutoDeselect {
            store?.autoDeselectEraserIfNeeded()
        }
    }

    private func recordPencilLatencyTimestamps(
        touch: UITouch, deliveryTime: CFTimeInterval,
        coalesced: [UITouch]?,
        isFirstContactAfterIdle: Bool,
        isFirstContactAfterSave: Bool
    ) {
        var earliest = touch.timestamp
        var latest = touch.timestamp
        var count = 1
        if let coalesced, !coalesced.isEmpty {
            earliest = coalesced[0].timestamp
            latest = coalesced[0].timestamp
            count = coalesced.count
            for idx in 1..<coalesced.count {
                let ts = coalesced[idx].timestamp
                if ts < earliest { earliest = ts }
                if ts > latest { latest = ts }
            }
        }
        pendingPencilLatencyBatch.accumulate(
            earliestTimestamp: earliest,
            latestTimestamp: latest,
            deliveryTime: deliveryTime,
            strokeSessionId: pencilStrokeSessionCounter,
            isFirstContactAfterIdle: isFirstContactAfterIdle,
            isFirstContactAfterSave: isFirstContactAfterSave,
            sampleCount: count
        )
    }

    private func handleStrokeUpdate(_ res: NotatorStrokeUpdateResult, viewPoint: CGPoint) {
        if res.committed_changed != 0 {
            invalidateDirtyRect(res.dirty_rect, pageId: currentPage.id)
        } else {
            requestRedraw()
        }
        if store?.isWritingStripVisible == true {
            store?.notifyWritingStripContentChanged()
        }

        // Distraction-free auto-fade trigger: near top/bottom chrome or sustained > 1.2s.
        // Only notify store on state edge transition to eliminate 240Hz @Observable churn.
        let nearTop = viewPoint.y < (safeAreaInsets.top + 84)
        let nearBottom = viewPoint.y > (bounds.height - safeAreaInsets.bottom - 96)
        let sustained = (CACurrentMediaTime() - activeStrokeStartTime) > 1.2
        let editorPoint = CGPoint(x: viewPoint.x - safeAreaInsets.left, y: viewPoint.y - safeAreaInsets.top)
        let nearDock = store?.penDockFrame.insetBy(dx: -24, dy: -24).contains(editorPoint) == true
        let shouldFade = nearTop || nearBottom || nearDock || sustained
        if shouldFade && !lastReportedAutoFade {
            lastReportedAutoFade = true
            store?.setChromeAutoFaded(true)
        }
    }

    // MARK: - 350ms Hold-to-Snap Shape Timer (Angles + Grid Snapping)

    private func scheduleHoldToSnapCheck() {
        guard activeRulerSnapEdge == .none, toolSettings.canHoldToSnap else {
            holdSnapTimer.cancel()
            return
        }
        holdSnapTimer.restart()
    }

    private func snapHeldStroke() {
        guard activeStylusTouch != nil, !didSnapCurrentStroke else { return }
        let spacingPt = currentPage.template.spacingPoints
        let snapToGrid = toolSettings.snapShapesToGrid && spacingPt > 1
        let res = bridge.strokeHoldSnapEx(
            snapAngles: true,
            snapToGrid: snapToGrid,
            gridSpacingPt: spacingPt
        )
        if res.snapped_shape != NOTATOR_SHAPE_NONE {
            didSnapCurrentStroke = true
            lightImpact.impactOccurred(intensity: 0.7)
            requestRedraw()
        }
    }

    private func notifyLassoBounds() {
        let count = bridge.lassoSelectedCount()
        guard count > 0 else {
            store?.lassoSelectedCount = 0
            store?.lassoSelectionScreenRect = nil
            return
        }
        let pageRect = bridge.lassoSelectedBounds().cgRect
        guard !pageRect.isNull else {
            store?.lassoSelectedCount = 0
            store?.lassoSelectionScreenRect = nil
            return
        }
        let tl = activePageToScreen(pageRect.origin)
        let br = activePageToScreen(CGPoint(x: pageRect.maxX, y: pageRect.maxY))
        // Offset top edge above the 22pt rotation handle stem so the SwiftUI Lasso action pill clears the knob cleanly.
        let screenRect = CGRect(
            x: tl.x,
            y: tl.y - 26.0,
            width: br.x - tl.x,
            height: (br.y - tl.y) + 26.0
        )
        store?.lassoSelectedCount = count
        store?.lassoSelectionScreenRect = screenRect
    }

    // MARK: - UITouch -> NotatorInputSample (240Hz Zero-Alloc)

    private func makeInputSample(from touch: UITouch, isPredicted: Bool) -> NotatorInputSample {
        var viewPt = touch.preciseLocation(in: self)
        if activeRulerSnapEdge != .none {
            viewPt = straightedge.project(viewPoint: viewPt, onto: activeRulerSnapEdge)
        }
        let pagePt = screenToActivePage(viewPt)
        return NotatorTouchInput.makeSample(
            from: touch,
            in: self,
            pagePoint: pagePt,
            isPredicted: isPredicted
        )
    }
}

// MARK: - UIGestureRecognizerDelegate

extension MetalInkCanvasUIView: UIGestureRecognizerDelegate {
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        let isPanPinch = (gestureRecognizer === panGesture && otherGestureRecognizer === pinchGesture) ||
            (gestureRecognizer === pinchGesture && otherGestureRecognizer === panGesture)
        return isPanPinch
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // Only an explicit one-shot command may consume a Pencil tap.
        if touch.type == .pencil {
            return gestureRecognizer is UIHoverGestureRecognizer ||
                (gestureRecognizer === singleFingerWakeTap && store?.spaceInsertionPageID != nil)
        }

        // UIKit asks before touchesBegan gets to cancel a provisional finger stroke.
        if let active = activeStylusTouch, active.type != .pencil || touch.type != .direct {
            guard active.type == .direct, touch.type == .direct, touch !== active,
                  lassoDragMode == .none,
                  gestureRecognizer === pinchGesture || gestureRecognizer === panGesture else { return false }
        }

        if gestureRecognizer === singleFingerDoubleTap && !shouldAcceptDoubleTap() {
            return false
        }

        if touch.type == .direct {
            let protectWriting = (gestureRecognizer === panGesture && !toolSettings.drawWithFinger)
                || gestureRecognizer === singleFingerWakeTap || gestureRecognizer === singleFingerDoubleTap
            guard PalmRejection.allowsGesture(
                radius: touch.majorRadius, pencilDown: activeStylusTouch?.type == .pencil,
                pinching: gestureRecognizer === pinchGesture || isAnyPinching,
                protectWriting: protectWriting, hovering: hoverState.isVisible,
                sinceLift: CACurrentMediaTime() - lastPencilLiftTime
            ) else { return false }

            // When "Draw with Finger" is ON, don't let single-finger wake tap interfere with drawing dots
            if gestureRecognizer === singleFingerWakeTap && toolSettings.drawWithFinger &&
                store?.spaceInsertionPageID == nil {
                return false
            }

            let pt = touch.location(in: self)

            // Let direct touch pipeline own fingers on/around the visible straightedge ruler
            if straightedge.isVisible {
                let pad: CGFloat = rulerTouches.isEmpty ? 14.0 : 160.0
                if straightedge.contains(viewPoint: pt, padding: pad) {
                    return false
                }
            }

            // Let direct touch pipeline own single-finger Lasso handle/bounds drags while keeping 2-finger pinch alive.
            if toolSettings.activeTool == .lasso &&
                bridge.lassoSelectedCount() > 0 &&
                (gestureRecognizer === panGesture ||
                 gestureRecognizer === singleFingerDoubleTap ||
                 gestureRecognizer === singleFingerWakeTap) &&
                hitTestLassoHandle(viewPoint: pt) != .none
            {
                return false
            }
        }

        return true
    }
}

// MARK: - UIPencilInteractionDelegate (Double-Tap + iOS 17.5+ Pencil Pro Squeeze)

extension MetalInkCanvasUIView: UIPencilInteractionDelegate {
    func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
        performPencilAction(UIPencilInteraction.preferredTapAction, location: nil)
    }

    @available(iOS 17.5, *)
    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        performPencilAction(UIPencilInteraction.preferredTapAction, location: tap.hoverPose?.location)
    }

    @available(iOS 17.5, *)
    func pencilInteraction(
        _ interaction: UIPencilInteraction,
        didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze
    ) {
        guard squeeze.phase == .ended else { return }
        performPencilAction(UIPencilInteraction.preferredSqueezeAction, location: squeeze.hoverPose?.location)
    }

    func performPencilAction(_ action: UIPencilPreferredAction, location: CGPoint?) {
        guard let store, !store.isBenchmarkRunning, !store.isUsingTemporaryEraser,
              activeStylusTouch == nil, !store.isWritingStripStrokeActive else { return }
        let hoverAnchor = hoverState.isVisible
            ? hoverState.viewPosition
            : (store.writingStripHoverLocation(in: self) ?? CGPoint(x: bounds.midX, y: bounds.midY))
        if #available(iOS 17.5, *), action == .showContextualPalette {
            store.toggleSqueezePalette(at: location ?? hoverAnchor)
        } else {
            switch action {
            case .switchEraser:
                store.isSqueezePaletteVisible = false
                if store.toolSettings.activeTool == .eraser {
                    store.selectTool(store.previousTool == .eraser ? .pen : store.previousTool)
                } else {
                    store.selectTool(.eraser)
                }
            case .switchPrevious:
                store.isSqueezePaletteVisible = false
                store.selectTool(store.previousTool)
            case .showColorPalette:
                store.togglePencilPopover(.colorPalette(slotIndex: min(max(store.toolSettings.selectedQuickColorSlot, 0), 2)))
            case .showInkAttributes:
                let tool = store.toolSettings.activeTool
                if tool == .lasso {
                    store.toggleSqueezePalette(at: location ?? hoverAnchor)
                } else {
                    store.togglePencilPopover(.toolSettings(tool))
                }
            default:
                return
            }
        }
        selectionFeedback.selectionChanged()
    }
}

// MARK: - SwiftUI Bridge (`UIViewRepresentable`)

struct InkCanvasRepresentable: UIViewRepresentable {
    let store: NotatorStore
    let page: PageSummary
    let toolSettings: ToolSettings
    let dockEdge: DockEdge
    let writingStripReservedBottomHeight: CGFloat
    let canvasRevision: Int

    init(
        store: NotatorStore,
        page: PageSummary,
        toolSettings: ToolSettings,
        dockEdge: DockEdge,
        writingStripReservedBottomHeight: CGFloat = 0,
        canvasRevision: Int
    ) {
        self.store = store
        self.page = page
        self.toolSettings = toolSettings
        self.dockEdge = dockEdge
        self.writingStripReservedBottomHeight = writingStripReservedBottomHeight
        self.canvasRevision = canvasRevision
    }

    func makeUIView(context: Context) -> MetalInkCanvasUIView {
        let view = MetalInkCanvasUIView(store: store, page: page)
        view.isSwappedOnInputModeChange = true
        view.dockEdge = dockEdge
        view.writingStripReservedBottomHeight = writingStripReservedBottomHeight
        store.attachCanvasView(view)
        context.coordinator.lastRevision = canvasRevision
        return view
    }

    static func dismantleUIView(_ uiView: MetalInkCanvasUIView, coordinator: Coordinator) {
        uiView.tearDownInputLoops(retiringCanvas: true)
    }

    func updateUIView(_ uiView: MetalInkCanvasUIView, context: Context) {
        let incomingPages = store.activeNotebook?.pages ?? [page]
        uiView.updateDocument(pages: incomingPages, activePage: page)
        if uiView.toolSettings != toolSettings {
            uiView.toolSettings = toolSettings
        }
        if uiView.dockEdge != dockEdge {
            uiView.dockEdge = dockEdge
        }
        if abs(uiView.writingStripReservedBottomHeight - writingStripReservedBottomHeight) > 0.5 {
            uiView.writingStripReservedBottomHeight = writingStripReservedBottomHeight
        }
        if canvasRevision != context.coordinator.lastRevision {
            context.coordinator.lastRevision = canvasRevision
            uiView.invalidateAllTiles()
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator {
        var lastRevision: Int = 0
    }
}
