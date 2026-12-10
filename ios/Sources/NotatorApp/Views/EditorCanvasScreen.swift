import SwiftUI
import UIKit

/// Isolated canvas host so mid-stroke chrome opacity/popover changes never trigger
/// `InkCanvasRepresentable.updateUIView`.
private struct IsolatedInkCanvasHost: View {
    let store: NotatorStore

    var body: some View {
        if let page = store.activePage {
            InkCanvasRepresentable(
                store: store,
                page: page,
                toolSettings: store.toolSettings,
                canvasRevision: store.canvasRevision
            )
            .ignoresSafeArea()
        } else {
            NotatorTokens.surfaceDesk
                .ignoresSafeArea()
                .onTapGesture {
                    store.dismissPopoverIfNeeded()
                }
        }
    }
}

/// Full-bleed edge-to-edge Metal paper canvas with zero-blur high-opacity Claude pills,
/// origin-anchored morphing spring popovers, zero-swallow Apple Pencil pass-through,
/// Lasso quick actions, Apple Pencil Pro Squeeze palette, live 120Hz benchmark overlay,
/// and native PDF share sheet.
struct EditorCanvasScreen: View {
    @Bindable var store: NotatorStore
    var onToggleSidebar: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shareSheetURL: IdentifiableURL? = nil

