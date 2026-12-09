import SwiftUI

/// Single calm draggable floating pen dock (52pt height, 26pt radius, Bottom-Center default).
/// Snaps smoothly to Bottom, Left, Right, or Top using Apple's exponential momentum projection
/// (`d = 0.998`) and under-damped spring (`damping: 0.82, response: 0.35`).
struct FloatingPenDock: View {
    @Bindable var store: NotatorStore
    let containerSize: CGSize

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @State private var dragOffset: CGSize = .zero

    private var isHorizontal: Bool { store.dockEdge.isHorizontal }
    private var currentSurface: NotatorTokens.PaperSurface {
        store.activePage?.paperSurface ?? .warmAlabaster
    }

    var body: some View {
        dockLayout
            .padding(isHorizontal ? .horizontal : .vertical, 8)
            .frame(
                width: isHorizontal ? nil : NotatorTokens.Layout.penDockHeight,
                height: isHorizontal ? NotatorTokens.Layout.penDockHeight : nil
            )
            .floatingPillSurface(cornerRadius: NotatorTokens.Layout.penDockRadius)
            .offset(dragOffset)
            .gesture(dockRepositionGesture)
    }

    @ViewBuilder
    private var dockLayout: some View {
        if isHorizontal {
            HStack(spacing: 2) {
                dockItems
            }
        } else {
            VStack(spacing: 2) {
                dockItems
            }
        }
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
                width: isHorizontal ? 1 : 20,
                height: isHorizontal ? 20 : 1
            )
            .padding(isHorizontal ? .horizontal : .vertical, 4)
    }

    private func toolButton(_ tool: ToolKind) -> some View {
        let isActive = store.toolSettings.activeTool == tool
        return Button {
            withAnimation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion)) {
                store.selectTool(tool)
            }
        } label: {
            ZStack {
                if isActive {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(NotatorTokens.accentSubtle)
                        .frame(width: 38, height: 38)
                        .overlay {
                            if differentiateWithoutColor {
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .strokeBorder(NotatorTokens.accentPrimary, lineWidth: 1.5)
                            }
                        }
                }
                Image(systemName: tool.symbolName)
                    .font(.system(size: 17, weight: isActive ? .semibold : .regular))
                    .foregroundStyle(isActive ? NotatorTokens.accentPrimary : NotatorTokens.inkSecondary)
            }
            .frame(width: NotatorTokens.Layout.minTouchTarget, height: NotatorTokens.Layout.minTouchTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tool.displayName)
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
            let swatchIdx = store.toolSettings.quickInkIndices[slot]
            let swatch = NotatorTokens.inkSwatches[min(swatchIdx, NotatorTokens.inkSwatches.count - 1)]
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
                        .frame(
                            width: NotatorTokens.Layout.quickColorDotSize + 8,
                            height: NotatorTokens.Layout.quickColorDotSize + 8
                        )
                }
            }
            .frame(width: 38, height: NotatorTokens.Layout.minTouchTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func quickSizeDot(slot: Int) -> some View {
        let isSelected = store.toolSettings.selectedQuickSizeSlot == slot
        let diameter = NotatorTokens.Layout.quickSizeDots[min(slot, NotatorTokens.Layout.quickSizeDots.count - 1)]
        let mm = store.toolSettings.quickSizePresetsMM[slot]

        return Button {
            withAnimation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion)) {
                store.selectQuickSizeSlot(slot)
            }
        } label: {
            ZStack {
                if isSelected {
                    Circle()
                        .fill(NotatorTokens.accentSubtle)
                        .frame(width: 30, height: 30)
                        .overlay {
                            if differentiateWithoutColor {
                                Circle().strokeBorder(NotatorTokens.accentPrimary, lineWidth: 1.5)
                            }
                        }
                }
                Circle()
                    .fill(isSelected ? NotatorTokens.accentPrimary : NotatorTokens.inkSecondary)
                    .frame(width: diameter, height: diameter)
            }
            .frame(width: 36, height: NotatorTokens.Layout.minTouchTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(format: "Stroke width %.1f millimeters", mm))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: - Momentum-Projected Edge Snapping (Bottom / Left / Right / Top)

    private var dockRepositionGesture: some Gesture {
        DragGesture(minimumDistance: 16, coordinateSpace: .global)
            .onChanged { value in
                if store.activePopover != .none {
                    store.activePopover = .none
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
