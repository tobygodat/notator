import CNotatorCore
import CoreGraphics
import Metal
import QuartzCore
import SwiftUI
import UIKit

/// Weak-target display link proxy for `WritingStripCanvasUIView` (prevents retain cycles).
@MainActor
private final class StripDisplayLinkProxy: NSObject {
    weak var owner: WritingStripCanvasUIView?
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
extension StripDisplayLinkProxy: CAMetalDisplayLinkDelegate {
    nonisolated func metalDisplayLink(
        _ link: CAMetalDisplayLink,
        needsUpdate update: CAMetalDisplayLink.Update
    ) {
        nonisolated(unsafe) let linkRef = link
        nonisolated(unsafe) let updateRef = update
        MainActor.assumeIsolated {
            self.owner?.handleMetalDisplayLink(linkRef, update: updateRef)
        }
    }
}
#endif

/// 240Hz Apple Pencil / finger magnified writing surface reusing `MetalInkRenderer` (and its
/// shared immutable PDF & composite `TileCache`) and feeding the exact shared `NotatorBridge`
/// ink, undo, and SQLite persistence pipeline with 120Hz demand-driven Metal rendering (0% idle GPU).
@MainActor
final class WritingStripCanvasUIView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }

    var metalLayer: CAMetalLayer {
        guard let layer = self.layer as? CAMetalLayer else {
            preconditionFailure("WritingStripCanvasUIView requires CAMetalLayer")
        }
        return layer
    }

    private let bridge: NotatorBridge
    private let renderer: MetalInkRenderer?
    private weak var store: NotatorStore?

    private(set) var currentPage: PageSummary
    private(set) var stripState: WritingStripState
    var toolSettings: ToolSettings {
        didSet {
            if oldValue != toolSettings {
                panGesture?.minimumNumberOfTouches = toolSettings.drawWithFinger ? 2 : 1
                syncBrushToCore()
                if hoverState.isVisible || eraserContact != nil {
                    requestRedraw()
                }
            }
        }
    }

    // Demand-driven display link (paused immediately when idle -> 0% GPU)
    private var displayLinkProxy: StripDisplayLinkProxy?
    private var needsRender: Bool = true
    private var lastLayoutSize: CGSize = .zero

    // Smooth critically-damped glide for auto-advance and manual step/return
    private static let glideOmega: CGFloat = 34.0
    private var glideTargetOrigin: CGPoint? = nil
    private var glideVelocity: CGPoint = .zero
    private var lastGlideTimestamp: CFTimeInterval = 0

    // Interaction state
    private var isPanning: Bool = false
    private var isPinching: Bool = false
    private var lockedTileZoom: CGFloat? = nil
    private var pinchStartZoom: CGFloat = WritingStripState.defaultZoom
    private var activeStylusTouch: UITouch?
    private var activeStrokeMinPageX: CGFloat = .greatestFiniteMagnitude
    private var activeStrokeMaxPageX: CGFloat = -.greatestFiniteMagnitude
    private var lastStylusPagePoint: CGPoint = .zero
    private var lastStylusMoveTime: CFTimeInterval = 0
    private var didSnapCurrentStroke: Bool = false
    private var holdSnapWorkItem: DispatchWorkItem?
    private var autoAdvanceWorkItem: DispatchWorkItem?
    private var scribbleSnapshotVertices: [NotatorInkVertex] = []
    private var coalescedScratch: [NotatorInputSample] = []
    private var prediction = PencilPrediction()
    private var predictedScratch: [NotatorInputSample] = []
    private var estimatedScratch: [NotatorInputSample] = []
    private var dissolvingGroups: [DissolvingVertices] = []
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

    // Right-hand auto-advance zone indicator layers (pure CALayers -> zero hit-test interference)
    private let advanceZoneFillLayer = CALayer()
    private let advanceZoneDividerLayer = CAShapeLayer()

    // Haptics
    private let lightImpact = UIImpactFeedbackGenerator(style: .light)
    private let softImpact = UIImpactFeedbackGenerator(style: .soft)
    private let selectionFeedback = UISelectionFeedbackGenerator()

    // Gesture recognizers
    private var panGesture: UIPanGestureRecognizer!
    private var pinchGesture: UIPinchGestureRecognizer!
    private var twoFingerUndoTap: UITapGestureRecognizer!
    private var threeFingerRedoTap: UITapGestureRecognizer!
    private var hoverGesture: UIHoverGestureRecognizer!

    private var isAnimatingGlide: Bool { glideTargetOrigin != nil }
    private var isUserInteracting: Bool {
        activeStylusTouch != nil || isPanning || isPinching || isAnimatingGlide
    }

    init(store: NotatorStore, page: PageSummary) {
        self.bridge = store.bridge
        self.renderer = store.renderer
        self.store = store
        self.currentPage = page
        self.toolSettings = store.toolSettings
        self.stripState = WritingStripState.initial(
            for: page,
            stripViewSize: CGSize(width: 720, height: 180),
            zoom: store.writingStripZoom,
            isAutoAdvanceEnabled: store.writingStripAutoAdvance,
            savedOrigin: store.savedWritingStripOrigin(for: page.id)
        )
        super.init(frame: .zero)

        isMultipleTouchEnabled = true
        isOpaque = true
        clipsToBounds = true
        contentMode = .redraw

        coalescedScratch.reserveCapacity(32)
        predictedScratch.reserveCapacity(16)
        estimatedScratch.reserveCapacity(32)
        scribbleSnapshotVertices.reserveCapacity(512)

        configureMetalLayer()
        configureAdvanceZoneLayers()
        configureGestures()
        configureDisplayLink()
        syncBrushToCore()

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: WritingStripCanvasUIView, _) in
            self.updateAdvanceZoneColors()
            self.requestRedraw()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Lifecycle & Teardown

    private func configureMetalLayer() {
        let ml = metalLayer
        ml.device = renderer?.device ?? MTLCreateSystemDefaultDevice()
        ml.pixelFormat = .bgra8Unorm
        ml.framebufferOnly = true
        ml.presentsWithTransaction = false
        ml.maximumDrawableCount = 2
        ml.contentsScale = UIScreen.main.scale
    }

    private func configureAdvanceZoneLayers() {
        advanceZoneFillLayer.actions = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "hidden": NSNull()]
        advanceZoneDividerLayer.actions = ["path": NSNull(), "hidden": NSNull()]
        advanceZoneDividerLayer.lineWidth = 1.0
        advanceZoneDividerLayer.lineDashPattern = [4, 4]
        advanceZoneDividerLayer.fillColor = nil
        layer.addSublayer(advanceZoneFillLayer)
        layer.addSublayer(advanceZoneDividerLayer)
        updateAdvanceZoneColors()
    }

    private func updateAdvanceZoneColors() {
        let isDark = traitCollection.userInterfaceStyle == .dark ||
            (!currentPage.hasPDFBackground && currentPage.paperSurface.isDark)
        let accent = UIColor(hex: 0xD97757)
        advanceZoneFillLayer.backgroundColor = accent.withAlphaComponent(isDark ? 0.11 : 0.065).cgColor
        advanceZoneDividerLayer.strokeColor = accent.withAlphaComponent(isDark ? 0.55 : 0.42).cgColor
    }

    private func updateAdvanceZoneGeometry() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let end = stripState.maxOrigin(for: bounds.size)
        let atBottomRight = stripState.windowOrigin.x >= end.x - 4 &&
            end.y - stripState.windowOrigin.y < stripState.pageMetrics.lineHeight * 0.75
        let showZone = stripState.isAutoAdvanceEnabled && !atBottomRight && bounds.width > 40 && bounds.height > 20
        advanceZoneFillLayer.isHidden = !showZone
        advanceZoneDividerLayer.isHidden = !showZone
        if showZone {
            let splitX = min(max(stripState.advanceZoneViewX(for: bounds.size), 0), bounds.width)
            if advanceZoneFillLayer.frame.minX == splitX, advanceZoneFillLayer.frame.maxX == bounds.width,
               advanceZoneFillLayer.frame.height == bounds.height {
                CATransaction.commit()
                return
            }
            advanceZoneFillLayer.frame = CGRect(
                x: splitX,
                y: 0,
                width: max(0, bounds.width - splitX),
                height: bounds.height
            )
            let linePath = UIBezierPath()
            linePath.move(to: CGPoint(x: splitX, y: 0))
            linePath.addLine(to: CGPoint(x: splitX, y: bounds.height))
            advanceZoneDividerLayer.path = linePath.cgPath
        }
        CATransaction.commit()
    }

    private func configureDisplayLink() {
        let proxy = StripDisplayLinkProxy()
        proxy.owner = self
        #if !targetEnvironment(simulator)
        let link = CAMetalDisplayLink(metalLayer: metalLayer)
        link.delegate = proxy
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 120, maximum: 120, preferred: 120)
        link.preferredFrameLatency = 1.0
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        proxy.metalDisplayLink = link
        #else
        let link = CADisplayLink(target: proxy, selector: #selector(StripDisplayLinkProxy.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 120, maximum: 120, preferred: 120)
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        proxy.displayLink = link
        #endif
        self.displayLinkProxy = proxy
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            hoverState = .init()
            cancelActiveStrokeIfNeeded()
            cancelTimers()
            stopGlide()
            displayLinkProxy?.stop()
            displayLinkProxy = nil
        } else if displayLinkProxy == nil {
            configureDisplayLink()
            requestRedraw()
        }
    }

    func tearDown() {
        hoverState = .init()
        cancelActiveStrokeIfNeeded()
        cancelTimers()
        stopGlide()
        lockedTileZoom = nil
        displayLinkProxy?.stop()
        displayLinkProxy = nil
        store?.notifyWritingStripTargetRectChanged(nil, pageId: nil)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = window?.screen.scale ?? UIScreen.main.scale
        metalLayer.contentsScale = scale
        let drawableW = max(1, (bounds.width * scale).rounded())
        let drawableH = max(1, (bounds.height * scale).rounded())
        if metalLayer.drawableSize.width != drawableW || metalLayer.drawableSize.height != drawableH {
            metalLayer.drawableSize = CGSize(width: drawableW, height: drawableH)
        }

        if bounds.size != lastLayoutSize, bounds.width > 10, bounds.height > 10 {
            cancelAutoAdvanceTimer()
            let oldSize = lastLayoutSize
            lastLayoutSize = bounds.size
            if oldSize.width > 10, oldSize.height > 10 {
                stripState.adaptToLayoutChange(oldStripViewSize: oldSize, newStripViewSize: bounds.size)
            } else {
                let saved = store?.savedWritingStripOrigin(for: currentPage.id)
                stripState = WritingStripState.initial(
                    for: currentPage,
                    stripViewSize: bounds.size,
                    zoom: stripState.zoom,
                    isAutoAdvanceEnabled: stripState.isAutoAdvanceEnabled,
                    savedOrigin: saved
                )
            }
            updateAdvanceZoneGeometry()
            publishTargetRectToMainCanvas(ensureVisible: false)
        }
        requestRedraw()
    }

    // MARK: - Store & External Synchronization

    func requestRedraw() {
        needsRender = true
        if displayLinkProxy?.isPaused == true {
            displayLinkProxy?.isPaused = false
        }
    }

    func syncFromStore(
        page: PageSummary,
        toolSettings: ToolSettings,
        isAutoAdvanceEnabled: Bool,
        targetZoom: CGFloat
    ) {
        let pageIdChanged = page.id != currentPage.id
        let pageAppearanceChanged = page.paperSurface != currentPage.paperSurface ||
            page.template != currentPage.template ||
            page.pdfAssetId != currentPage.pdfAssetId ||
            page.pdfPageIndex != currentPage.pdfPageIndex ||
            page.canvasWidthPoints != currentPage.canvasWidthPoints ||
            page.heightPoints != currentPage.heightPoints

        if pageIdChanged {
            cancelActiveStrokeIfNeeded()
            cancelTimers()
            stopGlide()
            currentPage = page
            let viewSize = bounds.width > 10 ? bounds.size : CGSize(width: 720, height: 180)
            stripState = WritingStripState.initial(
                for: page,
                stripViewSize: viewSize,
                zoom: targetZoom,
                isAutoAdvanceEnabled: isAutoAdvanceEnabled,
                savedOrigin: store?.savedWritingStripOrigin(for: page.id)
            )
            updateAdvanceZoneColors()
            updateAdvanceZoneGeometry()
            syncBrushToCore()
            publishTargetRectToMainCanvas(ensureVisible: false)
            requestRedraw()
        } else if pageAppearanceChanged {
            currentPage = page
            stripState.pageSize = CGSize(
                width: CGFloat(max(page.canvasWidthPoints, 100)),
                height: CGFloat(max(page.heightPoints, 100))
            )
            stripState.template = page.template
            stripState.hasPDFBackground = page.hasPDFBackground
            if bounds.width > 10, bounds.height > 10 {
                stripState.clampOrigin(for: bounds.size)
            }
            updateAdvanceZoneColors()
            updateAdvanceZoneGeometry()
            syncBrushToCore()
            publishTargetRectToMainCanvas(ensureVisible: false)
            requestRedraw()
        }

        if self.toolSettings != toolSettings {
            self.toolSettings = toolSettings
        }

        if stripState.isAutoAdvanceEnabled != isAutoAdvanceEnabled {
            stripState.isAutoAdvanceEnabled = isAutoAdvanceEnabled
            if !isAutoAdvanceEnabled {
                cancelAutoAdvanceTimer()
            }
            updateAdvanceZoneGeometry()
            publishTargetRectToMainCanvas(ensureVisible: false)
            requestRedraw()
        }

        if !isPinching && abs(stripState.zoom - targetZoom) > 0.02 {
            let viewSize = bounds.width > 10 ? bounds.size : CGSize(width: 720, height: 180)
            let center = CGPoint(x: viewSize.width * 0.5, y: viewSize.height * 0.5)
            cancelAutoAdvanceTimer()
            stopGlide()
            stripState.setZoom(targetZoom, anchorViewPoint: center, stripViewSize: viewSize)
            store?.saveWritingStripOrigin(stripState.windowOrigin, for: currentPage.id)
            updateAdvanceZoneGeometry()
            publishTargetRectToMainCanvas(ensureVisible: false)
            requestRedraw()
        }
    }

    func stepHorizontal(direction: CGFloat) {
        guard bounds.width > 10, bounds.height > 10 else { return }
        cancelAutoAdvanceTimer()
        let target = stripState.horizontalStepTarget(direction: direction, stripViewSize: bounds.size)
        if hypot(target.x - stripState.windowOrigin.x, target.y - stripState.windowOrigin.y) < 1.0 {
            selectionFeedback.selectionChanged()
            return
        }
        lightImpact.impactOccurred(intensity: 0.4)
        glideOrigin(to: target, animated: true, ensureMainCanvasVisible: true)
    }

    func returnToNextLine() {
        guard bounds.width > 10, bounds.height > 10 else { return }
        cancelAutoAdvanceTimer()
        let (target, reachedBottom) = stripState.returnToNextLineTarget(stripViewSize: bounds.size)
        if reachedBottom,
           let store,
           let pages = store.activeNotebook?.pages,
           store.activePageIndex + 1 < pages.count
        {
            lightImpact.impactOccurred(intensity: 0.5)
            store.selectPage(at: store.activePageIndex + 1)
            return
        }
        lightImpact.impactOccurred(intensity: 0.45)
        glideOrigin(to: target, animated: true, ensureMainCanvasVisible: true)
    }

    /// Called when the user drags the terracotta target box directly on the full page above.
    func applyExternalPageDelta(_ deltaPage: CGPoint, finished: Bool) {
        guard bounds.width > 10, bounds.height > 10 else { return }
        cancelAutoAdvanceTimer()
        stopGlide()
        let next = CGPoint(
            x: stripState.windowOrigin.x + deltaPage.x,
            y: stripState.windowOrigin.y + deltaPage.y
        )
        stripState.moveOrigin(to: next, stripViewSize: bounds.size, updateReturnMargin: finished)
        store?.saveWritingStripOrigin(stripState.windowOrigin, for: currentPage.id)
        updateAdvanceZoneGeometry()
        publishTargetRectToMainCanvas(ensureVisible: false)
        requestRedraw()
    }

    func cancelActiveStrokeIfNeeded() {
        guard activeStylusTouch != nil else { return }
        cancelHoldToSnapTimer()
        activeStylusTouch = nil
        eraserContact = nil
        _ = bridge.strokeSetPredicted([])
        let dirty = bridge.strokeCancel()
        scribbleSnapshotVertices.removeAll(keepingCapacity: true)
        store?.handleWritingStripStrokeCancelled(dirtyRect: dirty, pageId: currentPage.id)
        requestRedraw()
    }

    /// Programmatic / testable stroke helper that drives the exact strip-view -> page-coordinate
    /// conversion and shared `NotatorBridge` + `NotatorStore` commit/undo/auto-advance pipeline.
    @discardableResult
    func commitSyntheticStripStroke(
        viewPoints: [CGPoint],
        force: Float = 0.65,
        timestampStart: TimeInterval = 1.0,
        evaluateAutoAdvanceNow: Bool = false
    ) -> WritingStripAdvanceDecision {
        guard viewPoints.count >= 2, bounds.width > 10, bounds.height > 10 else {
            return .none
        }
        guard store?.commitActivePageOpenIfNeeded(for: currentPage.id) == true else { return .none }
        pauseAdvanceForWriting()
        syncBrushToCore()
        store?.cancelPendingPageSave()
        store?.handleWritingStripStrokeBegan()

        let cam = stripState.camera(for: bounds.size)
        activeStrokeMinPageX = .greatestFiniteMagnitude
        activeStrokeMaxPageX = -.greatestFiniteMagnitude

        func makeSample(_ pt: CGPoint, idx: Int) -> NotatorInputSample {
            let pagePt = cam.screenToPage(pt)
            recordStrokePageX(pagePt.x)
            return NotatorInputSample(
                x: Float(pagePt.x),
                y: Float(pagePt.y),
                timestamp: timestampStart + Double(idx) * (1.0 / 120.0),
                force: force,
                altitude: Float.pi * 0.4,
                azimuth_x: 1,
                azimuth_y: 0,
                roll_angle: 0,
                estimation_id: 0,
                is_predicted: 0,
                _pad: (0, 0, 0, 0, 0, 0, 0)
            )
        }

        _ = bridge.strokeBegin(makeSample(viewPoints[0], idx: 0), zoom: cam.zoom)
        if viewPoints.count > 1 {
            var tail: [NotatorInputSample] = []
            tail.reserveCapacity(viewPoints.count - 1)
            for idx in 1..<viewPoints.count {
                tail.append(makeSample(viewPoints[idx], idx: idx))
            }
            _ = bridge.strokeAppend(tail)
        }
        let res = bridge.strokeEnd()
        store?.handleWritingStripStrokeEnded(
            dirtyRect: res.dirty_rect,
            committedChanged: res.committed_changed != 0,
            pageId: currentPage.id
        )
        requestRedraw()

        guard res.erased_by_scribble == 0,
              toolSettings.activeTool == .pen || toolSettings.activeTool == .pencil || toolSettings.activeTool == .highlighter
        else {
            return .none
        }

        let decision = stripState.evaluateAutoAdvance(
            strokeMinPageX: activeStrokeMinPageX,
            strokeMaxPageX: activeStrokeMaxPageX,
            stripViewSize: bounds.size
        )
        if evaluateAutoAdvanceNow {
            switch decision {
            case .none:
                break
            case .slideRight(let target), .nextLine(let target):
                glideOrigin(to: target, animated: false, ensureMainCanvasVisible: true)
            }
        }
        return decision
    }

    // MARK: - Glide Physics & DisplayLink Frame Loop

    private func glideOrigin(to target: CGPoint, animated: Bool, ensureMainCanvasVisible: Bool) {
        let clamped = stripState.clampedOrigin(target, for: bounds.size)
        store?.saveWritingStripOrigin(clamped, for: currentPage.id)

        let shouldAnimate = animated && !UIAccessibility.isReduceMotionEnabled &&
            hypot(clamped.x - stripState.windowOrigin.x, clamped.y - stripState.windowOrigin.y) > 0.5

        if shouldAnimate {
            glideVelocity = .zero
            glideTargetOrigin = clamped
            lastGlideTimestamp = 0
            requestRedraw()
        } else {
            stopGlide()
            stripState.windowOrigin = clamped
            updateAdvanceZoneGeometry()
            publishTargetRectToMainCanvas(ensureVisible: ensureMainCanvasVisible)
            requestRedraw()
        }
    }

    private func stopGlide() {
        glideTargetOrigin = nil
        glideVelocity = .zero
        lastGlideTimestamp = 0
    }

    private func pauseAdvanceForWriting() {
        cancelAutoAdvanceTimer()
        guard isAnimatingGlide else { return }
        // Freeze the visible paper at contact instead of jumping to an unseen destination.
        stopGlide()
        store?.saveWritingStripOrigin(stripState.windowOrigin, for: currentPage.id)
    }

    private func stepGlidePhysics(targetTimestamp: CFTimeInterval, frameDuration: CFTimeInterval) {
        guard let target = glideTargetOrigin else { return }
        let rawDt: CFTimeInterval = if lastGlideTimestamp > 0 {
            targetTimestamp - lastGlideTimestamp
        } else {
            frameDuration > 0 ? frameDuration : (1.0 / 120.0)
        }
        let dt = CGFloat(min(max(rawDt, 1.0 / 240.0), 1.0 / 30.0))
        lastGlideTimestamp = targetTimestamp

        var x = stripState.windowOrigin.x
        var y = stripState.windowOrigin.y
        Self.stepCriticallyDampedSpring(value: &x, velocity: &glideVelocity.x, target: target.x, omega: Self.glideOmega, dt: dt)
        Self.stepCriticallyDampedSpring(value: &y, velocity: &glideVelocity.y, target: target.y, omega: Self.glideOmega, dt: dt)
        stripState.windowOrigin = stripState.clampedOrigin(CGPoint(x: x, y: y), for: bounds.size)

        let settled = hypot(stripState.windowOrigin.x - target.x, stripState.windowOrigin.y - target.y) < 0.25 &&
            hypot(glideVelocity.x, glideVelocity.y) < 6.0

        if settled {
            stripState.windowOrigin = target
            stopGlide()
            publishTargetRectToMainCanvas(ensureVisible: true)
        } else {
            publishTargetRectToMainCanvas(ensureVisible: false)
        }
        updateAdvanceZoneGeometry()
        needsRender = true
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

    private func publishTargetRectToMainCanvas(ensureVisible: Bool) {
        guard bounds.width > 10, bounds.height > 10 else { return }
        let rect = stripState.targetRectInPage(for: bounds.size)
        store?.notifyWritingStripTargetRectChanged(
            rect,
            pageId: currentPage.id,
            ensureVisibleOnMainCanvas: ensureVisible
        )
    }

    #if !targetEnvironment(simulator)
    func handleMetalDisplayLink(_ link: CAMetalDisplayLink, update: CAMetalDisplayLink.Update) {
        let now = CACurrentMediaTime()
        let presentationTs = update.targetPresentationTimestamp
        let frameDur = presentationTs > update.targetTimestamp
            ? max(presentationTs - update.targetTimestamp, 1.0 / 120.0)
            : (1.0 / 120.0)

        stepFrameAndRender(
            presentationTimestamp: presentationTs,
            frameDuration: frameDur,
            now: now,
            preacquiredDrawable: update.drawable,
            pause: { link.isPaused = true }
        )
    }
    #else
    func handleSimulatorDisplayLink(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        let frameDur = link.targetTimestamp > link.timestamp
            ? (link.targetTimestamp - link.timestamp)
            : link.duration

        stepFrameAndRender(
            presentationTimestamp: link.targetTimestamp,
            frameDuration: frameDur,
            now: now,
            preacquiredDrawable: nil,
            pause: { link.isPaused = true }
        )
    }
    #endif

    private func stepFrameAndRender(
        presentationTimestamp: CFTimeInterval,
        frameDuration: CFTimeInterval,
        now: CFTimeInterval,
        preacquiredDrawable: CAMetalDrawable?,
        pause: () -> Void
    ) {
        stepGlidePhysics(targetTimestamp: presentationTimestamp, frameDuration: frameDuration)

        let hadDissolves = !dissolvingGroups.isEmpty
        dissolvingGroups.removeAll { $0.progress(at: now) >= 1.0 }
        let animatingDissolve = !dissolvingGroups.isEmpty

        if needsRender || animatingDissolve || hadDissolves {
            needsRender = false
            drawFrame(now: now, preacquiredDrawable: preacquiredDrawable)
        }

        let shouldStayAwake = needsRender || isUserInteracting || animatingDissolve || hoverState.isVisible
        if !shouldStayAwake {
            pause()
        }
    }

    private func drawFrame(now: CFTimeInterval, preacquiredDrawable: CAMetalDrawable?) {
        guard let renderer, bounds.width > 1, bounds.height > 1 else { return }
        let isDark = traitCollection.userInterfaceStyle == .dark
        let deskHex: UInt32 = isDark ? 0x141413 : 0xF2F0E8
        let camera = stripState.camera(for: bounds.size)
        let pageLayout = PageLayoutFrame(
            page: currentPage,
            docFrame: CGRect(
                x: 0,
                y: 0,
                width: CGFloat(max(currentPage.canvasWidthPoints, 100)),
                height: CGFloat(max(currentPage.heightPoints, 100))
            ),
            index: 0
        )

        let state = MetalInkRenderer.FrameState(
            page: currentPage,
            pageLayouts: [pageLayout],
            activePageIndex: 0,
            camera: camera,
            viewSize: bounds.size,
            contentScale: metalLayer.contentsScale,
            deskColor: Color.rgbaFloat(hex: deskHex),
            bridge: bridge,
            dissolvingVertices: dissolvingGroups,
            hoverState: cursorState,
            straightedge: StraightedgeState(isVisible: false),
            isDarkAppearance: isDark,
            toolSettings: toolSettings,
            currentTime: now,
            lockedTileZoom: lockedTileZoom,
            isWriting: activeStylusTouch != nil,
            allowTilePrefetch: false,
            pruneCache: false,
            allowPDFDetailUpgrade: false,
            benchmarkFrameId: -1
        )
        let metrics = renderer.render(
            into: metalLayer,
            preacquiredDrawable: preacquiredDrawable,
            state: state
        )
        if metrics.deferredForGPU || metrics.hasRemainingDirtyTiles { needsRender = true }
    }

    private func syncBrushToCore() {
        let effectiveSurface: NotatorTokens.PaperSurface = currentPage.hasPDFBackground
            ? .purePaper
            : currentPage.paperSurface
        bridge.setBrush(toolSettings.toCBrushConfig(for: effectiveSurface))
    }

    // MARK: - Gestures (Pan, Pinch Zoom, 2/3-Finger Undo/Redo, 120Hz Hover, Pencil Interaction)

    private func configureGestures() {
        panGesture = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        panGesture.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        panGesture.minimumNumberOfTouches = toolSettings.drawWithFinger ? 2 : 1
        panGesture.maximumNumberOfTouches = 2
        panGesture.delegate = self
        addGestureRecognizer(panGesture)

        pinchGesture = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinchGesture.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        pinchGesture.delegate = self
        addGestureRecognizer(pinchGesture)

        twoFingerUndoTap = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap))
        twoFingerUndoTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        twoFingerUndoTap.numberOfTouchesRequired = 2
        twoFingerUndoTap.numberOfTapsRequired = 1
        twoFingerUndoTap.delegate = self
        addGestureRecognizer(twoFingerUndoTap)

        threeFingerRedoTap = UITapGestureRecognizer(target: self, action: #selector(handleThreeFingerTap))
        threeFingerRedoTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        threeFingerRedoTap.numberOfTouchesRequired = 3
        threeFingerRedoTap.numberOfTapsRequired = 1
        threeFingerRedoTap.delegate = self
        addGestureRecognizer(threeFingerRedoTap)

        hoverGesture = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
        addGestureRecognizer(hoverGesture)
    }

    func activeHoverLocation(in targetView: UIView) -> CGPoint? {
        guard hoverState.isVisible else { return nil }
        return convert(hoverState.viewPosition, to: targetView)
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        if toolSettings.drawWithFinger && recognizer.numberOfTouches < 2 && recognizer.state == .began {
            return
        }
        guard activeStylusTouch == nil else { return }

        switch recognizer.state {
        case .began:
            isPanning = true
            cancelAutoAdvanceTimer()
            stopGlide()
            recognizer.setTranslation(.zero, in: self)
            store?.dismissPopoverIfNeeded()

        case .changed:
            guard !isPinching else {
                recognizer.setTranslation(.zero, in: self)
                return
            }
            let deltaView = recognizer.translation(in: self)
            recognizer.setTranslation(.zero, in: self)
            let invZoom = 1.0 / max(stripState.zoom, 0.1)
            let nextOrigin = CGPoint(
                x: stripState.windowOrigin.x - deltaView.x * invZoom,
                y: stripState.windowOrigin.y - deltaView.y * invZoom
            )
            stripState.moveOrigin(to: nextOrigin, stripViewSize: bounds.size, updateReturnMargin: false)
            updateAdvanceZoneGeometry()
            publishTargetRectToMainCanvas(ensureVisible: false)
            requestRedraw()

        case .ended, .cancelled, .failed:
            isPanning = false
            stripState.moveOrigin(to: stripState.windowOrigin, stripViewSize: bounds.size, updateReturnMargin: true)
            store?.saveWritingStripOrigin(stripState.windowOrigin, for: currentPage.id)
            publishTargetRectToMainCanvas(ensureVisible: true)
            requestRedraw()

        default:
            break
        }
    }

    @objc private func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
        guard activeStylusTouch == nil else { return }

        switch recognizer.state {
        case .began:
            isPinching = true
            lockedTileZoom = stripState.zoom
            cancelAutoAdvanceTimer()
            stopGlide()
            pinchStartZoom = stripState.zoom
            recognizer.scale = 1.0
            store?.dismissPopoverIfNeeded()

        case .changed:
            guard recognizer.numberOfTouches == 2 else { return }
            let anchor = recognizer.location(in: self)
            let targetZoom = WritingStripState.clampedZoom(pinchStartZoom * recognizer.scale)
            stripState.setZoom(targetZoom, anchorViewPoint: anchor, stripViewSize: bounds.size)
            store?.updateWritingStripZoomFromPinch(stripState.zoom)
            updateAdvanceZoneGeometry()
            publishTargetRectToMainCanvas(ensureVisible: false)
            requestRedraw()

        case .ended, .cancelled, .failed:
            isPinching = false
            lockedTileZoom = nil
            store?.updateWritingStripZoomFromPinch(stripState.zoom)
            store?.saveWritingStripOrigin(stripState.windowOrigin, for: currentPage.id)
            publishTargetRectToMainCanvas(ensureVisible: false)
            requestRedraw()

        default:
            break
        }
    }

    @objc private func handleTwoFingerTap() {
        if let active = activeStylusTouch, active.type == .direct {
            cancelActiveStrokeIfNeeded()
        }
        guard activeStylusTouch == nil else { return }
        selectionFeedback.selectionChanged()
        store?.performUndo(showWhisperIfHidden: true)
    }

    @objc private func handleThreeFingerTap() {
        if let active = activeStylusTouch, active.type == .direct {
            cancelActiveStrokeIfNeeded()
        }
        guard activeStylusTouch == nil else { return }
        selectionFeedback.selectionChanged()
        store?.performRedo(showWhisperIfHidden: true)
    }

    @objc private func handleHover(_ recognizer: UIHoverGestureRecognizer) {
        switch recognizer.state {
        case .began, .changed:
            guard eraserContact == nil else { return }
            let viewPt = recognizer.location(in: self)
            hoverState.isVisible = true
            hoverState.viewPosition = viewPt
            hoverState.altitude = recognizer.altitudeAngle
            hoverState.azimuth = recognizer.azimuthAngle(in: self)
            hoverState.zOffset = recognizer.zOffset
            if #available(iOS 17.5, *) {
                hoverState.rollAngle = recognizer.rollAngle
            } else {
                hoverState.rollAngle = 0
            }

            requestRedraw()

        case .ended, .cancelled, .failed:
            hoverState.isVisible = false
            requestRedraw()

        default:
            break
        }
    }

    // MARK: - 240Hz Direct Apple Pencil / Finger Input Pipeline (Shared Rust Engine)

    private func acceptsDrawingTouch(_ touch: UITouch) -> Bool {
        if touch.type == .pencil { return true }
        return toolSettings.drawWithFinger && touch.type == .direct
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        // Cancel a transient finger stroke if a second finger lands for multi-touch gestures.
        if let active = activeStylusTouch,
           active.type == .direct,
           touches.contains(where: { $0 !== active && $0.type == .direct })
        {
            cancelActiveStrokeIfNeeded()
            return
        }

        // Never interleave a second stroke while the main canvas owns the active Rust stroke slot.
        guard activeStylusTouch == nil, !(store?.isMainCanvasStrokeActive ?? false) else { return }

        guard let touch = touches.first(where: { acceptsDrawingTouch($0) }) else {
            return
        }

        if touch.type == .direct {
            let activeDirectCount = (event?.allTouches ?? touches).filter {
                $0.type == .direct && $0.phase != .ended && $0.phase != .cancelled
            }.count
            if activeDirectCount >= 2 {
                return
            }
        }

        guard store?.commitActivePageOpenIfNeeded(for: currentPage.id) == true else { return }
        pauseAdvanceForWriting()

        if touch.type == .pencil {
            panGesture.isEnabled = false
            panGesture.isEnabled = true
            pinchGesture.isEnabled = false
            pinchGesture.isEnabled = true
        }

        if toolSettings.activeTool == .lasso && bridge.lassoSelectedCount() > 0 {
            bridge.lassoClear()
            store?.lassoSelectedCount = 0
            store?.lassoSelectionScreenRect = nil
        }

        activeStylusTouch = touch
        hoverState.isVisible = false
        didSnapCurrentStroke = false
        activeStrokeMinPageX = .greatestFiniteMagnitude
        activeStrokeMaxPageX = -.greatestFiniteMagnitude
        scribbleSnapshotVertices.removeAll(keepingCapacity: true)

        store?.cancelPendingPageSave()
        store?.dismissPopoverIfNeeded()
        store?.handleWritingStripStrokeBegan()

        let cam = stripState.camera(for: bounds.size)
        let firstPagePt = cam.screenToPage(touch.preciseLocation(in: self))
        lastStylusPagePoint = firstPagePt
        lastStylusMoveTime = CACurrentMediaTime()

        syncBrushToCore()

        let res: NotatorStrokeUpdateResult
        let coalescedBegan = event?.coalescedTouches(for: touch)
        if toolSettings.activeTool == .eraser {
            eraserContact = (coalescedBegan?.last ?? touch).preciseLocation(in: self)
        }
        if let coalesced = coalescedBegan, coalesced.count > 1 {
            let s0 = makeInputSample(from: coalesced[0], camera: cam, isPredicted: false)
            recordStrokePageX(CGFloat(s0.x))
            prediction.begin(s0)
            _ = bridge.strokeBegin(s0, zoom: cam.zoom)
            coalescedScratch.removeAll(keepingCapacity: true)
            for idx in 1..<coalesced.count {
                let s = makeInputSample(from: coalesced[idx], camera: cam, isPredicted: false)
                recordStrokePageX(CGFloat(s.x))
                prediction.record(s)
                coalescedScratch.append(s)
            }
            res = bridge.strokeAppend(coalescedScratch)
        } else {
            let sample = makeInputSample(from: touch, camera: cam, isPredicted: false)
            recordStrokePageX(CGFloat(sample.x))
            prediction.begin(sample)
            res = bridge.strokeBegin(sample, zoom: cam.zoom)
        }

        handleStrokeUpdate(res)
        scheduleHoldToSnapCheck()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = activeStylusTouch, touches.contains(touch) else { return }

        let cam = stripState.camera(for: bounds.size)
        let pagePt = cam.screenToPage(touch.preciseLocation(in: self))

        coalescedScratch.removeAll(keepingCapacity: true)
        let coalescedMoved = event?.coalescedTouches(for: touch)
        if toolSettings.activeTool == .eraser {
            eraserContact = (coalescedMoved?.last ?? touch).preciseLocation(in: self)
        }
        if let coalesced = coalescedMoved, !coalesced.isEmpty {
            for cTouch in coalesced {
                let s = makeInputSample(from: cTouch, camera: cam, isPredicted: false)
                recordStrokePageX(CGFloat(s.x))
                coalescedScratch.append(s)
            }
        } else {
            let s = makeInputSample(from: touch, camera: cam, isPredicted: false)
            recordStrokePageX(CGFloat(s.x))
            coalescedScratch.append(s)
        }
        let res = bridge.strokeAppend(coalescedScratch)

        predictedScratch.removeAll(keepingCapacity: true)
        if toolSettings.reduceLatency {
            if let predicted = event?.predictedTouches(for: touch) {
                for pTouch in predicted {
                    guard pTouch.timestamp - touch.timestamp <= 1.0 / 60.0,
                          predictedScratch.count < 8 else { break }
                    predictedScratch.append(makeInputSample(from: pTouch, camera: cam, isPredicted: true))
                }
            }
            if let fallback = prediction.bridgeGap(
                after: coalescedScratch, zoom: cam.zoom, hasPrediction: !predictedScratch.isEmpty
            ) {
                predictedScratch.append(fallback)
            }
        }
        _ = bridge.strokeSetPredicted(predictedScratch)

        let dist = hypot(pagePt.x - lastStylusPagePoint.x, pagePt.y - lastStylusPagePoint.y)
        if dist * cam.zoom > 3.5 {
            lastStylusPagePoint = pagePt
            lastStylusMoveTime = CACurrentMediaTime()
            if !didSnapCurrentStroke {
                scheduleHoldToSnapCheck()
            }
        }

        if res.scribble_active != 0 {
            bridge.withScribbleHighlightVertices { buf in
                scribbleSnapshotVertices.removeAll(keepingCapacity: true)
                if !buf.isEmpty {
                    scribbleSnapshotVertices.append(contentsOf: buf)
                }
            }
        }

        handleStrokeUpdate(res)
    }

    override func touchesEstimatedPropertiesUpdated(_ touches: Set<UITouch>) {
        guard store?.isBenchmarkRunning != true else { return }
        let cam = stripState.camera(for: bounds.size)
        estimatedScratch.removeAll(keepingCapacity: true)
        for touch in touches {
            guard touch.estimationUpdateIndex != nil else { continue }
            estimatedScratch.append(makeInputSample(from: touch, camera: cam, isPredicted: false))
        }
        guard !estimatedScratch.isEmpty else { return }

        let res = bridge.updateEstimatedSamples(estimatedScratch)
        if res.committed_changed != 0 && !res.dirty_rect.isEmpty {
            store?.handleWritingStripEstimatedUpdate(dirtyRect: res.dirty_rect, committedChanged: true)
            if activeStylusTouch == nil {
                store?.scheduleDebouncedPageSave()
            }
            requestRedraw()
        } else if res.active_changed != 0 {
            store?.handleWritingStripStrokeMoved()
            requestRedraw()
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let touch = activeStylusTouch, touches.contains(touch) {
            finishActiveStroke(cancelled: false, touch: touch, event: event)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let touch = activeStylusTouch, touches.contains(touch) {
            finishActiveStroke(cancelled: true, touch: touch, event: event)
        }
    }

    private func finishActiveStroke(cancelled: Bool, touch: UITouch, event: UIEvent?) {
        cancelHoldToSnapTimer()
        activeStylusTouch = nil
        eraserContact = nil
        _ = bridge.strokeSetPredicted([])

        if cancelled {
            let dirty = bridge.strokeCancel()
            scribbleSnapshotVertices.removeAll(keepingCapacity: true)
            store?.handleWritingStripStrokeCancelled(dirtyRect: dirty, pageId: currentPage.id)
            requestRedraw()
            return
        }

        // Flush final lift sample(s) so strokes always terminate at the actual lift coordinate.
        let cam = stripState.camera(for: bounds.size)
        coalescedScratch.removeAll(keepingCapacity: true)
        if let coalesced = event?.coalescedTouches(for: touch), !coalesced.isEmpty {
            for cTouch in coalesced {
                let s = makeInputSample(from: cTouch, camera: cam, isPredicted: false)
                recordStrokePageX(CGFloat(s.x))
                coalescedScratch.append(s)
            }
        } else {
            let s = makeInputSample(from: touch, camera: cam, isPredicted: false)
            recordStrokePageX(CGFloat(s.x))
            coalescedScratch.append(s)
        }
        if !coalescedScratch.isEmpty {
            let tailRes = bridge.strokeAppend(coalescedScratch)
            if tailRes.committed_changed != 0 {
                store?.handleWritingStripLiveCommittedUpdate(dirtyRect: tailRes.dirty_rect, pageId: currentPage.id)
            }
        }

        let res = bridge.strokeEnd()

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
        scribbleSnapshotVertices.removeAll(keepingCapacity: true)

        store?.handleWritingStripStrokeEnded(
            dirtyRect: res.dirty_rect,
            committedChanged: res.committed_changed != 0,
            pageId: currentPage.id
        )
        requestRedraw()

        if toolSettings.activeTool == .eraser && toolSettings.eraserAutoDeselect {
            store?.autoDeselectEraserIfNeeded()
        } else if res.committed_changed != 0 && res.erased_by_scribble == 0 && !didSnapCurrentStroke {
            scheduleAutoAdvanceIfNeeded()
        }
    }

    private func handleStrokeUpdate(_ res: NotatorStrokeUpdateResult) {
        if res.committed_changed != 0 {
            store?.handleWritingStripLiveCommittedUpdate(dirtyRect: res.dirty_rect, pageId: currentPage.id)
        } else {
            store?.handleWritingStripStrokeMoved()
        }
        requestRedraw()
    }

    @inline(__always)
    private func recordStrokePageX(_ x: CGFloat) {
        if x < activeStrokeMinPageX { activeStrokeMinPageX = x }
        if x > activeStrokeMaxPageX { activeStrokeMaxPageX = x }
    }

    // MARK: - Auto-Advance & Hold-to-Snap Timers

    private func scheduleAutoAdvanceIfNeeded() {
        cancelAutoAdvanceTimer()
        let isWritingTool = toolSettings.activeTool == .pen ||
            toolSettings.activeTool == .pencil ||
            toolSettings.activeTool == .highlighter
        guard isWritingTool,
              stripState.isAutoAdvanceEnabled,
              activeStrokeMaxPageX.isFinite,
              activeStrokeMinPageX.isFinite,
              bounds.width > 10,
              bounds.height > 10
        else { return }

        let decision = stripState.evaluateAutoAdvance(
            strokeMinPageX: activeStrokeMinPageX,
            strokeMaxPageX: activeStrokeMaxPageX,
            stripViewSize: bounds.size
        )
        guard decision != .none else { return }

        let delay: TimeInterval = stripState.isUrgentRightEdge(
            strokeMaxPageX: activeStrokeMaxPageX,
            stripViewSize: bounds.size
        ) ? 0.075 : 0.18

        let capturedPageId = currentPage.id
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self,
                      self.activeStylusTouch == nil,
                      !self.isPanning,
                      !self.isPinching,
                      self.currentPage.id == capturedPageId,
                      self.stripState.isAutoAdvanceEnabled
                else { return }

                switch decision {
                case .none:
                    break
                case .slideRight(let targetOrigin):
                    self.softImpact.impactOccurred(intensity: 0.35)
                    self.glideOrigin(to: targetOrigin, animated: true, ensureMainCanvasVisible: true)
                case .nextLine(let targetOrigin):
                    self.softImpact.impactOccurred(intensity: 0.45)
                    self.glideOrigin(to: targetOrigin, animated: true, ensureMainCanvasVisible: true)
                }
            }
        }
        autoAdvanceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func scheduleHoldToSnapCheck() {
        cancelHoldToSnapTimer()
        guard toolSettings.holdToSnapEnabled,
              toolSettings.activeTool == .pen ||
              toolSettings.activeTool == .pencil ||
              (toolSettings.activeTool == .highlighter && toolSettings.highlighterStraightLineSnap)
        else { return }

        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.activeStylusTouch != nil, !self.didSnapCurrentStroke else { return }
                let idleDuration = CACurrentMediaTime() - self.lastStylusMoveTime
                guard idleDuration >= 0.34 else { return }
                let spacingPt = self.currentPage.template.spacingPoints
                let snapToGrid = self.toolSettings.snapShapesToGrid && spacingPt > 1
                let res = self.bridge.strokeHoldSnapEx(
                    snapAngles: true,
                    snapToGrid: snapToGrid,
                    gridSpacingPt: spacingPt
                )
                if res.snapped_shape != NOTATOR_SHAPE_NONE {
                    self.didSnapCurrentStroke = true
                    self.lightImpact.impactOccurred(intensity: 0.7)
                    self.store?.handleWritingStripStrokeMoved()
                    self.requestRedraw()
                }
            }
        }
        holdSnapWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private func cancelHoldToSnapTimer() {
        holdSnapWorkItem?.cancel()
        holdSnapWorkItem = nil
    }

    private func cancelAutoAdvanceTimer() {
        autoAdvanceWorkItem?.cancel()
        autoAdvanceWorkItem = nil
    }

    private func cancelTimers() {
        cancelHoldToSnapTimer()
        cancelAutoAdvanceTimer()
    }

    @inline(__always)
    private func makeInputSample(
        from touch: UITouch,
        camera: CanvasCamera,
        isPredicted: Bool
    ) -> NotatorInputSample {
        let viewPt = touch.preciseLocation(in: self)
        let pagePt = camera.screenToPage(viewPt)
        return NotatorTouchInput.makeSample(
            from: touch,
            in: self,
            pagePoint: pagePt,
            isPredicted: isPredicted
        )
    }
}

