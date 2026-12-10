import CNotatorCore
import CoreGraphics
import Metal
import QuartzCore
import SwiftUI
import UIKit

/// Weak-target proxy that breaks the `CADisplayLink` retain cycle.
@MainActor
private final class DisplayLinkProxy: NSObject {
    weak var owner: MetalInkCanvasUIView?
    var displayLink: CADisplayLink?

    @objc func tick(_ link: CADisplayLink) {
        owner?.handleDisplayLink(link)
    }

    func stop() {
        displayLink?.invalidate()
        displayLink = nil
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
    private weak var store: NotatorStore?

    var currentPage: PageSummary {
        didSet {
            if oldValue.id != currentPage.id {
                hasInitializedCamera = false
                isStrokeActive = false
                pendingCommittedDirtyRect = nil
                fitPageToViewport()
                renderer?.tileCache.prunePages(keeping: [currentPage.id])
                requestRedraw()
            } else if oldValue.paperSurface != currentPage.paperSurface ||
                oldValue.template != currentPage.template
            {
                pendingCommittedDirtyRect = nil
                renderer?.tileCache.invalidatePage(currentPage.id)
                requestRedraw()
            }
        }
    }

    var toolSettings: ToolSettings {
        didSet {
            if oldValue != toolSettings {
                panGesture?.minimumNumberOfTouches = toolSettings.drawWithFinger ? 2 : 1
                syncBrushToCore()
                if hoverState.isVisible {
                    requestRedraw()
                }
            }
        }
    }

    // Demand-driven display link (paused when idle!)
    private var displayLinkProxy: DisplayLinkProxy?
    private var displayLink: CADisplayLink? { displayLinkProxy?.displayLink }
    private var needsRender: Bool = true
    private var isUserInteracting: Bool = false
    private var isBenchmarkActive: Bool = false

    // Optional live benchmark hooks (nil during normal writing)
    var benchmarkFrameTick: ((_ link: CADisplayLink, _ now: CFTimeInterval) -> Int?)?
    var benchmarkRenderMetricsSink: ((_ frameId: Int, _ metrics: MetalInkRenderer.RenderMetrics) -> Void)?

    // Camera & fit-width tracking
    private(set) var camera = CanvasCamera()
    private var fitWidthZoom: CGFloat = 1.0
    private var hasInitializedCamera: Bool = false
    private var didTriggerDetentHaptic: Bool = false

    // Active touch / stylus state
    private var activeStylusTouch: UITouch?
    private var isStrokeActive: Bool = false
    private var pendingCommittedDirtyRect: CGRect?
    private var isDraggingLassoSelection: Bool = false
    private var lastLassoPagePoint: CGPoint = .zero
    private var activeStrokeStartTime: CFTimeInterval = 0
    private var lastStylusPagePoint: CGPoint = .zero
    private var lastStylusMoveTime: CFTimeInterval = 0
    private var didSnapCurrentStroke: Bool = false
    private var holdSnapWorkItem: DispatchWorkItem?
    private var scribbleSnapshotVertices: [NotatorInkVertex] = []
    private var coalescedScratch: [NotatorInputSample] = []
    private var predictedScratch: [NotatorInputSample] = []
    private var estimatedScratch: [NotatorInputSample] = []
    private var lastReportedAutoFade: Bool = false

    // Dissolve animations (140ms ease-out after Scribble-to-Erase lift)
    private var dissolvingGroups: [DissolvingVertices] = []

    // 120Hz hover state
    private var hoverState = PencilHoverState()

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
    private var hoverGesture: UIHoverGestureRecognizer!

    init(
        store: NotatorStore,
        page: PageSummary
    ) {
        self.bridge = store.bridge
        self.renderer = store.renderer
        self.store = store
        self.currentPage = page
        self.toolSettings = store.toolSettings
        super.init(frame: .zero)

        isMultipleTouchEnabled = true
        isOpaque = true
        contentMode = .redraw
        coalescedScratch.reserveCapacity(32)
        predictedScratch.reserveCapacity(16)
        estimatedScratch.reserveCapacity(32)
        scribbleSnapshotVertices.reserveCapacity(512)

        configureMetalLayer()
        configureGestures()
        configurePencilInteraction()
        configureDisplayLink()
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
        // Keep 3 drawables so scanout overlap never stalls `nextDrawable()`, while
        // `MetalInkRenderer.maxFramesInFlight = 2` caps in-flight queue depth to 2 frames.
        ml.maximumDrawableCount = 3
        ml.contentsScale = UIScreen.main.scale
    }

    private func configureDisplayLink() {
        let proxy = DisplayLinkProxy()
        proxy.owner = self
        let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 120, maximum: 120, preferred: 120)
        link.isPaused = true // Start idle (0% GPU) until first render request
        link.add(to: .main, forMode: .common)
        proxy.displayLink = link
        self.displayLinkProxy = proxy
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            displayLinkProxy?.stop()
            displayLinkProxy = nil
        } else if displayLinkProxy == nil {
            configureDisplayLink()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = window?.screen.scale ?? UIScreen.main.scale
        metalLayer.contentsScale = scale
        let drawableW = max(1, bounds.width * scale)
        let drawableH = max(1, bounds.height * scale)
        if metalLayer.drawableSize.width != drawableW || metalLayer.drawableSize.height != drawableH {
            metalLayer.drawableSize = CGSize(width: drawableW, height: drawableH)
        }
        if !hasInitializedCamera && bounds.width > 10 && bounds.height > 10 {
            fitPageToViewport()
            hasInitializedCamera = true
            store?.triggerLaunchBenchmarkIfRequested()
        }
        requestRedraw()
    }

