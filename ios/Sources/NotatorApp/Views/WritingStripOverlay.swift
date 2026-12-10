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

/// Calm bottom magnified handwriting strip tray.
/// Preserves Notator's sparse chrome invariant: one minimal 44pt control rail (step back/forward,
/// next line, auto-advance toggle, tabular zoom preset cycle, dismiss) above the live 120Hz
/// magnified Metal writing area with zero Gaussian backdrop blur.
struct WritingStripPanelView: View {
    @Bindable var store: NotatorStore
    let containerSize: CGSize

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.colorSchemeContrast) private var contrast

    private var isNarrowWidth: Bool { containerSize.width < 440 }
    private var horizontalInset: CGFloat {
        containerSize.width < 520 ? 8 : NotatorTokens.Layout.chromeInset
    }
    private var panelHeight: CGFloat {
        WritingStripState.panelHeight(for: containerSize)
    }

    var body: some View {
        if let page = store.activePage {
            let cornerRadius: CGFloat = 18
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

            VStack(spacing: 0) {
                controlRail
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
            .padding(.horizontal, horizontalInset)
            .padding(.bottom, WritingStripState.stripOuterMargin)
        }
    }

    private var controlRail: some View {
        HStack(spacing: isNarrowWidth ? 2 : 4) {
            // Navigation: Step Left, Step Right, Next Line
            railIconButton(
                symbol: "chevron.left",
                accessibilityLabel: "Step Writing Area Left"
            ) {
                store.writingStripStepBackward()
            }

            railIconButton(
                symbol: "chevron.right",
                accessibilityLabel: "Step Writing Area Right"
            ) {
                store.writingStripStepForward()
            }

            railIconButton(
                symbol: "return",
                accessibilityLabel: "Next Line"
            ) {
                store.writingStripReturnToNextLine()
            }

            Spacer(minLength: 4)

            // Auto-Advance Toggle
            let autoOn = store.writingStripAutoAdvance
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.4)
                withAnimation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion)) {
                    store.setWritingStripAutoAdvance(!autoOn)
                }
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
                    }
                    Image(systemName: "arrow.right.to.line")
                        .font(.system(size: 15, weight: autoOn ? .semibold : .medium))
                        .foregroundStyle(autoOn ? NotatorTokens.accentPrimary : NotatorTokens.inkSecondary)
                }
                .frame(width: NotatorTokens.Layout.minTouchTarget, height: WritingStripState.controlRailHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(NotatorPressButtonStyle())
            .accessibilityLabel("Auto-Advance")
            .accessibilityValue(autoOn ? "On" : "Off")
            .accessibilityAddTraits(autoOn ? .isSelected : [])

            if !isNarrowWidth {
                // Tabular Magnification Readout / Quick Cycle Pill
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.4)
                    store.cycleWritingStripZoom()
                } label: {
                    Text(String(format: "%.1f×", store.writingStripZoom))
                        .font(NotatorTokens.Typography.numericReadout)
                        .foregroundStyle(NotatorTokens.inkSecondary)
                        .padding(.horizontal, 10)
                        .frame(minWidth: 50, minHeight: 32)
                        .background(
                            Capsule()
                                .fill(NotatorTokens.surfaceControl)
                        )
                        .frame(minHeight: WritingStripState.controlRailHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(NotatorPressButtonStyle())
                .accessibilityLabel(String(format: "Magnification %.1f times", store.writingStripZoom))
                .accessibilityHint("Tap to cycle magnification")
            }

            Rectangle()
                .fill(NotatorTokens.borderSubtle)
                .frame(width: 1, height: 18)
                .padding(.horizontal, 2)

            // Dismiss Writing Strip
            railIconButton(
                symbol: "xmark",
                accessibilityLabel: "Close Writing Strip",
                tint: NotatorTokens.inkSecondary
            ) {
                withAnimation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion)) {
                    store.setWritingStripVisible(false)
                }
            }
        }
        .padding(.horizontal, 6)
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

