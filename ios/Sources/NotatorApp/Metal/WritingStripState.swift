import CoreGraphics
import Foundation

/// Page-space writing geometry derived from the active page's template, dimensions, and PDF state.
/// Coordinates use Notator's top-left Y-down page point system.
public struct WritingStripPageMetrics: Equatable, Sendable {
    public let leftMargin: CGFloat
    public let rightMargin: CGFloat
    public let topStart: CGFloat
    public let bottomLimit: CGFloat
    public let lineHeight: CGFloat
    public let cueColumnX: CGFloat?
    public let summaryDividerY: CGFloat?
    public let preservesTemplateLeftMargin: Bool

    public static func metrics(for page: PageSummary) -> WritingStripPageMetrics {
        metrics(
            pageSize: CGSize(
                width: CGFloat(max(page.canvasWidthPoints, 100)),
                height: CGFloat(max(page.heightPoints, 100))
            ),
            template: page.template,
            hasPDFBackground: page.hasPDFBackground
        )
    }

    public static func metrics(
        pageSize: CGSize,
        template: NotatorTokens.PaperTemplate,
        hasPDFBackground: Bool
    ) -> WritingStripPageMetrics {
        let w = max(pageSize.width, 100)
        let h = max(pageSize.height, 100)

        if hasPDFBackground && template == .blank {
            let marginX = min(max(w * 0.06, 20), 48)
            let topY = min(max(h * 0.06, 24), 56)
            let lineH = min(max(h * 0.032, 22), 32)
            return WritingStripPageMetrics(
                leftMargin: marginX,
                rightMargin: max(w - marginX, marginX + 40),
                topStart: topY,
                bottomLimit: max(h - 24, topY + lineH),
                lineHeight: lineH,
                cueColumnX: nil,
                summaryDividerY: nil,
                preservesTemplateLeftMargin: false
            )
        }

        let sp = CGFloat(template.spacingPoints)
        switch template {
        case .blank:
            let marginX = min(44, w * 0.12)
            let topY = min(56, h * 0.12)
            return WritingStripPageMetrics(
                leftMargin: marginX,
                rightMargin: max(w - marginX, marginX + 40),
                topStart: topY,
                bottomLimit: max(h - 28, topY + 28),
                lineHeight: 28,
                cueColumnX: nil,
                summaryDividerY: nil,
                preservesTemplateLeftMargin: false
            )

        case .dotted, .grid:
            let step = max(sp, 12)
            // Two 5mm grid rows (~10mm / 28.35pt) gives comfortable handwriting height aligned to dots/grid.
            let lineH = step * 2.0
            let leftM = min(max(step * 2.0, 24), w * 0.15)
            let topY = min(max(step * 2.0, 32), h * 0.15)
            return WritingStripPageMetrics(
                leftMargin: leftM,
                rightMargin: max(w - 24, leftM + 40),
                topStart: topY,
                bottomLimit: max(h - 28, topY + lineH),
                lineHeight: lineH,
                cueColumnX: nil,
                summaryDividerY: nil,
                preservesTemplateLeftMargin: false
            )

        case .ruledNarrow, .ruledStandard:
            // Matches InkShaders.swift paper_template_frag: topHeader = 64.0, marginX = 68.0.
            let lineH = max(sp, 16)
            let leftM = min(68.0, w * 0.22)
            let topY = min(64.0, h * 0.18)
            return WritingStripPageMetrics(
                leftMargin: leftM,
                rightMargin: max(w - 24, leftM + 40),
                topStart: topY,
                bottomLimit: max(h - 28, topY + lineH),
                lineHeight: lineH,
                cueColumnX: nil,
                summaryDividerY: nil,
                preservesTemplateLeftMargin: true
            )

        case .cornell:
            // Matches InkShaders.swift paper_template_frag: headerY = 76.0, summaryY = h - 126.0, cueX = min(176, w * 0.29).
            let lineH = max(sp, 18)
            let cueX = min(176.0, w * 0.29)
            let headerY = min(76.0, h * 0.18)
            let summaryY = max(h - 126.0, headerY + lineH * 2)
            let leftM = min(cueX + 6.0, max(w - 60, 24))
            return WritingStripPageMetrics(
                leftMargin: leftM,
                rightMargin: max(w - 24, leftM + 40),
                topStart: headerY,
                bottomLimit: max(h - 24, headerY + lineH),
                lineHeight: lineH,
                cueColumnX: cueX,
                summaryDividerY: summaryY,
                preservesTemplateLeftMargin: true
            )
        }
    }
}