    // MARK: - Demand-Driven Rendering

    func setBenchmarkActive(_ active: Bool) {
        isBenchmarkActive = active
        if active {
            requestRedraw()
        }
    }

    func requestRedraw() {
        needsRender = true
        if displayLink?.isPaused == true {
            displayLink?.isPaused = false
        }
    }

    func invalidateDirtyRect(_ rect: NotatorRect) {
        if !rect.isEmpty {
            renderer?.tileCache.invalidate(
                pageId: currentPage.id,
                dirtyPageRect: rect.cgRect.insetBy(dx: -8, dy: -8)
            )
        }
        requestRedraw()
    }

    /// Tracks whether an active stroke is in progress (real stylus or benchmark).
    /// While active, delayed committed-stroke tile invalidations are coalesced into
    /// `pendingCommittedDirtyRect` and flushed on pen lift/cancel to keep mid-stroke
    /// tile rasterization at 0.
    func setStrokeActive(_ active: Bool) {
        isStrokeActive = active
        if !active {
            flushPendingCommittedDirtyRect()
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

    func invalidateAllTiles() {
        pendingCommittedDirtyRect = nil
        renderer?.tileCache.invalidatePage(currentPage.id)
        requestRedraw()
    }

    func resetZoomToFitWidth() {
        fitPageToViewport()
        store?.currentRelativeZoom = camera.zoom / max(fitWidthZoom, 0.01)
        requestRedraw()
    }

    private func fitPageToViewport() {
        guard bounds.width > 10, bounds.height > 10 else { return }
        let pageW = CGFloat(max(currentPage.widthPoints, 100))
        let pageH = CGFloat(max(currentPage.heightPoints, 100))
        let margin: CGFloat = 24
        let availableW = max(bounds.width - margin * 2, 100)
        fitWidthZoom = availableW / pageW
        camera.zoom = fitWidthZoom
        let scaledW = pageW * camera.zoom
        let scaledH = pageH * camera.zoom
        camera.offset = CGPoint(
            x: (bounds.width - scaledW) * 0.5,
            y: scaledH < bounds.height ? (bounds.height - scaledH) * 0.5 : 72
        )
    }

    func handleDisplayLink(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()

        // Drive synthetic 240Hz->120Hz benchmark workload when active
        var benchmarkFrameId: Int = -1
        if isBenchmarkActive, let tick = benchmarkFrameTick {
            if let fid = tick(link, now) {
                benchmarkFrameId = fid
            }
            needsRender = true
        }

        // Prune finished dissolve animations
        let hadDissolves = !dissolvingGroups.isEmpty
        dissolvingGroups.removeAll { $0.progress(at: now) >= 1.0 }
        let animatingDissolve = !dissolvingGroups.isEmpty

        if needsRender || animatingDissolve || hadDissolves {
            needsRender = false
            drawFrame(now: now, benchmarkFrameId: benchmarkFrameId)
        }

        // Pause immediately when completely idle -> 0% GPU/CPU usage!
        let shouldStayAwake = needsRender || isUserInteracting || isBenchmarkActive || animatingDissolve || hoverState.isVisible
        if !shouldStayAwake {
            link.isPaused = true
            renderer?.trimIdleMemory()
        }
    }

    private func drawFrame(now: CFTimeInterval, benchmarkFrameId: Int = -1) {
        guard let renderer else { return }
        let isDark = traitCollection.userInterfaceStyle == .dark
        let deskHex: UInt32 = isDark ? 0x141413 : 0xF2F0E8

        let state = MetalInkRenderer.FrameState(
            page: currentPage,
            camera: camera,
            viewSize: bounds.size,
            contentScale: metalLayer.contentsScale,
            deskColor: Color.rgbaFloat(hex: deskHex),
            bridge: bridge,
            dissolvingVertices: dissolvingGroups,
            hoverState: hoverState,
            toolSettings: toolSettings,
            currentTime: now,
            benchmarkFrameId: benchmarkFrameId
        )
        let metrics = renderer.render(into: metalLayer, state: state)
        if benchmarkFrameId >= 0 {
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
        panGesture.delegate = self
        addGestureRecognizer(panGesture)

        // 2-finger pinch zoom (50%..500% with magnetic detent at 100% fit-width)
        pinchGesture = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinchGesture.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        pinchGesture.delegate = self
        addGestureRecognizer(pinchGesture)

        // 2-finger tap = Undo
        twoFingerUndoTap = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap))
        twoFingerUndoTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        twoFingerUndoTap.numberOfTouchesRequired = 2
        twoFingerUndoTap.numberOfTapsRequired = 1
        twoFingerUndoTap.delegate = self
        addGestureRecognizer(twoFingerUndoTap)

        // 3-finger tap = Redo
        threeFingerRedoTap = UITapGestureRecognizer(target: self, action: #selector(handleThreeFingerTap))
        threeFingerRedoTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        threeFingerRedoTap.numberOfTouchesRequired = 3
        threeFingerRedoTap.numberOfTapsRequired = 1
        threeFingerRedoTap.delegate = self
        addGestureRecognizer(threeFingerRedoTap)

        // Single finger tap wakes auto-faded floating chrome (or clears lasso)
        singleFingerWakeTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
        singleFingerWakeTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        singleFingerWakeTap.numberOfTouchesRequired = 1
        singleFingerWakeTap.numberOfTapsRequired = 1
        singleFingerWakeTap.delegate = self
        addGestureRecognizer(singleFingerWakeTap)

        // 120Hz Apple Pencil hover preview
        hoverGesture = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
        addGestureRecognizer(hoverGesture)
    }

    private func configurePencilInteraction() {
        let interaction = UIPencilInteraction()
        interaction.delegate = self
        addInteraction(interaction)
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        // When finger drawing is toggled ON, require 2 fingers for panning so 1 finger can draw
        if toolSettings.drawWithFinger && recognizer.numberOfTouches < 2 && recognizer.state == .began {
            return
        }
        guard activeStylusTouch == nil else { return }

        switch recognizer.state {
        case .began:
            isUserInteracting = true
            store?.dismissPopoverIfNeeded()
        case .changed:
            let delta = recognizer.translation(in: self)
            camera.offset.x += delta.x
            camera.offset.y += delta.y
            recognizer.setTranslation(.zero, in: self)
            clampCameraOffset()
            requestRedraw()
        case .ended, .cancelled, .failed:
            isUserInteracting = false
            requestRedraw()
        default:
            break
        }
    }

    @objc private func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
        guard activeStylusTouch == nil else { return }

        switch recognizer.state {
        case .began:
            isUserInteracting = true
            didTriggerDetentHaptic = false
            lightImpact.prepare()
            store?.dismissPopoverIfNeeded()
        case .changed:
            let anchor = recognizer.location(in: self)
            let pageBefore = camera.screenToPage(anchor)
            let minScale = fitWidthZoom * CanvasCamera.minZoom
            let maxScale = fitWidthZoom * CanvasCamera.maxZoom
            var nextZoom = min(max(camera.zoom * recognizer.scale, minScale), maxScale)

            // Magnetic detent at 100% fit-width (±3.5% capture band) + soft haptic
            let rel = nextZoom / max(fitWidthZoom, 0.01)
            if abs(rel - 1.0) < 0.035 {
                nextZoom = fitWidthZoom
                if !didTriggerDetentHaptic {
                    didTriggerDetentHaptic = true
                    softImpact.impactOccurred(intensity: 0.65)
                }
            } else if abs(rel - 1.0) > 0.06 {
                didTriggerDetentHaptic = false
            }

            camera.zoom = nextZoom
            camera.offset = CGPoint(
                x: anchor.x - pageBefore.x * nextZoom,
                y: anchor.y - pageBefore.y * nextZoom
            )
            clampCameraOffset()
            recognizer.scale = 1.0
            store?.currentRelativeZoom = camera.zoom / max(fitWidthZoom, 0.01)
            requestRedraw()
        case .ended, .cancelled, .failed:
            isUserInteracting = false
            requestRedraw()
        default:
            break
        }
    }

    @objc private func handleTwoFingerTap() {
        guard activeStylusTouch == nil else { return }
        selectionFeedback.selectionChanged()
        store?.performUndo(showWhisperIfHidden: true)
    }

    @objc private func handleThreeFingerTap() {
        guard activeStylusTouch == nil else { return }
        selectionFeedback.selectionChanged()
        store?.performRedo(showWhisperIfHidden: true)
    }

    @objc private func handleSingleTap(_ recognizer: UITapGestureRecognizer) {
        guard activeStylusTouch == nil else { return }
        if bridge.lassoSelectedCount() > 0 {
            let pagePt = camera.screenToPage(recognizer.location(in: self))
            let bounds = bridge.lassoSelectedBounds().cgRect
            if !bounds.insetBy(dx: -12, dy: -12).contains(pagePt) {
                bridge.lassoClear()
                store?.lassoSelectedCount = 0
                store?.lassoSelectionScreenRect = nil
                requestRedraw()
            }
        }
        store?.wakeChromeFromTap()
    }

    @objc private func handleHover(_ recognizer: UIHoverGestureRecognizer) {
        switch recognizer.state {
        case .began, .changed:
            let viewPt = recognizer.location(in: self)
            let pagePt = camera.screenToPage(viewPt)
            hoverState.isVisible = true
            hoverState.viewPosition = viewPt
            hoverState.pagePosition = pagePt
            hoverState.altitude = recognizer.altitudeAngle
            hoverState.azimuth = recognizer.azimuthAngle(in: self)
            hoverState.zOffset = recognizer.zOffset
            if #available(iOS 17.5, *) {
                hoverState.rollAngle = recognizer.rollAngle
            } else {
                hoverState.rollAngle = 0
            }

            if toolSettings.activeTool == .eraser && toolSettings.eraserMode == .stroke {
                var hitCount = 0
                let radiusPt = max(toolSettings.activeStrokeWidthPoints * 0.65, 10.0)
                bridge.withHoverHitVertices(x: Float(pagePt.x), y: Float(pagePt.y), radiusPt: radiusPt) { buf in
                    hitCount = buf.count
                }
                hoverState.hasHoveredEraseTarget = hitCount > 0
            } else {
                hoverState.hasHoveredEraseTarget = false
            }
            requestRedraw()

        case .ended, .cancelled, .failed:
            hoverState.isVisible = false
            hoverState.hasHoveredEraseTarget = false
            requestRedraw()

        default:
            break
        }
    }