/// Lightweight 120Hz frame-locked overlay hosted directly inside `MetalInkCanvasUIView`
/// showing the exact page region magnified by the Writing Strip.
/// Allows 1-finger dragging to reposition the strip anywhere on the page while passing all
/// Apple Pencil and multi-touch gestures straight through to the main canvas.
@MainActor
final class WritingStripTargetOverlayView: UIView {
    private let frameLayer = CAShapeLayer()
    private let advanceDividerLayer = CAShapeLayer()
    private let grabHandleLayer = CAShapeLayer()

    private var targetScreenRect: CGRect = .null
    private var advanceZoneFraction: CGFloat = 0.28
    private var isAutoAdvanceEnabled: Bool = true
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
        frameLayer.lineWidth = 1.75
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
        addGestureRecognizer(panGesture)

        updateColors()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: WritingStripTargetOverlayView, _) in
            self.updateColors()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func updateColors() {
        let accent = UIColor(hex: 0xD97757)
        let isDark = traitCollection.userInterfaceStyle == .dark
        frameLayer.strokeColor = accent.withAlphaComponent(isDark ? 0.92 : 0.88).cgColor
        frameLayer.fillColor = accent.withAlphaComponent(isDark ? 0.12 : 0.065).cgColor
        advanceDividerLayer.strokeColor = accent.withAlphaComponent(isDark ? 0.55 : 0.45).cgColor
        grabHandleLayer.fillColor = accent.withAlphaComponent(isDark ? 0.92 : 0.88).cgColor
    }

    func updateTarget(
        screenRect: CGRect?,
        isAutoAdvanceEnabled: Bool,
        advanceZoneFraction: CGFloat = 0.28
    ) {
        self.isAutoAdvanceEnabled = isAutoAdvanceEnabled
        self.advanceZoneFraction = advanceZoneFraction

        guard let rect = screenRect, !rect.isNull, rect.width >= 2, rect.height >= 2 else {
            targetScreenRect = .null
            if !isHidden {
                isHidden = true
            }
            return
        }

        targetScreenRect = rect
        if isHidden {
            isHidden = false
        }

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

        let handleW = min(max(rect.width * 0.22, 18), 32)
        let handleH: CGFloat = 4.0
        let handleRect = CGRect(
            x: rect.midX - handleW * 0.5,
            y: rect.minY - handleH * 0.5,
            width: handleW,
            height: handleH
        )
        grabHandleLayer.path = UIBezierPath(roundedRect: handleRect, cornerRadius: handleH * 0.5).cgPath

        CATransaction.commit()
    }

    /// Claims ONLY single-finger direct touches inside the target frame (or top grab handle when
    /// Draw with Finger is enabled). Apple Pencil and multi-touch gestures pass straight through
    /// to `MetalInkCanvasUIView`.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if event?.type == .hover {
            return nil
        }
        guard !isHidden, !targetScreenRect.isNull, !targetScreenRect.isEmpty else {
            return nil
        }

        if let touches = event?.allTouches {
            if touches.count > 1 {
                return nil
            }
            for t in touches where t.type == .pencil {
                return nil
            }
        }

        if isDrawWithFingerEnabled {
            let handleHit = CGRect(
                x: targetScreenRect.midX - 24,
                y: targetScreenRect.minY - 22,
                width: 48,
                height: 36
            )
            return handleHit.contains(point) ? self : nil
        }

        let minHit: CGFloat = 44
        let padX = max(8, (minHit - targetScreenRect.width) * 0.5)
        let padY = max(8, (minHit - targetScreenRect.height) * 0.5)
        let hitRect = targetScreenRect.insetBy(dx: -padX, dy: -padY)
        return hitRect.contains(point) ? self : nil
    }

    @objc private func handleDrag(_ recognizer: UIPanGestureRecognizer) {
        switch recognizer.state {
        case .began:
            recognizer.setTranslation(.zero, in: self)
        case .changed:
            let delta = recognizer.translation(in: self)
            recognizer.setTranslation(.zero, in: self)
            onDragViewDelta?(delta, false)
        case .ended, .cancelled, .failed:
            let delta = recognizer.translation(in: self)
            recognizer.setTranslation(.zero, in: self)
            onDragViewDelta?(delta, true)
        default:
            break
        }
    }
}