/// Pure decision produced after a writing stroke completes inside the magnified strip.
public enum WritingStripAdvanceDecision: Equatable, Sendable {
    case none
    case slideRight(targetOrigin: CGPoint)
    case nextLine(targetOrigin: CGPoint)
}

/// Pure Swift 6 value-type state and coordinate engine for Notator's Magnified Handwriting Strip.
/// Handles coordinate transforms (`stripView <-> page`), template/PDF margins, magnification clamping,
/// rotation/narrow-layout adaptation, and horizontal/vertical auto-advance with zero UIKit/Metal coupling.
public struct WritingStripState: Equatable, Sendable {
    public static let defaultZoom: CGFloat = 2.6
    public static let minZoom: CGFloat = 1.5
    public static let maxZoom: CGFloat = 4.5
    public static let zoomPresets: [CGFloat] = [2.0, 2.6, 3.4]

    public static let controlRailHeight: CGFloat = 44
    public static let stripOuterMargin: CGFloat = 12

    public var pageSize: CGSize
    public var template: NotatorTokens.PaperTemplate
    public var hasPDFBackground: Bool
    /// Top-left page point shown at the strip's top-left corner (clamped to page bounds).
    public var windowOrigin: CGPoint
    /// Scale factor from page points to strip view points (`CanvasCamera.zoom`).
    public var zoom: CGFloat
    public var isAutoAdvanceEnabled: Bool
    /// Right-hand portion of the strip width that triggers auto-advance (`0.28` = rightmost 28%).
    public var advanceZoneFraction: CGFloat
    /// Left-hand context overlap kept visible after sliding right so the last word stays in view.
    public var leftOverlapFraction: CGFloat
    /// Page X coordinate to return to on carriage return / line wrap.
    public var returnMarginX: CGFloat

    public init(
        pageSize: CGSize,
        template: NotatorTokens.PaperTemplate,
        hasPDFBackground: Bool,
        windowOrigin: CGPoint,
        zoom: CGFloat = WritingStripState.defaultZoom,
        isAutoAdvanceEnabled: Bool = true,
        advanceZoneFraction: CGFloat = 0.28,
        leftOverlapFraction: CGFloat = 0.22,
        returnMarginX: CGFloat? = nil
    ) {
        self.pageSize = CGSize(width: max(pageSize.width, 100), height: max(pageSize.height, 100))
        self.template = template
        self.hasPDFBackground = hasPDFBackground
        self.windowOrigin = windowOrigin
        self.zoom = Self.clampedZoom(zoom)
        self.isAutoAdvanceEnabled = isAutoAdvanceEnabled
        self.advanceZoneFraction = min(max(advanceZoneFraction, 0.20), 0.36)
        self.leftOverlapFraction = min(max(leftOverlapFraction, 0.14), 0.32)
        let pageMetrics = WritingStripPageMetrics.metrics(
            pageSize: self.pageSize,
            template: template,
            hasPDFBackground: hasPDFBackground
        )
        self.returnMarginX = returnMarginX ?? max(0, pageMetrics.leftMargin - 12)
    }

    public var pageMetrics: WritingStripPageMetrics {
        WritingStripPageMetrics.metrics(
            pageSize: pageSize,
            template: template,
            hasPDFBackground: hasPDFBackground
        )
    }

    public static func clampedZoom(_ value: CGFloat) -> CGFloat {
        guard value.isFinite else { return defaultZoom }
        return min(max(value, minZoom), maxZoom)
    }

    public static func nextPresetZoom(after current: CGFloat) -> CGFloat {
        for preset in zoomPresets where preset > current + 0.15 {
            return preset
        }
        return zoomPresets[0]
    }

    /// Adaptive total height of the bottom Writing Strip panel (control rail + writing canvas).
    public static func panelHeight(for containerSize: CGSize) -> CGFloat {
        let h = max(containerSize.height, 320)
        // Reserve ~26% of screen height clamped between compact Split View / Slide Over and 13" iPad.
        let target = round(h * 0.265)
        return min(max(target, 168), 248)
    }

    /// Vertical space reserved at the bottom of the main canvas when the Writing Strip is visible.
    public static func reservedBottomHeight(for containerSize: CGSize, isVisible: Bool) -> CGFloat {
        guard isVisible else { return 0 }
        return panelHeight(for: containerSize) + stripOuterMargin
    }