    private func clampCameraOffset() {
        let scaledW = CGFloat(currentPage.widthPoints) * camera.zoom
        let scaledH = CGFloat(currentPage.heightPoints) * camera.zoom
        let padX: CGFloat = max(bounds.width * 0.35, 120)
        let padY: CGFloat = max(bounds.height * 0.35, 120)

        let minX = min(bounds.width - scaledW - padX, (bounds.width - scaledW) * 0.5)
        let maxX = max(padX, (bounds.width - scaledW) * 0.5)
        camera.offset.x = min(max(camera.offset.x, minX), maxX)

        let minY = min(bounds.height - scaledH - padY, 24)
        let maxY = max(padY, 84)
        camera.offset.y = min(max(camera.offset.y, minY), maxY)
    }

    // MARK: - Direct 240Hz Apple Pencil Touch Pipeline

    private func acceptsDrawingTouch(_ touch: UITouch) -> Bool {
        if touch.type == .pencil { return true }
        return toolSettings.drawWithFinger && touch.type == .direct
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        // Strict palm rejection: ignore direct palm touches when Pencil is active or finger drawing is off
        guard activeStylusTouch == nil,
              let touch = touches.first(where: { acceptsDrawingTouch($0) })
        else { return }

        // If a Pencil stroke begins, ensure finger pan/pinch gestures don't interfere
        if touch.type == .pencil {
            panGesture.isEnabled = false
            panGesture.isEnabled = true
        }

        activeStylusTouch = touch
        isUserInteracting = true
        hoverState.isVisible = false
        activeStrokeStartTime = CACurrentMediaTime()
        didSnapCurrentStroke = false
        lastReportedAutoFade = false
        scribbleSnapshotVertices.removeAll(keepingCapacity: true)

        // Zero-latency ink-on-glass: cancel pending save and dismiss open popover immediately
        store?.cancelPendingPageSave()
        store?.dismissPopoverIfNeeded()

        let viewPt = touch.location(in: self)
        let pagePt = camera.screenToPage(viewPt)
        lastStylusPagePoint = pagePt
        lastStylusMoveTime = activeStrokeStartTime

        // Check if dragging an existing Lasso selection
        if toolSettings.activeTool == .lasso && bridge.lassoSelectedCount() > 0 {
            let bounds = bridge.lassoSelectedBounds().cgRect.insetBy(dx: -14, dy: -14)
            if bounds.contains(pagePt) {
                isDraggingLassoSelection = true
                lastLassoPagePoint = pagePt
                requestRedraw()
                return
            } else {
                bridge.lassoClear()
                store?.lassoSelectedCount = 0
                store?.lassoSelectionScreenRect = nil
            }
        }

        isDraggingLassoSelection = false
        setStrokeActive(true)
        syncBrushToCore()

        let sample = makeInputSample(from: touch, isPredicted: false)
        let res = bridge.strokeBegin(sample)
        handleStrokeUpdate(res, viewPoint: viewPt)
        scheduleHoldToSnapCheck()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = activeStylusTouch, touches.contains(touch) else { return }

        let viewPt = touch.location(in: self)
        let pagePt = camera.screenToPage(viewPt)

        if isDraggingLassoSelection {
            let dx = Float(pagePt.x - lastLassoPagePoint.x)
            let dy = Float(pagePt.y - lastLassoPagePoint.y)
            lastLassoPagePoint = pagePt
            let dirty = bridge.lassoTranslate(dx: dx, dy: dy)
            invalidateDirtyRect(dirty)
            notifyLassoBounds()
            return
        }

        // Capture full 240Hz coalesced samples (reusing pre-allocated scratch buffer -> 0 heap allocs)
        coalescedScratch.removeAll(keepingCapacity: true)
        if let coalesced = event?.coalescedTouches(for: touch), !coalesced.isEmpty {
            for cTouch in coalesced {
                coalescedScratch.append(makeInputSample(from: cTouch, isPredicted: false))
            }
        } else {
            coalescedScratch.append(makeInputSample(from: touch, isPredicted: false))
        }
        let res = bridge.strokeAppend(coalescedScratch)

        // Capture ephemeral predicted touches for zero-lag tail overlay
        predictedScratch.removeAll(keepingCapacity: true)
        if let predicted = event?.predictedTouches(for: touch), !predicted.isEmpty {
            for pTouch in predicted {
                predictedScratch.append(makeInputSample(from: pTouch, isPredicted: true))
            }
            _ = bridge.strokeSetPredicted(predictedScratch)
        } else {
            _ = bridge.strokeSetPredicted([])
        }

        // Track movement for 350ms Hold-to-Snap stationary detector
        let dist = hypot(pagePt.x - lastStylusPagePoint.x, pagePt.y - lastStylusPagePoint.y)
        if dist > 2.2 {
            lastStylusPagePoint = pagePt
            lastStylusMoveTime = CACurrentMediaTime()
            if !didSnapCurrentStroke {
                scheduleHoldToSnapCheck()
            }
        }

        // Snapshot scribble highlight geometry in-place while active so we can dissolve it smoothly on lift
        if res.scribble_active != 0 {
            bridge.withScribbleHighlightVertices { buf in
                scribbleSnapshotVertices.removeAll(keepingCapacity: true)
                if !buf.isEmpty {
                    scribbleSnapshotVertices.append(contentsOf: buf)
                }
            }
        }

        handleStrokeUpdate(res, viewPoint: viewPt)
    }