// MARK: - UIGestureRecognizerDelegate

extension WritingStripCanvasUIView: UIGestureRecognizerDelegate {
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        (gestureRecognizer === panGesture && otherGestureRecognizer === pinchGesture) ||
            (gestureRecognizer === pinchGesture && otherGestureRecognizer === panGesture)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if touch.type == .pencil {
            return gestureRecognizer is UIHoverGestureRecognizer
        }
        return true
    }
}

// MARK: - SwiftUI Bridge (`UIViewRepresentable`)

struct WritingStripCanvasRepresentable: UIViewRepresentable {
    let store: NotatorStore
    let page: PageSummary
    let toolSettings: ToolSettings
    let isAutoAdvanceEnabled: Bool
    let zoom: CGFloat
    let canvasRevision: Int

    func makeUIView(context: Context) -> WritingStripCanvasUIView {
        let view = WritingStripCanvasUIView(store: store, page: page)
        store.attachWritingStripView(view)
        context.coordinator.lastRevision = canvasRevision
        return view
    }

    func updateUIView(_ uiView: WritingStripCanvasUIView, context: Context) {
        uiView.syncFromStore(
            page: page,
            toolSettings: toolSettings,
            isAutoAdvanceEnabled: isAutoAdvanceEnabled,
            targetZoom: zoom
        )
        if canvasRevision != context.coordinator.lastRevision {
            context.coordinator.lastRevision = canvasRevision
            uiView.requestRedraw()
        }
    }

    static func dismantleUIView(_ uiView: WritingStripCanvasUIView, coordinator: Coordinator) {
        uiView.tearDown()
        coordinator.onDismantle?(uiView)
    }

    func makeCoordinator() -> Coordinator {
        let storeRef = store
        return Coordinator { view in
            storeRef.detachWritingStripView(view)
        }
    }

    @MainActor
    final class Coordinator {
        var lastRevision: Int = 0
        let onDismantle: ((WritingStripCanvasUIView) -> Void)?

        init(onDismantle: ((WritingStripCanvasUIView) -> Void)?) {
            self.onDismantle = onDismantle
        }
    }
}
