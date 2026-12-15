import CoreGraphics
import QuartzCore
import SwiftUI
import UIKit

/// Isolated SwiftUI wrapper for the magnified writing Metal canvas so chrome/popover state
/// changes never force unnecessary `WritingStripCanvasRepresentable.updateUIView` churn.
private struct IsolatedWritingStripCanvasHost: View {
    let store: NotatorStore
    let page: PageSummary

    var body: some View {
        WritingStripCanvasRepresentable(
            store: store,
            page: page,
            toolSettings: store.toolSettings,
            isAutoAdvanceEnabled: store.writingStripAutoAdvance,
            zoom: store.writingStripZoom,
            canvasRevision: store.canvasRevision
        )
    }
}

/// Pure responsive layout budget for the Writing Strip's 44pt control rail.
/// Preserves every 44×44pt touch target across Slide Over, Split View, and Dynamic Type
/// without needlessly dropping the magnification cycle control when horizontal room exists.
struct WritingStripRailLayout: Equatable, Sendable {
    let horizontalInset: CGFloat
    let railPadding: CGFloat
    let itemSpacing: CGFloat
    let dividerPadding: CGFloat
    let showsZoomButton: Bool
    let zoomPillMinWidth: CGFloat
    let zoomPillHorizontalPadding: CGFloat

    static func resolve(
        containerWidth: CGFloat,
        isAccessibilityDynamicType: Bool = false
    ) -> WritingStripRailLayout {
        let width = containerWidth.isFinite ? max(containerWidth, 0) : 0
        let horizontalInset: CGFloat = width < 520 ? 8 : NotatorTokens.Layout.chromeInset
        let isCompact = width < 440
        let railPadding: CGFloat = isCompact ? 4 : 6
        let itemSpacing: CGFloat = isCompact ? 0 : 4
        let dividerPadding: CGFloat = isCompact ? 1 : 2
        let zoomPillMinWidth: CGFloat = isCompact ? 46 : 50
        let zoomPillHorizontalPadding: CGFloat = isCompact ? 8 : 10

        let innerWidth = width - horizontalInset * 2 - railPadding * 2
        // 5 icon buttons (44pt each) + 1pt divider + minimal spacer separation.
        let baseControlsWidth = NotatorTokens.Layout.minTouchTarget * 5
            + 1 + dividerPadding * 2
            + itemSpacing * 6
            + 2
        let zoomEstimate = isAccessibilityDynamicType
            ? max(zoomPillMinWidth + 24, 72)
            : zoomPillMinWidth + itemSpacing
        let showsZoomButton = innerWidth >= baseControlsWidth + zoomEstimate

        return WritingStripRailLayout(
            horizontalInset: horizontalInset,
            railPadding: railPadding,
            itemSpacing: itemSpacing,
            dividerPadding: dividerPadding,
            showsZoomButton: showsZoomButton,
            zoomPillMinWidth: zoomPillMinWidth,
            zoomPillHorizontalPadding: zoomPillHorizontalPadding
        )
    }
}

/// Shared warmed haptic generator so rapid taps on Writing Strip controls avoid cold-start allocation.
@MainActor
private enum WritingStripHaptics {
    private static let light = UIImpactFeedbackGenerator(style: .light)

    static func tap(intensity: CGFloat = 0.4) {
        light.impactOccurred(intensity: intensity)
        light.prepare()
    }
}

struct WritingStripPanelView: View {
    @Bindable var store: NotatorStore
    let containerSize: CGSize

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var railLayout: WritingStripRailLayout {
        WritingStripRailLayout.resolve(
            containerWidth: containerSize.width,
            isAccessibilityDynamicType: dynamicTypeSize.isAccessibilitySize
        )
    }
    private var panelHeight: CGFloat {
        WritingStripState.panelHeight(for: containerSize)
    }