    /// Creates a cleanly positioned initial strip state for `page` given the strip drawable size.
    public static func initial(
        for page: PageSummary,
        stripViewSize: CGSize,
        zoom: CGFloat = WritingStripState.defaultZoom,
        isAutoAdvanceEnabled: Bool = true,
        savedOrigin: CGPoint? = nil
    ) -> WritingStripState {
        let size = CGSize(
            width: CGFloat(max(page.canvasWidthPoints, 100)),
            height: CGFloat(max(page.heightPoints, 100))
        )
        let z = clampedZoom(zoom)
        let metrics = WritingStripPageMetrics.metrics(
            pageSize: size,
            template: page.template,
            hasPDFBackground: page.hasPDFBackground
        )
        let defaultOriginX = max(0, metrics.leftMargin - 12)
        let visH = max(stripViewSize.height, 100) / z
        let defaultOriginY = max(0, metrics.topStart - visH * 0.22)
        let startOrigin = savedOrigin ?? CGPoint(x: defaultOriginX, y: defaultOriginY)

        var state = WritingStripState(
            pageSize: size,
            template: page.template,
            hasPDFBackground: page.hasPDFBackground,
            windowOrigin: startOrigin,
            zoom: z,
            isAutoAdvanceEnabled: isAutoAdvanceEnabled,
            returnMarginX: defaultOriginX
        )
        state.clampOrigin(for: stripViewSize)
        return state
    }

    /// Visible page-space width and height for the strip drawable at current magnification.
    public func visiblePageSize(for stripViewSize: CGSize) -> CGSize {
        let w = max(stripViewSize.width, 1) / zoom
        let h = max(stripViewSize.height, 1) / zoom
        return CGSize(width: w, height: h)
    }

    /// Maximum valid `windowOrigin` keeping the viewport anchored inside the page.
    public func maxOrigin(for stripViewSize: CGSize) -> CGPoint {
        let vis = visiblePageSize(for: stripViewSize)
        return CGPoint(
            x: max(0, pageSize.width - vis.width),
            y: max(0, pageSize.height - vis.height)
        )
    }

    public func clampedOrigin(_ candidate: CGPoint, for stripViewSize: CGSize) -> CGPoint {
        let maxO = maxOrigin(for: stripViewSize)
        let x = candidate.x.isFinite ? min(max(candidate.x, 0), maxO.x) : 0
        let y = candidate.y.isFinite ? min(max(candidate.y, 0), maxO.y) : 0
        return CGPoint(x: x, y: y)
    }

    public mutating func clampOrigin(for stripViewSize: CGSize) {
        windowOrigin = clampedOrigin(windowOrigin, for: stripViewSize)
    }

    /// Exact affine camera mapping page coordinates <-> strip view coordinates.
    /// Centers the page if the strip viewport is wider or taller than the page at low zoom.
    public func camera(for stripViewSize: CGSize) -> CanvasCamera {
        let viewW = max(stripViewSize.width, 1)
        let viewH = max(stripViewSize.height, 1)
        let vis = visiblePageSize(for: stripViewSize)
        let origin = clampedOrigin(windowOrigin, for: stripViewSize)

        let offsetX: CGFloat = if vis.width >= pageSize.width {
            (viewW - pageSize.width * zoom) * 0.5
        } else {
            -origin.x * zoom
        }

        let offsetY: CGFloat = if vis.height >= pageSize.height {
            (viewH - pageSize.height * zoom) * 0.5
        } else {
            -origin.y * zoom
        }

        return CanvasCamera(offset: CGPoint(x: offsetX, y: offsetY), zoom: zoom)
    }

    /// Exact page-space rectangle currently displayed in the magnified strip (clamped to page bounds).
    public func targetRectInPage(for stripViewSize: CGSize) -> CGRect {
        let visRect = camera(for: stripViewSize).visiblePageRect(viewSize: stripViewSize)
        let pageBounds = CGRect(origin: .zero, size: pageSize)
        let clipped = visRect.intersection(pageBounds)
        return clipped.isNull ? CGRect(origin: windowOrigin, size: CGSize(width: min(visRect.width, pageSize.width), height: min(visRect.height, pageSize.height))) : clipped
    }

    /// Strip view X coordinate where the right-hand auto-advance trigger zone begins.
    public func advanceZoneViewX(for stripViewSize: CGSize) -> CGFloat {
        let cam = camera(for: stripViewSize)
        let target = targetRectInPage(for: stripViewSize)
        let startPageX = advanceZoneStartPageX(for: stripViewSize)
        return cam.pageToScreen(CGPoint(x: startPageX, y: target.minY)).x
    }

