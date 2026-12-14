import SwiftUI
import UIKit

/// Single calm draggable floating pen dock (58pt height, 29pt radius, Bottom-Center default).
/// Uses `AnyLayout` to preserve view identity and drag velocity across edge snaps,
/// `@Namespace` `matchedGeometryEffect` liquid sliding active indicators, `44×44pt` minimum hit
/// targets on every item, and `PopoverAnchorPreferenceKey` bounds for trigger-origin popovers.
struct FloatingPenDock: View {
    @Bindable var store: NotatorStore
    let containerSize: CGSize
    let edge: DockEdge
    let edgePadding: EdgeInsets
    let stripReserved: CGFloat
    private let showsPresets: Bool
    private let showsDividers: Bool
    private let spacing: CGFloat
    private let endPadding: CGFloat

    init(store: NotatorStore, containerSize: CGSize) {
        self.store = store
        self.containerSize = containerSize
        stripReserved = WritingStripState.reservedBottomHeight(
            for: containerSize,
            isVisible: store.isWritingStripVisible && store.activePage != nil
        )

        let inset = NotatorTokens.Layout.chromeInset
        let top = NotatorTokens.Layout.topPillHeight + inset * 2
        let bottom = inset + stripReserved
        let sideRoom = containerSize.height - top - bottom
        let target = NotatorTokens.Layout.minTouchTarget
        let compactLength = CGFloat(ToolKind.allCases.count + 2) * target
        let fullLength = compactLength + 4 * target

        // A short window can temporarily displace a side dock without changing the saved edge.
        edge = !store.dockEdge.isHorizontal && sideRoom < compactLength + 12 ? .bottom : store.dockEdge
        let axis = edge.isHorizontal ? containerSize.width : sideRoom
        showsPresets = axis >= fullLength + 12
        let extra = max(0, axis - (showsPresets ? fullLength : compactLength))
        let margin = edge.isHorizontal ? min(inset, floor(extra / 4)) : 0
        edgePadding = EdgeInsets(
            top: edge == .bottom ? 0 : top,
            leading: edge == .left ? inset : margin,
            bottom: edge == .top ? 0 : bottom,
            trailing: edge == .right ? inset : margin
        )

        // Compress whitespace and separators before sacrificing any 44pt touch targets.
        let spare = extra - 2 * margin
        endPadding = min(10, spare / 2)
        showsDividers = spare >= 50
        let gaps: CGFloat = (showsPresets ? 10 : 6) + (showsDividers ? 2 : 0)
        spacing = min(4, (spare - 2 * endPadding - (showsDividers ? 18 : 0)) / gaps)
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Namespace private var dockNamespace
    @State private var dragOffset: CGSize = .zero

    private var isHorizontal: Bool { edge.isHorizontal }
    private var currentSurface: NotatorTokens.PaperSurface {
        store.activePage?.paperSurface ?? .warmAlabaster
    }

    var body: some View {
        let layout: AnyLayout = isHorizontal
            ? AnyLayout(HStackLayout(spacing: spacing))
            : AnyLayout(VStackLayout(spacing: spacing))

        layout {
            dockItems
        }
        .padding(isHorizontal ? .horizontal : .vertical, endPadding)
        .frame(
            width: isHorizontal ? nil : NotatorTokens.Layout.penDockHeight,
            height: isHorizontal ? NotatorTokens.Layout.penDockHeight : nil
        )
        .floatingPillSurface(cornerRadius: NotatorTokens.Layout.penDockRadius)
        .offset(dragOffset)
        .gesture(dockRepositionGesture)
    }

    @ViewBuilder
    private var dockItems: some View {
        ForEach(ToolKind.allCases) { tool in
            toolButton(tool)
        }
        if showsDividers { dockDivider }

        if showsPresets {
            ForEach(0..<3, id: \.self) { slot in
                quickColorDot(slot: slot)
            }
            if showsDividers { dockDivider }
            ForEach(0..<3, id: \.self) { slot in
                quickSizeDot(slot: slot)
            }
        } else {
            quickColorDot(slot: currentColorSlot)
            if showsDividers { dockDivider }
            quickSizeDot(slot: min(2, max(0, store.toolSettings.selectedQuickSizeSlot)))
        }
    }

    private var currentColorSlot: Int {
        if case .colorPalette(let slot) = store.activePopover { return slot }
        return min(2, max(0, colorSettings.selectedQuickColorSlot))
    }

    private var colorSettings: ToolSettings {
        var settings = store.toolSettings
        if !showsPresets && (settings.activeTool == .eraser || settings.activeTool == .lasso) {
            settings.activeTool = settings.previousDrawingTool == .pencil ? .pencil : .pen
        }
        return settings
    }

    private var dockDivider: some View {
        Rectangle()
            .fill(NotatorTokens.borderSubtle)
            .frame(
                width: isHorizontal ? 1 : 22,
                height: isHorizontal ? 22 : 1
            )
            .padding(isHorizontal ? .horizontal : .vertical, 4)
    }

    private func toolButton(_ tool: ToolKind) -> some View {
        let isActive = store.toolSettings.activeTool == tool
        let cancelSpace = tool == .lasso && store.spaceInsertionPageID != nil
        let showRulerDot = isActive && store.toolSettings.isRulerVisible && (tool == .pen || tool == .pencil || tool == .highlighter)
        return Button {
            withAnimation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion)) {
                store.selectTool(tool)
            }
        } label: {
            ZStack {
                if isActive {
                    RoundedRectangle(cornerRadius: 21, style: .continuous)
                        .fill(NotatorTokens.accentSubtle)
                        .frame(width: 42, height: 42)
                        .overlay {
                            if differentiateWithoutColor {
                                RoundedRectangle(cornerRadius: 21, style: .continuous)
                                    .strokeBorder(NotatorTokens.accentPrimary, lineWidth: 1.5)
                            }
                        }
                        .modifier(OptionalMatchedGeometry(
                            id: "activeToolPill",
                            namespace: dockNamespace,
                            enabled: !reduceMotion
                        ))
                }
                Image(systemName: cancelSpace ? "xmark" : tool.symbolName)
                    .font(.system(size: 19, weight: isActive ? .semibold : .regular))
                    .foregroundStyle(isActive ? NotatorTokens.accentPrimary : NotatorTokens.inkSecondary)

                if showRulerDot {
                    Circle()
                        .fill(NotatorTokens.accentPrimary)
                        .frame(width: 5, height: 5)
                        .offset(y: 15)
                }
            }
            .frame(width: NotatorTokens.Layout.minTouchTarget, height: NotatorTokens.Layout.minTouchTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(NotatorPressButtonStyle())
        .overlay {
            if tool == .eraser {
                EraserDockTarget(store: store, reduceMotion: reduceMotion)
                    .accessibilityHidden(true)
            }
        }
        .popoverAnchor(.tool(tool))
        .accessibilityLabel(cancelSpace ? "Cancel Insert Space" : tool.displayName)
        .accessibilityHint(tool == .eraser ? "Hold with one finger to erase with Apple Pencil until you release." : "")
        .accessibilityValue(showRulerDot ? "Straightedge active" : "")
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    private func quickColorDot(slot: Int) -> some View {
        let settings = colorSettings
        let isSelected = !showsPresets || (settings.selectedQuickColorSlot == slot && settings.activeTool != .eraser)
        let dotColor: Color
        let name: String

        if settings.activeTool == .highlighter {
            let index = showsPresets ? slot : settings.selectedHighlighterIndex
            let swatch = NotatorTokens.highlighterSwatches[min(max(index, 0), NotatorTokens.highlighterSwatches.count - 1)]
            dotColor = swatch.color(for: currentSurface)
            name = swatch.name
        } else if let rgba = settings.customInkRGBA8, !showsPresets || settings.selectedQuickColorSlot == slot {
            dotColor = Color.fromPackedRGBA8(rgba)
            name = "Custom Ink"
        } else {
            let indices = settings.quickInkIndices
            let index = showsPresets && indices.indices.contains(slot) ? indices[slot] : settings.selectedInkSwatchIndex
            let swatch = NotatorTokens.inkSwatches[min(max(index, 0), NotatorTokens.inkSwatches.count - 1)]
            dotColor = swatch.color(for: currentSurface)
            name = swatch.name
        }

        return Button {
            withAnimation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion)) {
                if showsPresets {
                    store.selectQuickColorSlot(slot)
                } else {
                    if store.toolSettings.activeTool != settings.activeTool {
                        store.selectTool(settings.activeTool)
                    }
                    // Opening the palette must not reset a custom ink or a non-preset highlight.
                    store.togglePencilPopover(.colorPalette(slotIndex: slot))
                }
            }
        } label: {
            ZStack {
                Circle()
                    .fill(dotColor)
                    .frame(
                        width: NotatorTokens.Layout.quickColorDotSize,
                        height: NotatorTokens.Layout.quickColorDotSize
                    )
                    .overlay(Circle().strokeBorder(NotatorTokens.borderHairline, lineWidth: 0.75))

                if isSelected {
                    Circle()
                        .strokeBorder(NotatorTokens.accentPrimary, lineWidth: 2)
                        .frame(width: 32, height: 32)
                        .modifier(OptionalMatchedGeometry(
                            id: "activeColorRing",
                            namespace: dockNamespace,
                            enabled: !reduceMotion
                        ))
                }
            }
            .frame(width: NotatorTokens.Layout.minTouchTarget, height: NotatorTokens.Layout.minTouchTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(NotatorPressButtonStyle())
        .popoverAnchor(.colorSlot(slot))
        .accessibilityLabel(name)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func quickSizeDot(slot: Int) -> some View {
        let isSelected = store.toolSettings.selectedQuickSizeSlot == slot
        let diameter = NotatorTokens.Layout.quickSizeDots[min(slot, NotatorTokens.Layout.quickSizeDots.count - 1)]
        let presets = store.toolSettings.quickSizePresetsMM
        let mm = presets.indices.contains(slot) ? presets[slot] : store.toolSettings.activeStrokeWidthMM

        return Button {
            withAnimation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion)) {
                store.selectQuickSizeSlot(slot)
            }
        } label: {
            ZStack {
                if isSelected {
                    Circle()
                        .fill(NotatorTokens.accentSubtle)
                        .frame(width: 34, height: 34)
                        .overlay {
                            if differentiateWithoutColor {
                                Circle().strokeBorder(NotatorTokens.accentPrimary, lineWidth: 1.5)
                            }
                        }
                        .modifier(OptionalMatchedGeometry(
                            id: "activeSizeCircle",
                            namespace: dockNamespace,
                            enabled: !reduceMotion
                        ))
                }
                Circle()
                    .fill(isSelected ? NotatorTokens.accentPrimary : NotatorTokens.inkSecondary)
                    .frame(width: diameter, height: diameter)
            }
            .frame(width: NotatorTokens.Layout.minTouchTarget, height: NotatorTokens.Layout.minTouchTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(NotatorPressButtonStyle())
        .popoverAnchor(.sizeSlot(slot))
        .accessibilityLabel(String(format: "Stroke width %.1f millimeters", mm))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: - Momentum-Projected Edge Snapping (Bottom / Left / Right / Top)

    private var dockRepositionGesture: some Gesture {
        DragGesture(minimumDistance: 16, coordinateSpace: .named("NotatorChrome"))
            .onChanged { value in
                guard !store.isUsingTemporaryEraser else { return }
                if store.activePopover != .none {
                    withAnimation(NotatorTokens.Motion.popoverOut(reduceMotion: reduceMotion)) {
                        store.activePopover = .none
                    }
                }
                dragOffset = value.translation
            }
            .onEnded { value in
                guard dragOffset != .zero else { return }
                let projectedX = value.location.x + NotatorTokens.Motion.project(velocity: value.velocity.width)
                let projectedY = value.location.y + NotatorTokens.Motion.project(velocity: value.velocity.height)

                let distBottom = abs(containerSize.height - stripReserved - projectedY)
                let distTop = abs(projectedY)
                let distLeft = abs(projectedX)
                let distRight = abs(containerSize.width - projectedX)

                let candidates: [(DockEdge, CGFloat)] = [
                    (.bottom, distBottom),
                    (.left, distLeft),
                    (.right, distRight),
                    (.top, distTop),
                ]
                let nextEdge = candidates.min(by: { $0.1 < $1.1 })?.0 ?? .bottom

                withAnimation(reduceMotion ? nil : NotatorTokens.Motion.dockSnap(reduceMotion: false)) {
                    store.dockEdge = nextEdge
                    dragOffset = .zero
                }
            }
    }
}

// Keep the hold local to the 44 pt dock target. UIKit can distinguish a finger
// from Pencil and reject palm-sized contacts before starting the hold timer.
struct EraserDockTarget: UIViewRepresentable {
    let store: NotatorStore
    let reduceMotion: Bool

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap))
        let hold = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.hold(_:)))
        hold.minimumPressDuration = 0.28
        hold.allowableMovement = 12
        hold.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        tap.delegate = context.coordinator
        hold.delegate = context.coordinator
        tap.require(toFail: hold)
        view.addGestureRecognizer(tap)
        view.addGestureRecognizer(hold)
        return view
    }

    func makeCoordinator() -> Coordinator { Coordinator(store: store, reduceMotion: reduceMotion) }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.reduceMotion = reduceMotion
    }

    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) {
        coordinator.store.endTemporaryEraser()
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        let store: NotatorStore
        var reduceMotion: Bool

        init(store: NotatorStore, reduceMotion: Bool) {
            self.store = store
            self.reduceMotion = reduceMotion
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            // A broad fingertip can exceed the palm cutoff. Only filter sustained holds.
            guard gestureRecognizer is UILongPressGestureRecognizer else { return true }
            return touch.type == .direct && touch.majorRadius <= 26 &&
                [.pen, .pencil, .highlighter].contains(store.toolSettings.activeTool)
        }

        @objc func tap() {
            guard !store.isMainCanvasStrokeActive, !store.isWritingStripStrokeActive else { return }
            withAnimation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion)) {
                store.selectTool(.eraser)
            }
        }

        @objc func hold(_ gesture: UILongPressGestureRecognizer) {
            withAnimation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion)) {
                switch gesture.state {
                case .began:
                    store.beginTemporaryEraser()
                    if store.isUsingTemporaryEraser { UISelectionFeedbackGenerator().selectionChanged() }
                case .ended, .failed, .cancelled:
                    store.endTemporaryEraser()
                default:
                    break
                }
            }
        }
    }
}
