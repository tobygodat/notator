import SwiftUI
import UIKit

/// Full-bleed edge-to-edge Metal paper canvas with floating Claude-inspired pills,
/// anchored solid spring popovers, distraction-free auto-fade, Lasso quick actions,
/// Apple Pencil Pro Squeeze palette, and native PDF share sheet.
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
                // 1. Edge-to-edge 120Hz Metal paper canvas
                if let page = store.activePage {
                    InkCanvasRepresentable(store: store, page: page)
                        .ignoresSafeArea()
                } else {
                    NotatorTokens.surfaceDesk
                        .ignoresSafeArea()
                }

                // 2. Lasso Selection floating action pill (Delete / Clear) when strokes selected
                if store.lassoSelectedCount > 0, let selRect = store.lassoSelectionScreenRect {
                    lassoActionPill
                        .position(
                            x: min(max(selRect.midX, 90), max(geo.size.width - 90, 90)),
                            y: max(selRect.minY - 34, 82)
                        )
                        .transition(.scale(scale: 0.92).combined(with: .opacity))
                }

                // 3. Dismiss backdrop when any popover is open (transparent, zero dim)
                if store.activePopover != .none {
                    Color.clear
                        .contentShape(Rectangle())
                        .ignoresSafeArea()
                        .onTapGesture {
                            withAnimation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion)) {
                                store.activePopover = .none
                            }
                        }
                }

                // 4. Floating Top Pill Row (44pt)
                VStack(spacing: 0) {
                    FloatingTopBar(
                        store: store,
                        availableWidth: geo.size.width,
                        onToggleSidebar: onToggleSidebar,
                        onExportPDF: { triggerPDFExport() }
                    )
                    .opacity(chromeOpacity)
                    .allowsHitTesting(!store.focusMode && !store.isChromeAutoFaded)

                    // Top-anchored popovers (Page Settings / Page Info)
                    if store.activePopover == .pageSettings || store.activePopover == .pageInfo {
                        HStack {
                            Spacer()
                            if store.activePopover == .pageSettings {
                                PageSettingsPopover(store: store)
                            } else if store.activePopover == .pageInfo {
                                PageInfoPopover(store: store)
                            }
                        }
                        .padding(.trailing, NotatorTokens.Layout.chromeInset)
                        .padding(.top, 8)
                        .transition(popoverTransition(edge: .top))
                    }

                    Spacer()
                }

                // 5. Draggable Edge-Snapping Floating Pen Dock + Anchored Tool/Color/Size Popovers
                dockAndPopoverLayer(containerSize: geo.size)
                    .opacity(chromeOpacity)
                    .allowsHitTesting(!store.focusMode && !store.isChromeAutoFaded)

                // 6. Focus Mode subtle restore pill in top-right corner when fully hidden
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
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(NotatorTokens.inkSecondary)
                                    .frame(width: 44, height: 44)
                                    .floatingPillSurface(cornerRadius: 22)
                            }
                            .buttonStyle(.plain)
                            .opacity(0.65)
                            .padding(.top, NotatorTokens.Layout.chromeInset)
                            .padding(.trailing, NotatorTokens.Layout.chromeInset)
                            .accessibilityLabel("Exit Focus Mode")
                        }
                        Spacer()
                    }
                }

                // 7. Apple Pencil Pro Squeeze Compact Floating Palette (anchored near nib)
                if store.isSqueezePaletteVisible {
                    let clampedX = min(max(store.squeezePaletteAnchor.x, 190), max(geo.size.width - 190, 190))
                    let clampedY = min(max(store.squeezePaletteAnchor.y - 44, 84), max(geo.size.height - 92, 84))
                    PencilSqueezePalette(store: store)
                        .position(x: clampedX, y: clampedY)
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .scale(scale: 0.88).combined(with: .opacity)
                        )
                }

                // 8. Whisper Toast for 2-finger Undo / 3-finger Redo when chrome is hidden
                if let whisper = store.whisperToastText {
                    VStack {
                        Text(whisper)
                            .font(NotatorTokens.Typography.controlLabel)
                            .foregroundStyle(NotatorTokens.inkPrimary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .floatingPillSurface(cornerRadius: 16)
                            .padding(.top, 64)
                        Spacer()
                    }
                    .transition(.opacity)
                    .allowsHitTesting(false)
                }
            }
            .animation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion), value: store.isChromeAutoFaded)
            .animation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion), value: store.focusMode)
            .animation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion), value: store.activePopover)
            .animation(NotatorTokens.Motion.squeezePalette(reduceMotion: reduceMotion), value: store.isSqueezePaletteVisible)
            .animation(.easeInOut(duration: 0.16), value: store.whisperToastText)
        }
        .sheet(item: $shareSheetURL) { item in
            ActivityShareSheet(items: [item.url])
                .ignoresSafeArea()
        }
    }

    // MARK: - Dock + Anchored Popover Positioning

    @ViewBuilder
    private func dockAndPopoverLayer(containerSize: CGSize) -> some View {
        let inset = NotatorTokens.Layout.chromeInset
        switch store.dockEdge {
        case .bottom:
            VStack(spacing: 10) {
                Spacer()
                dockPopoverView
                    .transition(popoverTransition(edge: .bottom))
                FloatingPenDock(store: store, containerSize: containerSize)
            }
            .padding(.bottom, inset)

        case .top:
            VStack(spacing: 10) {
                FloatingPenDock(store: store, containerSize: containerSize)
                    .padding(.top, NotatorTokens.Layout.topPillHeight + inset * 2)
                dockPopoverView
                    .transition(popoverTransition(edge: .top))
                Spacer()
            }

        case .left:
            HStack(spacing: 10) {
                FloatingPenDock(store: store, containerSize: containerSize)
                dockPopoverView
                    .transition(popoverTransition(edge: .leading))
                Spacer()
            }
            .padding(.leading, inset)

        case .right:
            HStack(spacing: 10) {
                Spacer()
                dockPopoverView
                    .transition(popoverTransition(edge: .trailing))
                FloatingPenDock(store: store, containerSize: containerSize)
            }
            .padding(.trailing, inset)
        }
    }

    @ViewBuilder
    private var dockPopoverView: some View {
        switch store.activePopover {
        case .toolSettings(let tool):
            ToolSettingsPopover(store: store, tool: tool)
        case .colorPalette(let slot):
            ColorPalettePopover(store: store, slotIndex: slot)
        case .sizeSlider(let slot):
            SizeSliderPopover(store: store, slotIndex: slot)
        case .none, .pageSettings, .pageInfo:
            EmptyView()
        }
    }

    private var lassoActionPill: some View {
        HStack(spacing: 4) {
            Text("\(store.lassoSelectedCount) selected")
                .font(NotatorTokens.Typography.metadata)
                .foregroundStyle(NotatorTokens.inkSecondary)
                .padding(.horizontal, 10)

            Rectangle()
                .fill(NotatorTokens.borderSubtle)
                .frame(width: 1, height: 18)

            Button(role: .destructive) {
                store.deleteLassoSelection()
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(NotatorTokens.semanticDestructive)
                    .frame(width: 36, height: 36)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Delete Selected Strokes")

            Button {
                store.bridge.lassoClear()
                store.lassoSelectedCount = 0
                store.lassoSelectionScreenRect = nil
                store.canvasRevision &+= 1
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(NotatorTokens.inkSecondary)
                    .frame(width: 36, height: 36)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Clear Selection")
        }
        .padding(.horizontal, 6)
        .frame(height: 40)
        .solidPopoverSurface(cornerRadius: 20)
    }

    private func popoverTransition(edge: Edge) -> AnyTransition {
        if reduceMotion {
            return .opacity
        }
        let anchor: UnitPoint = switch edge {
        case .top: .top
        case .bottom: .bottom
        case .leading: .leading
        case .trailing: .trailing
        }
        return .scale(scale: 0.94, anchor: anchor).combined(with: .opacity)
    }

    private func triggerPDFExport() {
        if let url = store.exportNotebookPDF() {
            shareSheetURL = IdentifiableURL(url: url)
        }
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