    /// Page X coordinate where the right-hand auto-advance trigger zone begins.
    public func advanceZoneStartPageX(for stripViewSize: CGSize) -> CGFloat {
        let target = targetRectInPage(for: stripViewSize)
        // The final window has no more horizontal runway. Keep the line open
        // until the writer actually reaches the margin, even on a wide screen.
        let trigger = target.minX + target.width * (1.0 - advanceZoneFraction)
        let margin = pageMetrics.rightMargin - 14
        if target.maxX >= pageSize.width - 4 {
            return max(target.minX, margin)
        }
        return max(target.minX, min(trigger, margin))
    }

    /// Updates `windowOrigin` from user drag/pan, optionally refreshing the carriage-return left column.
    public mutating func moveOrigin(
        to newOrigin: CGPoint,
        stripViewSize: CGSize,
        updateReturnMargin: Bool
    ) {
        let clamped = clampedOrigin(newOrigin, for: stripViewSize)
        windowOrigin = clamped
        if updateReturnMargin {
            updateReturnMarginForCurrentPosition(stripViewSize: stripViewSize)
        }
    }

    /// Adjusts magnification smoothly while keeping `anchorViewPoint` pinned to the same page point.
    public mutating func setZoom(
        _ newZoom: CGFloat,
        anchorViewPoint: CGPoint,
        stripViewSize: CGSize
    ) {
        let clampedNew = Self.clampedZoom(newZoom)
        let oldCam = camera(for: stripViewSize)
        let anchorPage = oldCam.screenToPage(anchorViewPoint)

        zoom = clampedNew
        let desiredOrigin = CGPoint(
            x: anchorPage.x - anchorViewPoint.x / clampedNew,
            y: anchorPage.y - anchorViewPoint.y / clampedNew
        )
        windowOrigin = clampedOrigin(desiredOrigin, for: stripViewSize)
    }

    /// Re-adapts geometry cleanly after device rotation, Split View resize, or page appearance update
    /// while preserving the focal page point at the center of the strip.
    public mutating func adaptToLayoutChange(
        oldStripViewSize: CGSize,
        newStripViewSize: CGSize
    ) {
        guard newStripViewSize.width > 10, newStripViewSize.height > 10 else { return }
        if oldStripViewSize.width > 10, oldStripViewSize.height > 10 {
            let oldCenterPage = camera(for: oldStripViewSize)
                .screenToPage(CGPoint(x: oldStripViewSize.width * 0.5, y: oldStripViewSize.height * 0.5))
            let newVis = visiblePageSize(for: newStripViewSize)
            let candidate = CGPoint(
                x: oldCenterPage.x - newVis.width * 0.5,
                y: oldCenterPage.y - newVis.height * 0.5
            )
            windowOrigin = clampedOrigin(candidate, for: newStripViewSize)
        } else {
            clampOrigin(for: newStripViewSize)
        }
    }

    /// Manual left/right step target (used by the `<` and `>` controls).
    public func horizontalStepTarget(direction: CGFloat, stripViewSize: CGSize) -> CGPoint {
        let target = targetRectInPage(for: stripViewSize)
        let stepX = max(target.width * (1.0 - leftOverlapFraction - 0.12), 40)
        let candidate = CGPoint(x: windowOrigin.x + direction * stepX, y: windowOrigin.y)
        return clampedOrigin(candidate, for: stripViewSize)
    }

    /// Carriage return target: returns to the resolved left margin and advances one line down.
    /// Returns `(targetOrigin, reachedBottomBoundary)` so callers can optionally advance pages on explicit Return.
    public func returnToNextLineTarget(stripViewSize: CGSize) -> (targetOrigin: CGPoint, reachedBottom: Bool) {
        let metrics = pageMetrics
        let maxO = maxOrigin(for: stripViewSize)
        let nextRawY = windowOrigin.y + metrics.lineHeight
        let atBottomBefore = windowOrigin.y >= maxO.y - 1.0
        let nextY = min(nextRawY, maxO.y)
        let nextX = resolvedReturnX(forY: nextY, stripViewSize: stripViewSize)
        let clamped = clampedOrigin(CGPoint(x: nextX, y: nextY), for: stripViewSize)
        return (clamped, atBottomBefore && maxO.y >= 0)
    }

