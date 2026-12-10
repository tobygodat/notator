import SwiftUI

/// Single calm draggable floating pen dock (58pt height, 29pt radius, Bottom-Center default).
/// Uses `AnyLayout` to preserve view identity and drag velocity across edge snaps,
/// `@Namespace` `matchedGeometryEffect` liquid sliding active indicators, `44×44pt` minimum hit
/// targets on every item, and `PopoverAnchorPreferenceKey` bounds for trigger-origin popovers.
struct FloatingPenDock: View {
    @Bindable var store: NotatorStore
    let containerSize: CGSize

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Namespace private var dockNamespace
    @State private var dragOffset: CGSize = .zero

    private var isHorizontal: Bool { store.dockEdge.isHorizontal }
    private var currentSurface: NotatorTokens.PaperSurface {
        store.activePage?.paperSurface ?? .warmAlabaster
    }

    var body: some View {
        let layout: AnyLayout = isHorizontal
            ? AnyLayout(HStackLayout(spacing: 4))
            : AnyLayout(VStackLayout(spacing: 4))

        layout {
            dockItems
        }
        .padding(isHorizontal ? .horizontal : .vertical, 10)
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
        // 1. Five Core Tools (Pen, Pencil, Highlighter, Eraser, Lasso)
        ForEach(ToolKind.allCases) { tool in
            toolButton(tool)
        }

        dockDivider

        // 2. Three Quick Color Dots
        ForEach(0..<3, id: \.self) { slot in
            quickColorDot(slot: slot)
        }

        dockDivider

        // 3. Three Quick Stroke-Size Dots
        ForEach(0..<3, id: \.self) { slot in
            quickSizeDot(slot: slot)
        }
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
                Image(systemName: tool.symbolName)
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
        .popoverAnchor(.tool(tool))
        .accessibilityLabel(tool.displayName)
        .accessibilityValue(showRulerDot ? "Straightedge active" : "")
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    private func quickColorDot(slot: Int) -> some View {
        let isHighlighter = store.toolSettings.activeTool == .highlighter
        let isSelected: Bool
        let dotColor: Color
        let name: String

        if isHighlighter {
            let swatch = NotatorTokens.highlighterSwatches[min(slot, NotatorTokens.highlighterSwatches.count - 1)]
            isSelected = store.toolSettings.selectedHighlighterIndex == slot
            dotColor = swatch.color(for: currentSurface)
            name = swatch.name
        } else {
            let quickIndices = store.toolSettings.quickInkIndices
            let swatchIdx = quickIndices.indices.contains(slot) ? quickIndices[slot] : 0
            let swatch = NotatorTokens.inkSwatches[min(max(swatchIdx, 0), NotatorTokens.inkSwatches.count - 1)]
            let isCustomSlot = store.toolSettings.customInkRGBA8 != nil && store.toolSettings.selectedQuickColorSlot == slot
            isSelected = store.toolSettings.selectedQuickColorSlot == slot && store.toolSettings.activeTool != .eraser
            dotColor = isCustomSlot
                ? Color.fromPackedRGBA8(store.toolSettings.customInkRGBA8 ?? 0x1A1918FF)
                : swatch.color(for: currentSurface)
            name = isCustomSlot ? "Custom Ink" : swatch.name
        }

        return Button {
            withAnimation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion)) {
                store.selectQuickColorSlot(slot)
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
        DragGesture(minimumDistance: 16, coordinateSpace: .global)
            .onChanged { value in
                if store.activePopover != .none {
                    withAnimation(NotatorTokens.Motion.popoverOut(reduceMotion: reduceMotion)) {
                        store.activePopover = .none
                    }
                }
                dragOffset = value.translation
            }
            .onEnded { value in
                let projectedX = value.location.x + NotatorTokens.Motion.project(velocity: value.velocity.width)
                let projectedY = value.location.y + NotatorTokens.Motion.project(velocity: value.velocity.height)

                let w = max(containerSize.width, 320)
                let h = max(containerSize.height, 320)

                let distBottom = abs(h - projectedY)
                let distTop = abs(projectedY)
                let distLeft = abs(projectedX)
                let distRight = abs(w - projectedX)

                let candidates: [(DockEdge, CGFloat)] = [
                    (.bottom, distBottom),
                    (.left, distLeft),
                    (.right, distRight),
                    (.top, distTop),
                ]
                let nextEdge = candidates.min(by: { $0.1 < $1.1 })?.0 ?? .bottom

                withAnimation(NotatorTokens.Motion.dockSnap(reduceMotion: reduceMotion)) {
                    store.dockEdge = nextEdge
                    dragOffset = .zero
                }
            }
    }
}