    override func touchesEstimatedPropertiesUpdated(_ touches: Set<UITouch>) {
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
        } else if res.active_changed != 0 {
            requestRedraw()
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = activeStylusTouch, touches.contains(touch) else { return }
        finishActiveStroke(cancelled: false, touch: touch, event: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = activeStylusTouch, touches.contains(touch) else { return }
        finishActiveStroke(cancelled: true, touch: touch, event: event)
    }

    private func finishActiveStroke(cancelled: Bool, touch: UITouch, event: UIEvent?) {
        cancelHoldToSnapTimer()
        activeStylusTouch = nil
        isUserInteracting = false
        lastReportedAutoFade = false

        if isDraggingLassoSelection {
            isDraggingLassoSelection = false
            _ = bridge.lassoCommitTransform()
            store?.scheduleDebouncedPageSave()
            invalidateAllTiles()
            store?.refreshUndoRedoState()
            notifyLassoBounds()
            return
        }

        if cancelled {
            let dirty = bridge.strokeCancel()
            setStrokeActive(false)
            invalidateDirtyRect(dirty)
            scribbleSnapshotVertices.removeAll(keepingCapacity: true)
            return
        }

        // Flush final coalesced tail sample before committing
        if let coalesced = event?.coalescedTouches(for: touch), !coalesced.isEmpty {
            coalescedScratch.removeAll(keepingCapacity: true)
            for cTouch in coalesced {
                coalescedScratch.append(makeInputSample(from: cTouch, isPredicted: false))
            }
            _ = bridge.strokeAppend(coalescedScratch)
        }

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
        scribbleSnapshotVertices.removeAll(keepingCapacity: true)

        if res.committed_changed != 0 {
            invalidateDirtyRect(res.dirty_rect)
            store?.scheduleDebouncedPageSave()
        } else {
            requestRedraw()
        }

        store?.refreshUndoRedoState()

        if toolSettings.activeTool == .lasso {
            notifyLassoBounds()
        } else if toolSettings.activeTool == .eraser && toolSettings.eraserAutoDeselect {
            store?.autoDeselectEraserIfNeeded()
        }
    }

    private func handleStrokeUpdate(_ res: NotatorStrokeUpdateResult, viewPoint: CGPoint) {
        if res.committed_changed != 0 {
            invalidateDirtyRect(res.dirty_rect)
        } else {
            requestRedraw()
        }

        // Distraction-free auto-fade trigger: near top/bottom chrome or sustained > 1.2s.
        // Only notify store on state edge transition to eliminate 240Hz @Observable churn.
        let nearTop = viewPoint.y < (safeAreaInsets.top + 84)
        let nearBottom = viewPoint.y > (bounds.height - safeAreaInsets.bottom - 96)
        let sustained = (CACurrentMediaTime() - activeStrokeStartTime) > 1.2
        let shouldFade = nearTop || nearBottom || sustained
        if shouldFade && !lastReportedAutoFade {
            lastReportedAutoFade = true
            store?.setChromeAutoFaded(true)
        }
    }

    // MARK: - 350ms Hold-to-Snap Shape Timer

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
                let res = self.bridge.strokeHoldSnap()
                if res.snapped_shape != NOTATOR_SHAPE_NONE {
                    self.didSnapCurrentStroke = true
                    self.lightImpact.impactOccurred(intensity: 0.7)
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
        let tl = camera.pageToScreen(pageRect.origin)
        let br = camera.pageToScreen(CGPoint(x: pageRect.maxX, y: pageRect.maxY))
        let screenRect = CGRect(x: tl.x, y: tl.y, width: br.x - tl.x, height: br.y - tl.y)
        store?.lassoSelectedCount = count
        store?.lassoSelectionScreenRect = screenRect
    }

    // MARK: - UITouch -> NotatorInputSample

    private func makeInputSample(from touch: UITouch, isPredicted: Bool) -> NotatorInputSample {
        let viewPt = touch.preciseLocation(in: self)
        let pagePt = camera.screenToPage(viewPt)

        let normalizedForce: Float
        if touch.maximumPossibleForce > 0.001 {
            normalizedForce = Float(touch.force / touch.maximumPossibleForce)
        } else {
            normalizedForce = 0.5
        }

        let azimuthVec = touch.azimuthUnitVector(in: self)
        let roll: Float
        if #available(iOS 17.5, *) {
            roll = Float(touch.rollAngle)
        } else {
            roll = 0
        }

        let estId: UInt64 = touch.estimationUpdateIndex?.uint64Value ?? 0

        return NotatorInputSample(
            x: Float(pagePt.x),
            y: Float(pagePt.y),
            timestamp: touch.timestamp,
            force: normalizedForce,
            altitude: Float(touch.altitudeAngle),
            azimuth_x: Float(azimuthVec.dx),
            azimuth_y: Float(azimuthVec.dy),
            roll_angle: roll,
            estimation_id: estId,
            is_predicted: isPredicted ? 1 : 0,
            _pad: (0, 0, 0, 0, 0, 0, 0)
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
        // Never allow touch gesture recognizers to intercept Apple Pencil touches
        if touch.type == .pencil {
            return gestureRecognizer is UIHoverGestureRecognizer
        }
        return true
    }
}

// MARK: - UIPencilInteractionDelegate (Double-Tap + iOS 17.5+ Pencil Pro Squeeze)

extension MetalInkCanvasUIView: UIPencilInteractionDelegate {
    func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
        let action = UIPencilInteraction.preferredTapAction
        guard action != .ignore else { return }
        selectionFeedback.selectionChanged()
        store?.toggleToolAndEraser()
    }