    private var chromeOpacity: Double {
        if store.focusMode { return 0.0 }
        if store.isChromeAutoFaded { return 0.22 }
        return 1.0
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                // 1. Edge-to-edge 120Hz Metal paper canvas (isolated from chrome state)
                IsolatedInkCanvasHost(store: store)

                // 2. Lasso Selection floating action pill (46pt height, 44x44pt buttons)
                if store.lassoSelectedCount > 0, let selRect = store.lassoSelectionScreenRect {
                    lassoActionPill
                        .position(
                            x: min(max(selRect.midX, 110), max(geo.size.width - 110, 110)),
                            y: max(selRect.minY - 38, 86)
                        )
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .scale(scale: 0.94).combined(with: .opacity)
                        )
                        .animation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion), value: store.lassoSelectedCount)
                }

                // 3. Floating Top Pill Row (48pt)
                VStack(spacing: 0) {
                    FloatingTopBar(
                        store: store,
                        availableWidth: geo.size.width,
                        onToggleSidebar: onToggleSidebar
                    )
                    Spacer()
                }
                .opacity(chromeOpacity)
                .allowsHitTesting(!store.focusMode && !store.isChromeAutoFaded)
                .animation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion), value: store.isChromeAutoFaded)
                .animation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion), value: store.focusMode)

                // 4. Single Persistent Draggable Edge-Snapping Floating Pen Dock (58pt)
                ZStack(alignment: store.dockEdge.alignment) {
                    Color.clear.allowsHitTesting(false)
                    FloatingPenDock(store: store, containerSize: geo.size)
                        .padding(dockEdgePadding)
                }
                .opacity(chromeOpacity)
                .allowsHitTesting(!store.focusMode && !store.isChromeAutoFaded)
                .animation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion), value: store.isChromeAutoFaded)
                .animation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion), value: store.focusMode)

                // 5. Focus Mode subtle restore pill in top-right corner when fully hidden
                if store.focusMode {
                    VStack {
                        HStack {
                            Spacer()
                            Button {
                                withAnimation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion)) {
                                    store.focusMode = false
                                }
                            } label: {
                                Image(systemName: "eye")
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(NotatorTokens.inkSecondary)
                                    .frame(width: 48, height: 48)
                                    .floatingPillSurface(cornerRadius: 24)
                            }
                            .buttonStyle(NotatorPressButtonStyle())
                            .opacity(0.75)
                            .padding(.top, NotatorTokens.Layout.chromeInset)
                            .padding(.trailing, NotatorTokens.Layout.chromeInset)
                            .accessibilityLabel("Exit Focus Mode")
                        }
                        Spacer()
                    }
                    .transition(.opacity)
                }

                // 6. Apple Pencil Pro Squeeze Compact Floating Palette (52pt, anchored near nib)
                if store.isSqueezePaletteVisible {
                    let clampedX = min(max(store.squeezePaletteAnchor.x, 210), max(geo.size.width - 210, 210))
                    let clampedY = min(max(store.squeezePaletteAnchor.y - 48, 88), max(geo.size.height - 96, 88))
                    PencilSqueezePalette(store: store)
                        .position(x: clampedX, y: clampedY)
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .scale(scale: 0.92).combined(with: .opacity)
                        )
                        .animation(NotatorTokens.Motion.squeezePalette(reduceMotion: reduceMotion), value: store.isSqueezePaletteVisible)
                }

                // 7. Live 120Hz Benchmark Progress Pill (non-blocking)
                if store.isBenchmarkRunning, let progress = store.benchmarkProgressText {
                    VStack {
                        HStack(spacing: 10) {
                            ProgressView()
                                .tint(NotatorTokens.accentPrimary)
                            Text(progress)
                                .font(NotatorTokens.Typography.numericReadout)
                                .foregroundStyle(NotatorTokens.inkPrimary)
                            Button {
                                store.cancelBenchmark()
                            } label: {
                                Text("Stop")
                                    .font(NotatorTokens.Typography.sectionLabel)
                                    .foregroundStyle(NotatorTokens.semanticDestructive)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Capsule().fill(NotatorTokens.surfaceControl))
                            }
                            .buttonStyle(NotatorPressButtonStyle())
                        }
                        .padding(.horizontal, 16)
                        .frame(height: 44)
                        .solidPopoverSurface(cornerRadius: 22)
                        .padding(.top, NotatorTokens.Layout.chromeInset + NotatorTokens.Layout.topPillHeight + 10)
                        Spacer()
                    }
                    .transition(.opacity)
                }

                // 8. Whisper Toast for 2-finger Undo / 3-finger Redo when chrome is hidden
                if let whisper = store.whisperToastText {
                    VStack {
                        Text(whisper)
                            .font(NotatorTokens.Typography.menuRow)
                            .foregroundStyle(NotatorTokens.inkPrimary)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 9)
                            .floatingPillSurface(cornerRadius: 18)
                            .padding(.top, 74)
                        Spacer()
                    }
                    .transition(.opacity)
                    .allowsHitTesting(false)
                    .animation(.easeOut(duration: 0.15), value: store.whisperToastText)
                }
            }
            .coordinateSpace(name: "NotatorChrome")
            .overlayPreferenceValue(PopoverAnchorPreferenceKey.self) { anchors in
                AnchoredPopoverOverlay(
                    store: store,
                    anchors: anchors,
                    containerSize: geo.size,
                    onExportPDF: { triggerPDFExport() }
                )
            }
        }
        .sheet(item: $shareSheetURL) { item in
            ActivityShareSheet(items: [item.url])
                .ignoresSafeArea()
        }
        .sheet(item: $store.latestBenchmarkReport) { report in
            BenchmarkResultsSheet(
                report: report,
                onRerun: {
                    store.latestBenchmarkReport = nil
                    store.startBenchmark(iterations: 5)
                },
                onDismiss: {
                    store.latestBenchmarkReport = nil
                }
            )
            .presentationDetents([.large])
        }
    }

    private var dockEdgePadding: EdgeInsets {
        let inset = NotatorTokens.Layout.chromeInset
        switch store.dockEdge {
        case .bottom:
            return EdgeInsets(top: 0, leading: inset, bottom: inset, trailing: inset)
        case .top:
            return EdgeInsets(
                top: NotatorTokens.Layout.topPillHeight + inset * 2,
                leading: inset,
                bottom: 0,
                trailing: inset
            )
        case .left:
            return EdgeInsets(top: inset, leading: inset, bottom: inset, trailing: 0)
        case .right:
            return EdgeInsets(top: inset, leading: 0, bottom: inset, trailing: inset)
        }
    }

    private var lassoActionPill: some View {
        HStack(spacing: 4) {
            Text("\(store.lassoSelectedCount) selected")
                .font(NotatorTokens.Typography.numericReadout)
                .foregroundStyle(NotatorTokens.inkSecondary)
                .padding(.horizontal, 12)

            Rectangle()
                .fill(NotatorTokens.borderSubtle)
                .frame(width: 1, height: 20)

            Button(role: .destructive) {
                store.deleteLassoSelection()
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(NotatorTokens.semanticDestructive)
                    .frame(width: NotatorTokens.Layout.minTouchTarget, height: NotatorTokens.Layout.minTouchTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(NotatorPressButtonStyle())
            .accessibilityLabel("Delete Selected Strokes")

            Button {
                store.bridge.lassoClear()
                store.lassoSelectedCount = 0
                store.lassoSelectionScreenRect = nil
                store.canvasRevision &+= 1
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(NotatorTokens.inkSecondary)
                    .frame(width: NotatorTokens.Layout.minTouchTarget, height: NotatorTokens.Layout.minTouchTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(NotatorPressButtonStyle())
            .accessibilityLabel("Clear Selection")
        }
        .padding(.horizontal, 6)
        .frame(height: 46)
        .solidPopoverSurface(cornerRadius: 23)
    }

    private func triggerPDFExport() {
        if let url = store.exportNotebookPDF() {
            shareSheetURL = IdentifiableURL(url: url)
        }
    }
}

// MARK: - Single Persistent Origin-Anchored Morphing Popover Overlay

private struct PopoverContentSizeKey: PreferenceKey {
    static let defaultValue: CGSize = CGSize(width: 320, height: 240)
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next.width > 1 && next.height > 1 {
            value = next
        }
    }
}

private struct AnchoredPopoverOverlay: View {
    @Bindable var store: NotatorStore
    let anchors: [PopoverAnchorID: Anchor<CGRect>]
    let containerSize: CGSize
    var onExportPDF: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var measuredSize: CGSize = CGSize(width: 320, height: 260)

    private var isCompactWidth: Bool { containerSize.width < 520 }

    private var targetWidth: CGFloat {
        let raw: CGFloat = switch store.activePopover {
        case .none: 320
        case .toolSettings: 332
        case .colorPalette: 320
        case .sizeSlider: 324
        case .pageSettings: 360
        case .overflowMenu: 320
        case .pageInfo: 300
        }
        return min(raw, max(containerSize.width - 32, 240))
    }

    private var anchorID: PopoverAnchorID? {
        switch store.activePopover {
        case .none:
            return nil
        case .toolSettings(let tool):
            return .tool(tool)
        case .colorPalette(let slot):
            return .colorSlot(slot)
        case .sizeSlider(let slot):
            return .sizeSlot(slot)
        case .pageSettings:
            return anchors[.pagePill] != nil ? .pagePill : .overflowMenu
        case .overflowMenu, .pageInfo:
            return .overflowMenu
        }
    }

    private var isTopPopover: Bool {
        switch store.activePopover {
        case .pageSettings, .overflowMenu, .pageInfo:
            return true
        case .none, .toolSettings, .colorPalette, .sizeSlider:
            return false
        }
    }

    var body: some View {
        GeometryReader { geo in
            if store.activePopover != .none, let id = anchorID {
                let triggerRect: CGRect = if let anchor = anchors[id] {
                    geo[anchor]
                } else {
                    fallbackTriggerRect
                }
                let placement = computePlacement(triggerRect: triggerRect, cardWidth: targetWidth, cardHeight: measuredSize.height)

                popoverCardContent
                    .frame(width: targetWidth)
                    .background(
                        GeometryReader { cardGeo in
                            Color.clear.preference(key: PopoverContentSizeKey.self, value: cardGeo.size)
                        }
                    )
                    .solidPopoverSurface(cornerRadius: NotatorTokens.Layout.popoverRadius)
                    .position(x: placement.center.x, y: placement.center.y)
                    .transition(cardTransition(origin: placement.origin, nudge: placement.nudge))
                    .animation(NotatorTokens.Motion.popoverIn(reduceMotion: reduceMotion), value: store.activePopover)
                    .animation(NotatorTokens.Motion.popoverIn(reduceMotion: reduceMotion), value: measuredSize)
            }
        }
        .onPreferenceChange(PopoverContentSizeKey.self) { newSize in
            if abs(newSize.width - measuredSize.width) > 0.5 || abs(newSize.height - measuredSize.height) > 0.5 {
                measuredSize = newSize
            }
        }
    }

    @ViewBuilder
    private var popoverCardContent: some View {
        ZStack {
            switch store.activePopover {
            case .toolSettings(let tool):
                ToolSettingsPopover(store: store, tool: tool)
                    .id("tool-\(tool.rawValue)")
                    .transition(.opacity)
            case .colorPalette(let slot):
                ColorPalettePopover(store: store, slotIndex: slot)
                    .id("color-\(slot)")
                    .transition(.opacity)
            case .sizeSlider(let slot):
                SizeSliderPopover(store: store, slotIndex: slot)
                    .id("size-\(slot)")
                    .transition(.opacity)
            case .pageSettings:
                PageSettingsPopover(store: store)
                    .id("pageSettings")
                    .transition(.opacity)
            case .overflowMenu:
                OverflowMenuPopover(
                    store: store,
                    isCompactWidth: isCompactWidth,
                    onExportPDF: onExportPDF
                )
                .id("overflowMenu")
                .transition(.opacity)
            case .pageInfo(let fromOverflow):
                PageInfoPopover(store: store, showBackButton: fromOverflow)
                    .id("pageInfo")
                    .transition(.opacity)
            case .none:
                EmptyView()
            }
        }
        .animation(.easeOut(duration: 0.11), value: store.activePopover)
    }

    private struct CardPlacement {
        let center: CGPoint
        let origin: UnitPoint
        let nudge: CGSize
    }

    private func computePlacement(triggerRect: CGRect, cardWidth: CGFloat, cardHeight: CGFloat) -> CardPlacement {
        let margin: CGFloat = NotatorTokens.Layout.chromeInset
        let gap: CGFloat = 10
        let h = max(cardHeight, 80)
        let w = max(cardWidth, 240)

        let minCenterX = margin + w * 0.5
        let maxCenterX = max(minCenterX, containerSize.width - margin - w * 0.5)
        let minCenterY = margin + h * 0.5
        let maxCenterY = max(minCenterY, containerSize.height - margin - h * 0.5)

        if isTopPopover {
            // Right-aligned under trigger pill (Page or Overflow)
            let desiredMinX = triggerRect.maxX - w
            let clampedMinX = min(max(desiredMinX, margin), max(margin, containerSize.width - margin - w))
            let cx = clampedMinX + w * 0.5
            let cy = min(max(triggerRect.maxY + gap + h * 0.5, minCenterY), maxCenterY)
            let originX = min(max((triggerRect.midX - clampedMinX) / w, 0.12), 0.92)
            return CardPlacement(
                center: CGPoint(x: cx, y: cy),
                origin: UnitPoint(x: originX, y: 0.0),
                nudge: CGSize(width: 0, height: -6)
            )
        }

        switch store.dockEdge {
        case .bottom:
            let cx = min(max(triggerRect.midX, minCenterX), maxCenterX)
            let cy = min(max(triggerRect.minY - gap - h * 0.5, minCenterY), maxCenterY)
            let cardMinX = cx - w * 0.5
            let originX = min(max((triggerRect.midX - cardMinX) / w, 0.08), 0.92)
            return CardPlacement(
                center: CGPoint(x: cx, y: cy),
                origin: UnitPoint(x: originX, y: 1.0),
                nudge: CGSize(width: 0, height: 6)
            )

        case .top:
            let cx = min(max(triggerRect.midX, minCenterX), maxCenterX)
            let cy = min(max(triggerRect.maxY + gap + h * 0.5, minCenterY), maxCenterY)
            let cardMinX = cx - w * 0.5
            let originX = min(max((triggerRect.midX - cardMinX) / w, 0.08), 0.92)
            return CardPlacement(
                center: CGPoint(x: cx, y: cy),
                origin: UnitPoint(x: originX, y: 0.0),
                nudge: CGSize(width: 0, height: -6)
            )

        case .left:
            let cx = min(max(triggerRect.maxX + gap + w * 0.5, minCenterX), maxCenterX)
            let cy = min(max(triggerRect.midY, minCenterY), maxCenterY)
            let cardMinY = cy - h * 0.5
            let originY = min(max((triggerRect.midY - cardMinY) / h, 0.10), 0.90)
            return CardPlacement(
                center: CGPoint(x: cx, y: cy),
                origin: UnitPoint(x: 0.0, y: originY),
                nudge: CGSize(width: -6, height: 0)
            )

        case .right:
            let cx = min(max(triggerRect.minX - gap - w * 0.5, minCenterX), maxCenterX)
            let cy = min(max(triggerRect.midY, minCenterY), maxCenterY)
            let cardMinY = cy - h * 0.5
            let originY = min(max((triggerRect.midY - cardMinY) / h, 0.10), 0.90)
            return CardPlacement(
                center: CGPoint(x: cx, y: cy),
                origin: UnitPoint(x: 1.0, y: originY),
                nudge: CGSize(width: 6, height: 0)
            )
        }
    }

    private var fallbackTriggerRect: CGRect {
        let inset = NotatorTokens.Layout.chromeInset
        if isTopPopover {
            return CGRect(
                x: containerSize.width - inset - 44,
                y: inset,
                width: 44,
                height: NotatorTokens.Layout.topPillHeight
            )
        }
        return CGRect(
            x: containerSize.width * 0.5 - 22,
            y: containerSize.height - inset - NotatorTokens.Layout.penDockHeight,
            width: 44,
            height: NotatorTokens.Layout.penDockHeight
        )
    }

    private func cardTransition(origin: UnitPoint, nudge: CGSize) -> AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .asymmetric(
            insertion: .scale(scale: 0.94, anchor: origin)
                .combined(with: .opacity)
                .combined(with: .offset(nudge)),
            removal: .scale(scale: 0.96, anchor: origin)
                .combined(with: .opacity)
        )
    }
}

// MARK: - Native UIActivityViewController Wrapper for PDF Export

struct IdentifiableURL: Identifiable {
    let id = UUID()
    let url: URL
}

struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