    var body: some View {
        if let page = store.activePage {
            let cornerRadius: CGFloat = 18
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            let layout = railLayout

            VStack(spacing: 0) {
                controlRail(layout: layout)
                Rectangle()
                    .fill(NotatorTokens.borderSubtle)
                    .frame(height: 1)
                IsolatedWritingStripCanvasHost(store: store, page: page)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity)
            .frame(height: panelHeight)
            .background(
                shape.fill(reduceTransparency ? NotatorTokens.surfaceSidebar : NotatorTokens.surfacePill)
            )
            .clipShape(shape)
            .overlay(
                shape.strokeBorder(
                    contrast == .increased
                        ? NotatorTokens.borderHairlineHighContrast
                        : NotatorTokens.borderHairline,
                    lineWidth: contrast == .increased ? 1.5 : NotatorTokens.Layout.hairlineWidth
                )
            )
            .shadow(color: Color.black.opacity(0.11), radius: 14, x: 0, y: -3)
            .padding(.horizontal, layout.horizontalInset)
            .padding(.bottom, WritingStripState.stripOuterMargin)
        }
    }

    private func controlRail(layout: WritingStripRailLayout) -> some View {
        HStack(spacing: layout.itemSpacing) {
            // Navigation: Step Left, Step Right, Next Line
            railIconButton(
                symbol: "chevron.left",
                accessibilityLabel: "Step Writing Area Left"
            ) {
                store.dismissPopoverIfNeeded()
                store.writingStripStepBackward()
            }

            railIconButton(
                symbol: "chevron.right",
                accessibilityLabel: "Step Writing Area Right"
            ) {
                store.dismissPopoverIfNeeded()
                store.writingStripStepForward()
            }

            railIconButton(
                symbol: "return",
                accessibilityLabel: "Next Line"
            ) {
                store.dismissPopoverIfNeeded()
                store.writingStripReturnToNextLine()
            }

            Spacer(minLength: 2)

            // Auto-Advance Toggle
            let autoOn = store.writingStripAutoAdvance
            Button {
                store.dismissPopoverIfNeeded()
                WritingStripHaptics.tap()
                store.setWritingStripAutoAdvance(!autoOn)
            } label: {
                ZStack {
                    if autoOn {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(NotatorTokens.accentSubtle)
                            .frame(width: 36, height: 34)
                            .overlay {
                                if differentiateWithoutColor || contrast == .increased {
                                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                                        .strokeBorder(NotatorTokens.accentPrimary, lineWidth: 1.5)
                                }
                            }
                            .transition(.opacity)
                    }
                    Image(systemName: "arrow.right.to.line")
                        .font(.system(size: 15, weight: autoOn ? .semibold : .medium))
                        .foregroundStyle(autoOn ? NotatorTokens.accentPrimary : NotatorTokens.inkSecondary)
                }
                .animation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion), value: autoOn)
                .frame(width: NotatorTokens.Layout.minTouchTarget, height: WritingStripState.controlRailHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(NotatorPressButtonStyle())
            .accessibilityLabel("Auto-Advance")
            .accessibilityValue(autoOn ? "On" : "Off")
            .accessibilityAddTraits(autoOn ? .isSelected : [])

            if layout.showsZoomButton {
                // Tabular Magnification Readout / Quick Cycle Pill
                Button {
                    store.dismissPopoverIfNeeded()
                    WritingStripHaptics.tap()
                    store.cycleWritingStripZoom()
                } label: {
                    Text(String(format: "%.1f×", store.writingStripZoom))
                        .font(NotatorTokens.Typography.numericReadout)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .contentTransition(reduceMotion ? .identity : .numericText())
                        .animation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion), value: store.writingStripZoom)
                        .foregroundStyle(NotatorTokens.inkSecondary)
                        .padding(.horizontal, layout.zoomPillHorizontalPadding)
                        .frame(minWidth: layout.zoomPillMinWidth, minHeight: 32)
                        .background(
                            Capsule()
                                .fill(NotatorTokens.surfaceControl)
                        )
                        .overlay {
                            if contrast == .increased {
                                Capsule()
                                    .strokeBorder(NotatorTokens.borderHairlineHighContrast, lineWidth: 1)
                            }
                        }
                        .frame(
                            minWidth: NotatorTokens.Layout.minTouchTarget,
                            minHeight: WritingStripState.controlRailHeight
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(NotatorPressButtonStyle())
                .accessibilityLabel("Magnification")
                .accessibilityValue(String(format: "%.1f times", store.writingStripZoom))
                .accessibilityHint("Tap to cycle magnification")
            }

            Rectangle()
                .fill(NotatorTokens.borderSubtle)
                .frame(width: 1, height: 18)
                .padding(.horizontal, layout.dividerPadding)
                .accessibilityHidden(true)

            // Dismiss Writing Strip
            railIconButton(
                symbol: "xmark",
                accessibilityLabel: "Close Writing Strip",
                tint: NotatorTokens.inkSecondary
            ) {
                store.dismissPopoverIfNeeded()
                withAnimation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion)) {
                    store.setWritingStripVisible(false)
                }
            }
        }
        .padding(.horizontal, layout.railPadding)
        .frame(height: WritingStripState.controlRailHeight)
    }

    private func railIconButton(
        symbol: String,
        accessibilityLabel: String,
        tint: Color = NotatorTokens.inkPrimary,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: NotatorTokens.Layout.minTouchTarget, height: WritingStripState.controlRailHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(NotatorPressButtonStyle())
        .accessibilityLabel(accessibilityLabel)
    }
}