    @available(iOS 17.5, *)
    func pencilInteraction(
        _ interaction: UIPencilInteraction,
        didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze
    ) {
        guard squeeze.phase == .ended else { return }
        let action = UIPencilInteraction.preferredSqueezeAction
        guard action != .ignore else { return }
        lightImpact.impactOccurred(intensity: 0.8)
        let location: CGPoint
        if let hoverPose = squeeze.hoverPose {
            location = hoverPose.location
        } else if hoverState.isVisible {
            location = hoverState.viewPosition
        } else {
            location = CGPoint(x: bounds.midX, y: bounds.midY)
        }
        store?.toggleSqueezePalette(at: location)
    }
}

// MARK: - SwiftUI Bridge (`UIViewRepresentable`)

struct InkCanvasRepresentable: UIViewRepresentable {
    let store: NotatorStore
    let page: PageSummary
    let toolSettings: ToolSettings
    let canvasRevision: Int

    func makeUIView(context: Context) -> MetalInkCanvasUIView {
        let view = MetalInkCanvasUIView(store: store, page: page)
        store.attachCanvasView(view)
        context.coordinator.lastRevision = canvasRevision
        return view
    }

    func updateUIView(_ uiView: MetalInkCanvasUIView, context: Context) {
        if uiView.currentPage != page {
            uiView.currentPage = page
        }
        if uiView.toolSettings != toolSettings {
            uiView.toolSettings = toolSettings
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