    /// Evaluates whether a completed writing stroke (`strokeMinPageX...strokeMaxPageX`) should trigger
    /// a horizontal slide or line wrap.
    public func evaluateAutoAdvance(
        strokeMinPageX: CGFloat,
        strokeMaxPageX: CGFloat,
        stripViewSize: CGSize
    ) -> WritingStripAdvanceDecision {
        guard isAutoAdvanceEnabled, stripViewSize.width > 10, stripViewSize.height > 10 else {
            return .none
        }

        let target = targetRectInPage(for: stripViewSize)
        guard target.width > 10 else { return .none }

        guard strokeMinPageX.isFinite, strokeMaxPageX.isFinite,
              strokeMaxPageX >= strokeMinPageX, strokeMinPageX <= target.maxX else { return .none }
        let triggerPageX = advanceZoneStartPageX(for: stripViewSize)
        guard strokeMaxPageX >= triggerPageX else {
            return .none
        }

        let maxO = maxOrigin(for: stripViewSize)
        let metrics = pageMetrics
        let atRightEdge = windowOrigin.x >= maxO.x - 4.0
        let nearPageRightMargin = strokeMaxPageX >= metrics.rightMargin - 14.0

        if !atRightEdge && !nearPageRightMargin {
            // Slide right so the stroke's trailing edge (capped near 85% of strip) lands cleanly at the left context overlap.
            let anchorX = min(max(strokeMaxPageX, triggerPageX), target.minX + target.width * 0.88)
            let desiredOriginX = anchorX - target.width * leftOverlapFraction
            let minForwardShift = target.width * 0.25
            let nextX = min(max(desiredOriginX, windowOrigin.x + minForwardShift), maxO.x)
            let nextOrigin = clampedOrigin(CGPoint(x: nextX, y: windowOrigin.y), for: stripViewSize)
            if abs(nextOrigin.x - windowOrigin.x) >= 4.0 {
                return .slideRight(targetOrigin: nextOrigin)
            }
        }

        // Already at right edge of page (or near right margin): wrap cleanly down to the next line.
        let (lineTarget, reachedBottom) = returnToNextLineTarget(stripViewSize: stripViewSize)
        // Automatic return must never bring the pen back onto the same line.
        // Only an explicit Return can move to the next page.
        if reachedBottom || lineTarget.y - windowOrigin.y < metrics.lineHeight * 0.75 {
            return .none
        }
        return .nextLine(targetOrigin: lineTarget)
    }

    /// Returns `true` when the stroke reached the extreme right edge (>90% of strip width),
    /// allowing a shorter auto-advance settle delay so rapid writers never run out of glass.
    public func isUrgentRightEdge(strokeMaxPageX: CGFloat, stripViewSize: CGSize) -> Bool {
        let target = targetRectInPage(for: stripViewSize)
        guard target.width > 10 else { return false }
        return strokeMaxPageX >= min(target.minX + target.width * 0.90, pageMetrics.rightMargin - 8)
    }

    // MARK: - Private Margin Resolution

    private mutating func updateReturnMarginForCurrentPosition(stripViewSize: CGSize) {
        let metrics = pageMetrics
        if template == .cornell, let cueX = metrics.cueColumnX {
            if let summaryY = metrics.summaryDividerY, windowOrigin.y >= summaryY - 12 {
                returnMarginX = 12
            } else if windowOrigin.x < cueX - 16 {
                returnMarginX = 12
            } else {
                returnMarginX = max(0, cueX - 6)
            }
            return
        }

        if metrics.preservesTemplateLeftMargin {
            // Ruled pages keep their vertical red margin column unless the writer intentionally works in the far-left margin.
            if windowOrigin.x < max(metrics.leftMargin - 36, 0) {
                returnMarginX = 0
            } else {
                returnMarginX = max(0, metrics.leftMargin - 12)
            }
            return
        }

        // Blank, Dotted, Grid, and PDF pages remember a user-chosen column when placed in the left half of the page.
        if windowOrigin.x <= pageSize.width * 0.55 {
            returnMarginX = windowOrigin.x
        }
    }

    private func resolvedReturnX(forY nextY: CGFloat, stripViewSize: CGSize) -> CGFloat {
        let metrics = pageMetrics
        if template == .cornell, let summaryY = metrics.summaryDividerY, nextY >= summaryY - 12 {
            return 12
        }
        let maxO = maxOrigin(for: stripViewSize)
        return min(max(returnMarginX, 0), maxO.x)
    }
}