/// Let a fresh grab through even if the previous touch ends in the same event.
@MainActor
enum WritingStripTargetTouchPolicy {
    static func allowsSingleFingerDrag(touches: Set<UITouch>) -> Bool {
        var hasFinger = false
        for touch in touches where touch.phase != .ended && touch.phase != .cancelled {
            guard !hasFinger, allowsFinger(touch) else { return false }
            hasFinger = true
        }
        return true
    }

    static func allowsFinger(_ touch: UITouch) -> Bool {
        touch.type == .direct && PalmRejection.allowsGesture(
            radius: touch.majorRadius, pencilDown: false, pinching: false,
            protectWriting: false, hovering: false, sinceLift: 1
        )
    }
}

/// Lightweight 120Hz frame-locked overlay hosted directly inside `MetalInkCanvasUIView`
/// showing the exact page region magnified by the Writing Strip.
/// Allows 1-finger dragging to reposition the strip anywhere on the page while passing all
/// Apple Pencil, palm, and multi-touch gestures straight through to the main canvas.
@MainActor
final class WritingStripTargetOverlayView: UIView {
    private let frameLayer = CAShapeLayer()
    private let advanceDividerLayer = CAShapeLayer()
    private let grabHandleLayer = CAShapeLayer()

    private var targetScreenRect: CGRect = .null
    private var advanceZoneFraction: CGFloat = 0.28
    private var isAutoAdvanceEnabled: Bool = true
    private(set) var isDraggingTarget: Bool = false
    var isDrawWithFingerEnabled: Bool = false

    /// Reports `(deltaViewPoints, finished)` while the user drags the target box on the full page.
    var onDragViewDelta: ((CGPoint, Bool) -> Void)?

    private var panGesture: UIPanGestureRecognizer!

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        isHidden = true
        isMultipleTouchEnabled = false

        frameLayer.actions = ["path": NSNull(), "hidden": NSNull()]
        layer.addSublayer(frameLayer)

        advanceDividerLayer.actions = ["path": NSNull(), "hidden": NSNull()]
        advanceDividerLayer.lineWidth = 1.0
        advanceDividerLayer.lineDashPattern = [3, 3]
        advanceDividerLayer.fillColor = nil
        layer.addSublayer(advanceDividerLayer)

        grabHandleLayer.actions = ["path": NSNull(), "hidden": NSNull()]
        grabHandleLayer.strokeColor = nil
        layer.addSublayer(grabHandleLayer)

