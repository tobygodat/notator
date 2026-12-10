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
                stopCameraPhysics()
                lockedTileZoom = nil
                hasInitializedCamera = false
                isStrokeActive = false
                pendingCommittedDirtyRect = nil
                if bounds.width > 10 && bounds.height > 10 {
                    fitPageToViewport(animated: false)
                    hasInitializedCamera = true
                    recordViewportGeometry()
                }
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

    var dockEdge: DockEdge = .bottom {
        didSet {
            if oldValue != dockEdge {
                handleViewportGeometryChangedIfNeeded()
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
    private var isPanning: Bool = false
    private var isPinching: Bool = false
    private var isBenchmarkActive: Bool = false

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

    private var isCameraPhysicsActive: Bool {
        xMotion != .idle || yMotion != .idle || zoomMotion != .idle
    }

    private var isUserInteracting: Bool {
        activeStylusTouch != nil || isPanning || isPinching || isCameraPhysicsActive
    }

    // Optional live benchmark hooks (nil during normal writing)
    var benchmarkFrameTick: ((_ link: CADisplayLink, _ now: CFTimeInterval) -> Int?)?
    var benchmarkRenderMetricsSink: ((_ frameId: Int, _ metrics: MetalInkRenderer.RenderMetrics) -> Void)?

    // Camera, responsive screen-fit, and gesture tracking
    private(set) var camera = CanvasCamera()
    private var fitPageZoom: CGFloat = 1.0
    private var fitWidthZoom: CGFloat = 1.0
    private var hasInitializedCamera: Bool = false
    private var lastLayoutSize: CGSize = .zero
    private var lastSafeAreaInsets: UIEdgeInsets = .zero
    private var lastDockEdge: DockEdge = .bottom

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
    private var singleFingerDoubleTap: UITapGestureRecognizer!
    private var hoverGesture: UIHoverGestureRecognizer!

    init(
        store: NotatorStore,
        page: PageSummary
    ) {
        self.bridge = store.bridge
        self.renderer = store.renderer
        self.store = store
        self.currentPage = page
        self.dockEdge = store.dockEdge
        self.lastDockEdge = store.dockEdge
        self.toolSettings = store.toolSettings
        super.init(frame: .zero)

        isMultipleTouchEnabled = true
        isOpaque = true
        contentMode = .redraw
        coalescedScratch.reserveCapacity(32)
        predictedScratch.reserveCapacity(16)
        estimatedScratch.reserveCapacity(32)
        scribbleSnapshotVertices.reserveCapacity(512)
        panVelocitySamples.reserveCapacity(16)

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
        handleViewportGeometryChangedIfNeeded()
        requestRedraw()
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        handleViewportGeometryChangedIfNeeded()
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

    func resetZoomToFit(animated: Bool = true) {
        fitPageToViewport(animated: animated)
    }

    func fitToWidth(animated: Bool = true, focusViewPoint: CGPoint? = nil) {
        guard bounds.width > 10, bounds.height > 10 else { return }
        let usable = usableViewportRect()
        let metrics = computeFitMetrics(for: usable, viewportWidth: bounds.width)
        fitPageZoom = metrics.fitPage
        fitWidthZoom = metrics.fitWidth

        let targetZoom = min(max(fitWidthZoom, minAllowedZoom), maxAllowedZoom)
        let scaledW = CGFloat(currentPage.widthPoints) * targetZoom
        let scaledH = CGFloat(currentPage.heightPoints) * targetZoom
        let flushX = (bounds.width - scaledW) * 0.5
        let targetOffset: CGPoint
        if let focus = focusViewPoint {
            let pagePt = camera.screenToPage(focus)
            let raw = CGPoint(
                x: flushX,
                y: focus.y - pagePt.y * targetZoom
            )
            targetOffset = clampedOffsetRange(for: targetZoom).clamp(raw)
        } else {
            let raw = CGPoint(
                x: flushX,
                y: scaledH <= usable.height ? usable.minY + (usable.height - scaledH) * 0.5 : usable.minY
            )
            targetOffset = clampedOffsetRange(for: targetZoom).clamp(raw)
        }

        animateOrApplyCamera(targetZoom: targetZoom, targetOffset: targetOffset, animated: animated)
    }

    private var minAllowedZoom: CGFloat {
        max(fitPageZoom * CanvasCamera.minZoom, 0.2)
    }

    private var maxAllowedZoom: CGFloat {
        max(fitPageZoom * CanvasCamera.maxZoom, fitWidthZoom * 3.5)
    }

    private func usableViewportRect(
        size: CGSize? = nil,
        safeArea: UIEdgeInsets? = nil,
        dockEdge: DockEdge? = nil
    ) -> CGRect {
        let viewSize = size ?? bounds.size
        let sa = safeArea ?? safeAreaInsets
        let edge = dockEdge ?? self.dockEdge
        let deskMargin: CGFloat = 24
        let chromeInset = NotatorTokens.Layout.chromeInset
        let topPill = NotatorTokens.Layout.topPillHeight
        let dockHeight = NotatorTokens.Layout.penDockHeight

        var top = sa.top + chromeInset + topPill + 20
        var bottom = max(sa.bottom + deskMargin, deskMargin)
        var left = max(sa.left + deskMargin, deskMargin)
        var right = max(sa.right + deskMargin, deskMargin)

        let sideDockAllowance = chromeInset + dockHeight + 16
        switch edge {
        case .bottom:
            bottom = sa.bottom + chromeInset + dockHeight + 20
        case .top:
            top = sa.top + chromeInset + topPill + chromeInset + dockHeight + 20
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
        let pageW = CGFloat(max(currentPage.widthPoints, 100))
        let pageH = CGFloat(max(currentPage.heightPoints, 100))
        let fullW = max(viewportWidth ?? bounds.width, usable.width)
        let fitPage = min(usable.width / pageW, usable.height / pageH)
        let fitWidth = fullW / pageW
        return (fitPage, fitWidth)
    }

    private func centeredOffset(for zoom: CGFloat, in usable: CGRect) -> CGPoint {
        let scaledW = CGFloat(currentPage.widthPoints) * zoom
        let scaledH = CGFloat(currentPage.heightPoints) * zoom
        return CGPoint(
            x: usable.minX + (usable.width - scaledW) * 0.5,
            y: usable.minY + (usable.height - scaledH) * 0.5
        )
    }

    private func fitPageToViewport(animated: Bool = false) {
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
    }

    private func handleViewportGeometryChangedIfNeeded() {
        guard bounds.width > 10, bounds.height > 10 else { return }

        if !hasInitializedCamera {
            fitPageToViewport(animated: false)
            hasInitializedCamera = true
            recordViewportGeometry()
            store?.triggerLaunchBenchmarkIfRequested()
            return
        }

        let geometryChanged = bounds.size != lastLayoutSize ||
            safeAreaInsets != lastSafeAreaInsets ||
            dockEdge != lastDockEdge
        guard geometryChanged else { return }
        guard activeStylusTouch == nil && !isStrokeActive && !isPanning && !isPinching else { return }

        let oldUsable = usableViewportRect(
            size: lastLayoutSize.width > 10 ? lastLayoutSize : bounds.size,
            safeArea: lastSafeAreaInsets,
            dockEdge: lastDockEdge
        )
        let oldFitPageZoom = fitPageZoom
        let oldFitWidthZoom = fitWidthZoom
        let wasAtFitPage = abs(camera.zoom - oldFitPageZoom) < max(0.02 * oldFitPageZoom, 0.015)
        let wasAtFitWidth = !wasAtFitPage &&
            abs(camera.zoom - oldFitWidthZoom) < max(0.02 * oldFitWidthZoom, 0.015)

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
            let centerPage = camera.screenToPage(oldCenter)
            camera.zoom = min(max(fitWidthZoom, minAllowedZoom), maxAllowedZoom)
            let scaledW = CGFloat(currentPage.widthPoints) * camera.zoom
            let anchored = CGPoint(
                x: (bounds.width - scaledW) * 0.5,
                y: newUsable.midY - centerPage.y * camera.zoom
            )
            camera.offset = clampedOffsetRange(for: camera.zoom).clamp(anchored)
        } else {
            let oldCenter = CGPoint(x: oldUsable.midX, y: oldUsable.midY)
            let centerPage = camera.screenToPage(oldCenter)
            camera.zoom = min(max(camera.zoom, minAllowedZoom), maxAllowedZoom)
            let newCenter = CGPoint(x: newUsable.midX, y: newUsable.midY)
            let anchored = CGPoint(
                x: newCenter.x - centerPage.x * camera.zoom,
                y: newCenter.y - centerPage.y * camera.zoom
            )
            camera.offset = clampedOffsetRange(for: camera.zoom).clamp(anchored)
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
        guard isCameraPhysicsActive else { return }
        xMotion = .idle
        yMotion = .idle
        zoomMotion = .idle
        lastPhysicsTimestamp = 0
        if lockedTileZoom != nil && !isPinching {
            lockedTileZoom = nil
            requestRedraw()
        }
        if !isPinching {
            store?.isZoomInteracting = false
        }
    }

    private func finishCameraSettle() {
        let hadLockedZoom = lockedTileZoom != nil
        lockedTileZoom = nil
        store?.isZoomInteracting = false
        rawPinchZoom = camera.zoom
        rawCameraOffset = camera.offset
        syncZoomToStore(quantizedOnly: false)
        if bridge.lassoSelectedCount() > 0 {
            notifyLassoBounds()
        }
        if hadLockedZoom {
            // Re-rasterize crisp high-DPI LOD tiles once zoom & spring fully settle.
            needsRender = true
        }
    }

    private func syncZoomToStore(quantizedOnly: Bool) {
        let rel = camera.zoom / max(fitPageZoom, 0.01)
        let pct = Int(round(rel * 100))
        if !quantizedOnly || pct != lastSyncedZoomPercent {
            lastSyncedZoomPercent = pct
            store?.currentRelativeZoom = rel
        }
    }

    private func clampedOffsetRange(for zoom: CGFloat) -> OffsetBounds {
        let u = usableViewportRect()
        let vw = max(bounds.width, 1)
        let scaledW = CGFloat(currentPage.widthPoints) * zoom
        let scaledH = CGFloat(currentPage.heightPoints) * zoom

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

        let minY: CGFloat
        let maxY: CGFloat
        if scaledH <= u.height {
            let cy = u.minY + (u.height - scaledH) * 0.5
            minY = cy
            maxY = cy
        } else {
            minY = u.maxY - scaledH
            maxY = u.minY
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

        if !isCameraPhysicsActive {
            finishCameraSettle()
        }
        if bridge.lassoSelectedCount() > 0 {
            notifyLassoBounds()
        }
        needsRender = true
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

        // Step 120Hz independent X/Y scroll momentum & spring physics using exact VSync presentation timestamps.
        let frameDur = link.targetTimestamp > link.timestamp
            ? (link.targetTimestamp - link.timestamp)
            : link.duration
        stepCameraPhysics(targetTimestamp: link.targetTimestamp, frameDuration: frameDur)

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
            lockedTileZoom: lockedTileZoom,
            allowTilePrefetch: !isStrokeActive && !isPinching,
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

        // Single finger double-tap smoothly toggles Fit Page <-> Fit Width (zero delay on 2-finger Undo!)
        singleFingerDoubleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleFingerDoubleTap(_:)))
        singleFingerDoubleTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        singleFingerDoubleTap.numberOfTouchesRequired = 1
        singleFingerDoubleTap.numberOfTapsRequired = 2
        singleFingerDoubleTap.delegate = self
        addGestureRecognizer(singleFingerDoubleTap)

        // 120Hz Apple Pencil hover preview
        hoverGesture = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
        addGestureRecognizer(hoverGesture)
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === singleFingerDoubleTap {
            guard !toolSettings.drawWithFinger,
                  activeStylusTouch == nil,
                  bridge.lassoSelectedCount() == 0,
                  (store?.activePopover ?? ActiveCanvasPopover.none) == ActiveCanvasPopover.none,
                  !(store?.isChromeAutoFaded ?? false),
                  !(store?.focusMode ?? false)
            else { return false }
            return true
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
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

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        // When finger drawing is toggled ON, require 2 fingers for panning so 1 finger can draw
        if toolSettings.drawWithFinger && recognizer.numberOfTouches < 2 && recognizer.state == .began {
            return
        }
        guard activeStylusTouch == nil else { return }

        switch recognizer.state {
        case .began:
            isPanning = true
            lastPanTouchCount = recognizer.numberOfTouches
            let initial = recognizer.translation(in: self)
            recognizer.setTranslation(.zero, in: self)
            panAxisLock = .undecided
            panAccumDelta = initial
            panPerpAccum = 0
            panEffectiveAccum = .zero
            panVelocitySamples.removeAll(keepingCapacity: true)
            panVelocitySamples.append(PanPositionSample(timestamp: CACurrentMediaTime(), position: .zero))
            if !isPinching {
                stopCameraPhysics()
                rawCameraOffset = camera.offset
                resolvePanAxisLock(range: clampedOffsetRange(for: camera.zoom))
            }
            store?.dismissPopoverIfNeeded()

        case .changed:
            if isPinching {
                // Unified 2-finger pinch owns centroid translation while pinching
                recognizer.setTranslation(.zero, in: self)
                lastPanTouchCount = recognizer.numberOfTouches
                return
            }

            // Rebase baseline whenever finger count changes mid-gesture -> zero finger-lift teleport!
            let touchCount = recognizer.numberOfTouches
            if touchCount != lastPanTouchCount {
                lastPanTouchCount = touchCount
                recognizer.setTranslation(.zero, in: self)
                rawCameraOffset = camera.offset
                panAxisLock = .undecided
                panAccumDelta = .zero
                panPerpAccum = 0
                panEffectiveAccum = .zero
                panVelocitySamples.removeAll(keepingCapacity: true)
                panVelocitySamples.append(PanPositionSample(timestamp: CACurrentMediaTime(), position: .zero))
                return
            }

            let delta = recognizer.translation(in: self)
            recognizer.setTranslation(.zero, in: self)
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

            recordPanSample(timestamp: CACurrentMediaTime(), effectiveDelta: effectiveDelta)
            rawCameraOffset.x += effectiveDelta.x
            rawCameraOffset.y += effectiveDelta.y
            camera.offset = rubberBandOffset(rawCameraOffset, in: range)
            if bridge.lassoSelectedCount() > 0 {
                notifyLassoBounds()
            }
            requestRedraw()

        case .ended, .cancelled, .failed:
            isPanning = false
            lastPanTouchCount = 0
            if !isPinching {
                let now = CACurrentMediaTime()
                let vel = estimatePanReleaseVelocity(now: now, fallback: recognizer.velocity(in: self))
                let range = clampedOffsetRange(for: camera.zoom)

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
                zoomMotion = .idle

                if isCameraPhysicsActive {
                    lastPhysicsTimestamp = 0
                    requestRedraw()
                } else {
                    rawCameraOffset = camera.offset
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
        guard activeStylusTouch == nil else { return }

        switch recognizer.state {
        case .began:
            stopCameraPhysics()
            isPinching = true
            lockedTileZoom = camera.zoom
            pinchStartZoom = camera.zoom
            rawPinchZoom = camera.zoom
            recognizer.scale = 1.0
            rawCameraOffset = camera.offset
            lastPinchCentroid = recognizer.location(in: self)
            lastPinchTimestamp = CACurrentMediaTime()
            pinchCentroidVelocity = .zero
            lastPinchTouchCount = recognizer.numberOfTouches
            wasOutsideDetentBand = abs(camera.zoom / max(fitPageZoom, 0.01) - 1.0) > 0.03
            softImpact.prepare()
            store?.isZoomInteracting = true
            store?.dismissPopoverIfNeeded()

        case .changed:
            // Only evaluate pinch geometry while both fingers are down -> zero finger-lift teleport!
            guard recognizer.numberOfTouches == 2 else {
                lastPinchTouchCount = recognizer.numberOfTouches
                return
            }

            let centroid = recognizer.location(in: self)
            let now = CACurrentMediaTime()

            // If finger count transitioned (e.g. 1 -> 2), rebase anchor and scale baseline smoothly
            if lastPinchTouchCount != 2 {
                lastPinchTouchCount = 2
                lastPinchCentroid = centroid
                lastPinchTimestamp = now
                pinchStartZoom = rawPinchZoom
                recognizer.scale = 1.0
                return
            }

            let panDelta = CGPoint(
                x: centroid.x - lastPinchCentroid.x,
                y: centroid.y - lastPinchCentroid.y
            )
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
            rawPinchZoom = max(pinchStartZoom * recognizer.scale, 0.05)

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
            if bridge.lassoSelectedCount() > 0 {
                notifyLassoBounds()
            }
            requestRedraw()

        case .ended, .cancelled, .failed:
            isPinching = false
            lastPinchTouchCount = 0

            // Rebase simultaneous pan gesture if 1 finger remains down -> zero teleport
            panGesture.setTranslation(.zero, in: self)
            lastPanTouchCount = panGesture.numberOfTouches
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

            if needsBounce {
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
                if !isPanning && hypot(vx, vy) > 40 {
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
                } else {
                    finishCameraSettle()
                }
                requestRedraw()
            }

        default:
            break
        }
    }

    @objc private func handleSingleFingerDoubleTap(_ recognizer: UITapGestureRecognizer) {
        guard activeStylusTouch == nil else { return }
        let rel = camera.zoom / max(fitPageZoom, 0.01)
        if abs(rel - 1.0) > 0.04 {
            resetZoomToFit(animated: true)
        } else if fitWidthZoom > fitPageZoom * 1.12 {
            fitToWidth(animated: true, focusViewPoint: recognizer.location(in: self))
        } else {
            let focus = recognizer.location(in: self)
            let pagePt = camera.screenToPage(focus)
            let targetZoom = min(fitPageZoom * 1.8, maxAllowedZoom)
            let raw = CGPoint(x: focus.x - pagePt.x * targetZoom, y: focus.y - pagePt.y * targetZoom)
            let targetOffset = clampedOffsetRange(for: targetZoom).clamp(raw)
            animateOrApplyCamera(targetZoom: targetZoom, targetOffset: targetOffset, animated: true)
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

    // MARK: - Direct 240Hz Apple Pencil Touch Pipeline

    private func acceptsDrawingTouch(_ touch: UITouch) -> Bool {
        if touch.type == .pencil { return true }
        return toolSettings.drawWithFinger && touch.type == .direct
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        // Instant interruption: any touch (Pencil or finger) halts coasting/springing immediately
        if isCameraPhysicsActive {
            stopCameraPhysics()
        }

        // Strict palm rejection: ignore direct palm touches when Pencil is active or finger drawing is off
        guard activeStylusTouch == nil,
              let touch = touches.first(where: { acceptsDrawingTouch($0) })
        else { return }

        // If a Pencil stroke begins, ensure finger pan/pinch gestures don't interfere
        if touch.type == .pencil {
            panGesture.isEnabled = false
            panGesture.isEnabled = true
            pinchGesture.isEnabled = false
            pinchGesture.isEnabled = true
        }

        activeStylusTouch = touch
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

        let res: NotatorStrokeUpdateResult
        if let coalesced = event?.coalescedTouches(for: touch), coalesced.count > 1 {
            _ = bridge.strokeBegin(makeInputSample(from: coalesced[0], isPredicted: false))
            coalescedScratch.removeAll(keepingCapacity: true)
            for idx in 1..<coalesced.count {
                coalescedScratch.append(makeInputSample(from: coalesced[idx], isPredicted: false))
            }
            res = bridge.strokeAppend(coalescedScratch)
        } else {
            let sample = makeInputSample(from: touch, isPredicted: false)
            res = bridge.strokeBegin(sample)
        }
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
        if let touch = activeStylusTouch, touches.contains(touch) {
            finishActiveStroke(cancelled: false, touch: touch, event: event)
            return
        }
        recoverOutOfBoundsIfIdle()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let touch = activeStylusTouch, touches.contains(touch) {
            finishActiveStroke(cancelled: true, touch: touch, event: event)
            return
        }
        recoverOutOfBoundsIfIdle()
    }

    private func recoverOutOfBoundsIfIdle() {
        guard !isPanning, !isPinching, activeStylusTouch == nil, !isCameraPhysicsActive else { return }
        let range = clampedOffsetRange(for: camera.zoom)
        if range.isOutOfBounds(camera.offset) {
            animateOrApplyCamera(
                targetZoom: camera.zoom,
                targetOffset: range.clamp(camera.offset),
                animated: true
            )
        }
    }

    private func finishActiveStroke(cancelled: Bool, touch: UITouch, event: UIEvent?) {
        cancelHoldToSnapTimer()
        activeStylusTouch = nil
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
    let dockEdge: DockEdge
    let canvasRevision: Int

    func makeUIView(context: Context) -> MetalInkCanvasUIView {
        let view = MetalInkCanvasUIView(store: store, page: page)
        view.dockEdge = dockEdge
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
        if uiView.dockEdge != dockEdge {
            uiView.dockEdge = dockEdge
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