        panGesture = UIPanGestureRecognizer(target: self, action: #selector(handleDrag(_:)))
        panGesture.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        panGesture.minimumNumberOfTouches = 1
        panGesture.maximumNumberOfTouches = 1
        panGesture.delegate = self
        addGestureRecognizer(panGesture)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updateColors()
        CATransaction.commit()

        registerForTraitChanges([
            UITraitUserInterfaceStyle.self,
            UITraitAccessibilityContrast.self,
        ]) { (self: WritingStripTargetOverlayView, _) in
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.updateColors()
            CATransaction.commit()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil && isDraggingTarget {
            cancelActiveDrag()
        }
    }

    nonisolated static func grabHandleRect(
        for rect: CGRect,
        isDragging: Bool,
        reduceMotion: Bool
    ) -> CGRect {
        let expand = isDragging && !reduceMotion
        let baseW = min(max(rect.width * 0.22, 18), 32)
        let handleW = min(rect.width, expand ? min(baseW + 4, 36) : baseW)
        let handleH: CGFloat = expand ? 5.0 : 4.0
        return CGRect(
            x: rect.midX - max(handleW, 4) * 0.5,
            y: rect.minY - handleH * 0.5,
            width: max(handleW, 4),
            height: handleH
        )
    }

    nonisolated static func hitRect(
        for targetRect: CGRect,
        isDrawWithFingerEnabled: Bool
    ) -> CGRect {
        guard !targetRect.isNull, !targetRect.isEmpty, targetRect.width >= 2, targetRect.height >= 2 else {
            return .null
        }
        let minHit = NotatorTokens.Layout.minTouchTarget
        if isDrawWithFingerEnabled {
            let handleW = grabHandleRect(for: targetRect, isDragging: false, reduceMotion: true).width
            let hitW = max(minHit + 4, handleW + 16)
            return CGRect(
                x: targetRect.midX - hitW * 0.5,
                y: targetRect.minY - 26,
                width: hitW,
                height: minHit
            )
        }
        let padX = max(8, (minHit - targetRect.width) * 0.5)
        let padY = max(8, (minHit - targetRect.height) * 0.5)
        return targetRect.insetBy(dx: -padX, dy: -padY)
    }

    private func updateColors() {
        let accent = UIColor(hex: 0xD97757)
        let isDark = traitCollection.userInterfaceStyle == .dark
        let highContrast = traitCollection.accessibilityContrast == .high

        let baseLineWidth: CGFloat = highContrast ? 2.25 : 1.75
        frameLayer.lineWidth = isDraggingTarget ? baseLineWidth + 0.5 : baseLineWidth

        let strokeAlpha: CGFloat = if isDraggingTarget || highContrast {
            1.0
        } else {
            isDark ? 0.92 : 0.88
        }
        let fillAlpha: CGFloat = if isDraggingTarget {
            isDark ? 0.18 : 0.11
        } else {
            isDark ? 0.12 : 0.065
        }
        let dividerAlpha: CGFloat = highContrast
            ? (isDark ? 0.78 : 0.70)
            : (isDark ? 0.55 : 0.45)

        frameLayer.strokeColor = accent.withAlphaComponent(strokeAlpha).cgColor
        frameLayer.fillColor = accent.withAlphaComponent(fillAlpha).cgColor
        advanceDividerLayer.strokeColor = accent.withAlphaComponent(dividerAlpha).cgColor
        grabHandleLayer.fillColor = accent.withAlphaComponent(strokeAlpha).cgColor
    }

    private func updateLayerGeometry() {
        let rect = targetScreenRect
        guard !rect.isNull, rect.width >= 2, rect.height >= 2 else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let cornerRadius = min(6.0, min(rect.width, rect.height) * 0.2)
        frameLayer.path = UIBezierPath(roundedRect: rect, cornerRadius: cornerRadius).cgPath

        let showAdvance = isAutoAdvanceEnabled && rect.width >= 28
        advanceDividerLayer.isHidden = !showAdvance
        if showAdvance {
            let splitX = rect.minX + rect.width * (1.0 - advanceZoneFraction)
            let div = UIBezierPath()
            div.move(to: CGPoint(x: splitX, y: rect.minY + 2))
            div.addLine(to: CGPoint(x: splitX, y: rect.maxY - 2))
            advanceDividerLayer.path = div.cgPath
        }

        let handleRect = Self.grabHandleRect(
            for: rect,
            isDragging: isDraggingTarget,
            reduceMotion: UIAccessibility.isReduceMotionEnabled
        )
        grabHandleLayer.path = UIBezierPath(roundedRect: handleRect, cornerRadius: handleRect.height * 0.5).cgPath

        CATransaction.commit()
    }

    private func setDraggingTarget(_ dragging: Bool) {
        guard isDraggingTarget != dragging else { return }
        isDraggingTarget = dragging

        CATransaction.begin()
        if UIAccessibility.isReduceMotionEnabled {
            CATransaction.setDisableActions(true)
        } else {
            CATransaction.setAnimationDuration(dragging ? 0.11 : 0.16)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        }
        updateColors()
        CATransaction.commit()

        updateLayerGeometry()
    }

    private func cancelActiveDrag() {
        setDraggingTarget(false)
        if panGesture.isEnabled {
            panGesture.isEnabled = false
            panGesture.isEnabled = true
        }
    }

    private func isSuperviewMultiTouchActive() -> Bool {
        guard let recognizers = superview?.gestureRecognizers else { return false }
        for recognizer in recognizers where recognizer !== panGesture {
            if recognizer is UIPinchGestureRecognizer,
               recognizer.state == .began || recognizer.state == .changed
            {
                return true
            }
            if recognizer is UIPanGestureRecognizer,
               recognizer.numberOfTouches >= 2,
               recognizer.state == .began || recognizer.state == .changed
            {
                return true
            }
        }
        return false
    }

    func updateTarget(
        screenRect: CGRect?,
        isAutoAdvanceEnabled: Bool,
        advanceZoneFraction: CGFloat = 0.28
    ) {
        guard let rect = screenRect, !rect.isNull, rect.width >= 2, rect.height >= 2 else {
            self.isAutoAdvanceEnabled = isAutoAdvanceEnabled
            self.advanceZoneFraction = advanceZoneFraction
            targetScreenRect = .null
            if isDraggingTarget {
                cancelActiveDrag()
            }
            if !isHidden {
                isHidden = true
            }
            return
        }

        let unchanged = !isHidden &&
            targetScreenRect == rect &&
            self.isAutoAdvanceEnabled == isAutoAdvanceEnabled &&
            self.advanceZoneFraction == advanceZoneFraction
        self.isAutoAdvanceEnabled = isAutoAdvanceEnabled
        self.advanceZoneFraction = advanceZoneFraction
        targetScreenRect = rect

        if isHidden {
            isHidden = false
        }
        if unchanged {
            return
        }

        updateLayerGeometry()
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, event?.type != .hover, !targetScreenRect.isEmpty else { return nil }
        let hitRect = Self.hitRect(for: targetScreenRect, isDrawWithFingerEnabled: isDrawWithFingerEnabled)
        guard hitRect.contains(point) else { return nil }
        if let touches = event?.allTouches,
           !WritingStripTargetTouchPolicy.allowsSingleFingerDrag(touches: touches) { return nil }
        return self
    }

    @objc private func handleDrag(_ recognizer: UIPanGestureRecognizer) {
        if isSuperviewMultiTouchActive() {
            if isDraggingTarget {
                cancelActiveDrag()
            }
            return
        }

        switch recognizer.state {
        case .began, .changed:
            if recognizer.state == .began {
                setDraggingTarget(true)
                WritingStripHaptics.tap(intensity: 0.35)
            }
            // The first translation already includes the movement needed to recognize a pan.
            let delta = recognizer.translation(in: self)
            recognizer.setTranslation(.zero, in: self)
            guard delta.x.isFinite, delta.y.isFinite, delta != .zero else { return }
            onDragViewDelta?(delta, false)
        case .ended:
            let delta = recognizer.translation(in: self)
            recognizer.setTranslation(.zero, in: self)
            let wasDragging = isDraggingTarget
            setDraggingTarget(false)
            guard wasDragging else { return }
            let safeDelta = (delta.x.isFinite && delta.y.isFinite) ? delta : .zero
            onDragViewDelta?(safeDelta, true)
        case .cancelled, .failed:
            recognizer.setTranslation(.zero, in: self)
            setDraggingTarget(false)
        default:
            break
        }
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === panGesture else { return true }
        guard !isHidden, !targetScreenRect.isNull, !targetScreenRect.isEmpty else { return false }
        guard gestureRecognizer.numberOfTouches == 1, !isSuperviewMultiTouchActive() else { return false }
        return true
    }
}

extension WritingStripTargetOverlayView: UIGestureRecognizerDelegate {
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        // Yield cleanly to a 2-finger pinch on the main canvas if a second finger lands.
        gestureRecognizer === panGesture && otherGestureRecognizer is UIPinchGestureRecognizer
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        gestureRecognizer === panGesture && WritingStripTargetTouchPolicy.allowsFinger(touch)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive event: UIEvent) -> Bool {
        guard gestureRecognizer === panGesture else { return true }
        guard let touches = event.allTouches else { return true }
        guard WritingStripTargetTouchPolicy.allowsSingleFingerDrag(touches: touches) else {
            if isDraggingTarget {
                cancelActiveDrag()
            }
            return false
        }
        return true
    }
}
