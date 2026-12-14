import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Isolated canvas host so mid-stroke chrome opacity/popover changes never trigger
/// `InkCanvasRepresentable.updateUIView`.
private struct IsolatedInkCanvasHost: View {
    let store: NotatorStore
    let writingStripReservedBottomHeight: CGFloat
    @State private var hostToken = UUID()

    var body: some View {
        if let page = store.activePage {
            ZStack {
                InkCanvasRepresentable(
                    store: store,
                    page: page,
                    toolSettings: store.toolSettings,
                    dockEdge: store.dockEdge,
                    writingStripReservedBottomHeight: writingStripReservedBottomHeight,
                    canvasRevision: store.canvasRevision
                )
                .id(store.canvasInputLoopIdentity)
                .ignoresSafeArea()
            }
            .ignoresSafeArea()
            .onAppear {
                store.registerCanvasHost(hostToken)
            }
            .onDisappear {
                store.unregisterCanvasHost(hostToken)
            }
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
    @State private var isZoomPillVisible: Bool = false
    @State private var zoomPillFadeTask: Task<Void, Never>? = nil
    @State private var isLassoRecolorExpanded: Bool = false
    @State private var isPDFAppendImporterPresented: Bool = false

    private var currentSurface: NotatorTokens.PaperSurface {
        store.activePage?.paperSurface ?? .warmAlabaster
    }

    private func writingStripReservedHeight(for containerSize: CGSize) -> CGFloat {
        WritingStripState.reservedBottomHeight(
            for: containerSize,
            isVisible: store.isWritingStripVisible && store.activePage != nil
        )
    }

    private func bottomFloatingPillOffset(for containerSize: CGSize) -> CGFloat {
        let inset = NotatorTokens.Layout.chromeInset
        let stripOffset = writingStripReservedHeight(for: containerSize)
        if store.dockEdge == .bottom {
            return inset + NotatorTokens.Layout.penDockHeight + 12 + stripOffset
        }
        return inset + 8 + stripOffset
    }

    private var chromeOpacity: Double {
        if store.focusMode { return 0.0 }
        if store.isChromeAutoFaded { return 0.22 }
        return 1.0
    }

    var body: some View {
        GeometryReader { geo in
            let stripReserved = writingStripReservedHeight(for: geo.size)
            let bottomPillOffset = bottomFloatingPillOffset(for: geo.size)
            ZStack {
                // 1. Edge-to-edge 120Hz Metal paper canvas (isolated from chrome state)
                IsolatedInkCanvasHost(
                    store: store,
                    writingStripReservedBottomHeight: stripReserved
                )

                // 2. Lasso Selection floating action pill (46pt height, 44x44pt buttons + inline recolor strip)
                if store.lassoSelectedCount > 0, let selRect = store.lassoSelectionScreenRect {
                    let halfW: CGFloat = isLassoRecolorExpanded
                        ? min(192, max(geo.size.width * 0.5 - 12, 110))
                        : min(150, max(geo.size.width * 0.5 - 12, 110))
                    let minY: CGFloat = isLassoRecolorExpanded ? 116 : 86
                    let maxY: CGFloat = max(minY, geo.size.height - bottomPillOffset - 40)
                    let desiredY = selRect.minY - (isLassoRecolorExpanded ? 14 : 38)
                    lassoActionPill(containerWidth: geo.size.width)
                        .position(
                            x: min(max(selRect.midX, halfW), max(geo.size.width - halfW, halfW)),
                            y: min(max(desiredY, minY), maxY)
                        )
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .scale(scale: 0.94).combined(with: .opacity)
                        )
                        .animation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion), value: store.lassoSelectedCount)
                        .animation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion), value: isLassoRecolorExpanded)
                }

                // 2b. Quiet Floating Lasso "Paste" capsule when clipboard has strokes
                if store.toolSettings.activeTool == .lasso,
                   store.lassoSelectedCount == 0,
                   store.lassoHasClipboard,
                   store.pullToAddProgress <= 0.08 {
                    VStack {
                        Spacer()
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.45)
                            store.pasteLassoAtViewportCenter()
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "clipboard")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(NotatorTokens.accentPrimary)
                                Text("Paste")
                                    .font(NotatorTokens.Typography.menuRow)
                                    .foregroundStyle(NotatorTokens.inkPrimary)
                            }
                            .padding(.horizontal, 16)
                            .frame(minWidth: NotatorTokens.Layout.minTouchTarget, minHeight: NotatorTokens.Layout.minTouchTarget)
                            .solidPopoverSurface(cornerRadius: 22)
                            .contentShape(Capsule())
                        }
                        .buttonStyle(NotatorPressButtonStyle())
                        .padding(.bottom, bottomPillOffset)
                        .accessibilityLabel("Paste Copied Strokes")
                    }
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.94).combined(with: .opacity))
                    .animation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion), value: store.lassoHasClipboard)
                }

                // 2c. Pull-to-Add Page quiet indicator above the pen dock
                if store.pullToAddProgress > 0.08 {
                    let clamped = min(max((store.pullToAddProgress - 0.08) / 0.92, 0), 1)
                    let armed = store.isPullToAddArmed
                    VStack {
                        Spacer()
                        HStack(spacing: 8) {
                            Image(systemName: armed ? "plus.circle.fill" : "arrow.up.doc")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(armed ? NotatorTokens.accentPrimary : NotatorTokens.inkSecondary)
                            Text(armed ? "Release to add page" : "Pull to add page")
                                .font(NotatorTokens.Typography.menuRow)
                                .foregroundStyle(armed ? NotatorTokens.accentText : NotatorTokens.inkSecondary)
                        }
                        .padding(.horizontal, 16)
                        .frame(height: 40)
                        .floatingPillSurface(cornerRadius: 20)
                        .overlay {
                            if armed {
                                Capsule()
                                    .strokeBorder(NotatorTokens.accentPrimary, lineWidth: 1.5)
                            }
                        }
                        .opacity(Double(min(max(clamped * 1.15, 0.15), 1.0)))
                        .scaleEffect(reduceMotion ? 1.0 : (0.94 + 0.06 * clamped))
                        .padding(.bottom, bottomPillOffset)
                    }
                    .allowsHitTesting(false)
                    .animation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion), value: armed)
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
                .accessibilityHidden(store.focusMode || store.isChromeAutoFaded)
                .animation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion), value: store.isChromeAutoFaded)
                .animation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion), value: store.focusMode)

                // 4. Single Persistent Draggable Edge-Snapping Floating Pen Dock (58pt)
                ZStack(alignment: store.dockEdge.alignment) {
                    Color.clear.allowsHitTesting(false)
                    FloatingPenDock(store: store, containerSize: geo.size)
                        .padding(dockEdgePadding(for: geo.size))
                }
                .opacity(chromeOpacity)
                .allowsHitTesting(!store.focusMode && !store.isChromeAutoFaded)
                .accessibilityHidden(store.focusMode || store.isChromeAutoFaded)
                .animation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion), value: store.isChromeAutoFaded)
                .animation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion), value: store.focusMode)
                .animation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion), value: store.isWritingStripVisible)

                // 4b. Optional Magnified Handwriting Strip (anchored bottom; keeps full page visible above)
                if store.isWritingStripVisible, store.activePage != nil {
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        WritingStripPanelView(store: store, containerSize: geo.size)
                    }
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .move(edge: .bottom).combined(with: .opacity)
                    )
                }

                if store.focusMode {
                    VStack {
                        HStack {
                            Spacer()
                            Button {
                                withAnimation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion)) {
                                    store.exitFocusMode()
                                }
                            } label: {
                                Label("Exit Focus Mode", systemImage: "eye")
                                    .font(NotatorTokens.Typography.menuRow)
                                    .foregroundStyle(NotatorTokens.inkPrimary)
                                    .padding(.horizontal, 16)
                                    .frame(minHeight: 48)
                                    .floatingPillSurface(cornerRadius: 24)
                            }
                            .buttonStyle(NotatorPressButtonStyle())
                            .padding(.top, NotatorTokens.Layout.chromeInset)
                            .padding(.trailing, NotatorTokens.Layout.chromeInset)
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

                // 7a. Opt-In Physical Pencil Latency Recording Pill (non-blocking)
                if store.isPencilLatencyRecording || store.isPencilLatencyFinalizing {
                    VStack {
                        HStack(spacing: 10) {
                            if store.isPencilLatencyFinalizing {
                                ProgressView()
                                    .tint(NotatorTokens.accentPrimary)
                                Text("Finalizing latency…")
                                    .font(NotatorTokens.Typography.numericReadout)
                                    .foregroundStyle(NotatorTokens.inkPrimary)
                            } else {
                                Circle()
                                    .fill(NotatorTokens.accentPrimary)
                                    .frame(width: 8, height: 8)
                                Text(
                                    CanvasInputLoopMode.isPhysicalHardware
                                        ? "Pencil Latency · \(store.inputLoopMode.shortName)"
                                        : "Pencil Latency · Sim (N/A)"
                                )
                                .font(NotatorTokens.Typography.numericReadout)
                                .foregroundStyle(NotatorTokens.inkPrimary)

                                Button {
                                    store.stopPencilLatencyRecording()
                                } label: {
                                    Text("Finish")
                                        .font(NotatorTokens.Typography.sectionLabel)
                                        .foregroundStyle(Color.white)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(Capsule().fill(NotatorTokens.accentPrimary))
                                }
                                .buttonStyle(NotatorPressButtonStyle())

                                Button {
                                    store.cancelPencilLatencyRecording()
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(NotatorTokens.inkSecondary)
                                        .frame(width: 28, height: 28)
                                        .background(Circle().fill(NotatorTokens.surfaceControl))
                                }
                                .buttonStyle(NotatorPressButtonStyle())
                                .accessibilityLabel("Cancel Pencil Latency Recording")
                            }
                        }
                        .padding(.horizontal, 14)
                        .frame(height: 44)
                        .solidPopoverSurface(cornerRadius: 22)
                        .padding(.top, NotatorTokens.Layout.chromeInset + NotatorTokens.Layout.topPillHeight + 10)
                        Spacer()
                    }
                    .transition(.opacity)
                }

                // 7b. Non-blocking PDF Import Progress Pill
                if store.isImportingPDF {
                    VStack {
                        HStack(spacing: 10) {
                            ProgressView()
                                .tint(NotatorTokens.accentPrimary)
                            Text("Importing PDF…")
                                .font(NotatorTokens.Typography.menuRow)
                                .foregroundStyle(NotatorTokens.inkPrimary)
                        }
                        .padding(.horizontal, 16)
                        .frame(height: 44)
                        .solidPopoverSurface(cornerRadius: 22)
                        .padding(.top, NotatorTokens.Layout.chromeInset + NotatorTokens.Layout.topPillHeight + 10)
                        Spacer()
                    }
                    .transition(.opacity)
                    .allowsHitTesting(false)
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

                // 9. Quiet Floating Zoom Pill (shows when off 100% Fit Page, auto-fades after 2.2s)
                if isZoomPillVisible && !store.focusMode && abs(store.currentRelativeZoom - 1.0) > 0.03 {
                    VStack {
                        HStack {
                            Spacer()
                            Button {
                                store.resetZoom(animated: true)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(NotatorTokens.accentPrimary)
                                    Text("\(Int(round(store.currentRelativeZoom * 100)))%")
                                        .font(NotatorTokens.Typography.numericReadout)
                                        .foregroundStyle(NotatorTokens.inkPrimary)
                                }
                                .padding(.horizontal, 12)
                                .frame(height: 36)
                                .floatingPillSurface(cornerRadius: 18)
                            }
                            .buttonStyle(NotatorPressButtonStyle())
                            .padding(.top, NotatorTokens.Layout.chromeInset + NotatorTokens.Layout.topPillHeight + 10)
                            .padding(.trailing, NotatorTokens.Layout.chromeInset)
                            .accessibilityLabel("Zoom \(Int(round(store.currentRelativeZoom * 100))) percent, tap to fit page")
                        }
                        Spacer()
                    }
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.92).combined(with: .opacity))
                    .animation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion), value: isZoomPillVisible)
                }
            }
            .coordinateSpace(name: "NotatorChrome")
            .animation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion), value: store.isWritingStripVisible)
            .onChange(of: store.currentRelativeZoom) { _, newZoom in
                updateZoomPillVisibility(relativeZoom: newZoom, interacting: store.isZoomInteracting)
            }
            .onChange(of: store.isZoomInteracting) { _, interacting in
                updateZoomPillVisibility(relativeZoom: store.currentRelativeZoom, interacting: interacting)
            }
            .onChange(of: store.lassoSelectedCount) { _, count in
                if count == 0 && isLassoRecolorExpanded {
                    isLassoRecolorExpanded = false
                }
            }
            .onDisappear {
                zoomPillFadeTask?.cancel()
            }
            .overlayPreferenceValue(PopoverAnchorPreferenceKey.self) { anchors in
                AnchoredPopoverOverlay(
                    store: store,
                    anchors: anchors,
                    containerSize: geo.size,
                    onExportPDF: { triggerPDFExport() },
                    onImportPDFPages: { isPDFAppendImporterPresented = true }
                )
            }
        }
        .fileImporter(
            isPresented: $isPDFAppendImporterPresented,
            allowedContentTypes: [.pdf],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                store.appendPDFPagesToActiveNotebook(from: url)
            }
        }
        .alert(
            "PDF Import Failed",
            isPresented: Binding(
                get: { store.pdfImportError != nil },
                set: { if !$0 { store.pdfImportError = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                store.pdfImportError = nil
            }
        } message: {
            if let error = store.pdfImportError {
                Text(error)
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
        .sheet(item: $store.latestPencilLatencyReport) { report in
            PencilLatencyResultsSheet(
                report: report,
                currentInputMode: store.inputLoopMode,
                onToggleInputMode: { nextMode in
                    guard store.latestPencilLatencyReport?.id == report.id else { return }
                    store.latestPencilLatencyReport = nil
                    store.switchInputLoopModeAndStartPencilLatencyRecording(to: nextMode)
                },
                onRecordAgain: {
                    guard store.latestPencilLatencyReport?.id == report.id else { return }
                    store.latestPencilLatencyReport = nil
                    store.startPencilLatencyRecording()
                },
                onDismiss: {
                    guard store.latestPencilLatencyReport?.id == report.id else { return }
                    store.latestPencilLatencyReport = nil
                }
            )
            .presentationDetents([.large])
        }
    }

    private func dockEdgePadding(for containerSize: CGSize) -> EdgeInsets {
        let inset = NotatorTokens.Layout.chromeInset
        let stripReserved = writingStripReservedHeight(for: containerSize)
        switch store.dockEdge {
        case .bottom:
            return EdgeInsets(
                top: 0,
                leading: inset,
                bottom: inset + stripReserved,
                trailing: inset
            )
        case .top:
            return EdgeInsets(
                top: NotatorTokens.Layout.topPillHeight + inset * 2,
                leading: inset,
                bottom: 0,
                trailing: inset
            )
        case .left:
            return EdgeInsets(top: inset, leading: inset, bottom: inset + stripReserved, trailing: 0)
        case .right:
            return EdgeInsets(top: inset, leading: 0, bottom: inset + stripReserved, trailing: inset)
        }
    }

    private func lassoActionPill(containerWidth: CGFloat) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 2) {
                Text("\(store.lassoSelectedCount)")
                    .font(NotatorTokens.Typography.numericReadout)
                    .foregroundStyle(NotatorTokens.inkSecondary)
                    .padding(.leading, 10)
                    .padding(.trailing, 6)
                    .accessibilityLabel("\(store.lassoSelectedCount) strokes selected")

                Rectangle()
                    .fill(NotatorTokens.borderSubtle)
                    .frame(width: 1, height: 20)

                // Recolor (toggles inline 8-swatch strip)
                Button {
                    withAnimation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion)) {
                        isLassoRecolorExpanded.toggle()
                    }
                } label: {
                    ZStack {
                        if isLassoRecolorExpanded {
                            Circle()
                                .fill(NotatorTokens.accentSubtle)
                                .frame(width: 36, height: 36)
                        }
                        Image(systemName: "paintpalette")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(isLassoRecolorExpanded ? NotatorTokens.accentPrimary : NotatorTokens.inkPrimary)
                    }
                    .frame(width: NotatorTokens.Layout.minTouchTarget, height: NotatorTokens.Layout.minTouchTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(NotatorPressButtonStyle())
                .accessibilityLabel("Recolor Selected Strokes")
                .accessibilityAddTraits(isLassoRecolorExpanded ? .isSelected : [])

                // Copy
                Button {
                    isLassoRecolorExpanded = false
                    UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.45)
                    store.copyLassoSelection()
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(NotatorTokens.inkPrimary)
                        .frame(width: NotatorTokens.Layout.minTouchTarget, height: NotatorTokens.Layout.minTouchTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(NotatorPressButtonStyle())
                .accessibilityLabel("Copy Selected Strokes")

                // Duplicate
                Button {
                    isLassoRecolorExpanded = false
                    UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.45)
                    store.duplicateLassoSelection()
                } label: {
                    Image(systemName: "plus.square.on.square")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(NotatorTokens.inkPrimary)
                        .frame(width: NotatorTokens.Layout.minTouchTarget, height: NotatorTokens.Layout.minTouchTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(NotatorPressButtonStyle())
                .accessibilityLabel("Duplicate Selected Strokes")

                // Delete
                Button(role: .destructive) {
                    isLassoRecolorExpanded = false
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

                // Clear
                Button {
                    isLassoRecolorExpanded = false
                    store.clearLassoSelection()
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

            if isLassoRecolorExpanded {
                lassoRecolorStrip(isCompact: containerWidth < 390)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .scale(scale: 0.94, anchor: .top).combined(with: .opacity)
                    )
            }
        }
    }

    @ViewBuilder
    private func lassoRecolorStrip(isCompact: Bool) -> some View {
        let swatches = Array(NotatorTokens.inkSwatches.enumerated())
        if isCompact {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(NotatorTokens.Layout.minTouchTarget), spacing: 0), count: 4), spacing: 0) {
                ForEach(swatches, id: \.element.id) { idx, swatch in
                    lassoSwatchButton(swatch: swatch, index: idx)
                }
            }
            .padding(6)
            .solidPopoverSurface(cornerRadius: 20)
        } else {
            HStack(spacing: 0) {
                ForEach(swatches, id: \.element.id) { idx, swatch in
                    lassoSwatchButton(swatch: swatch, index: idx)
                }
            }
            .padding(.horizontal, 6)
            .frame(height: 46)
            .solidPopoverSurface(cornerRadius: 23)
        }
    }

    private func lassoSwatchButton(swatch: NotatorTokens.InkSwatch, index: Int) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.45)
            store.recolorLassoSelection(swatchIndex: index)
            withAnimation(NotatorTokens.Motion.popoverOut(reduceMotion: reduceMotion)) {
                isLassoRecolorExpanded = false
            }
        } label: {
            Circle()
                .fill(swatch.color(for: currentSurface))
                .frame(width: 24, height: 24)
                .overlay(Circle().strokeBorder(NotatorTokens.borderHairline, lineWidth: 1))
                .frame(width: NotatorTokens.Layout.minTouchTarget, height: NotatorTokens.Layout.minTouchTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(NotatorPressButtonStyle())
        .accessibilityLabel("Recolor \(swatch.name)")
    }

    private func updateZoomPillVisibility(relativeZoom: CGFloat, interacting: Bool) {
        zoomPillFadeTask?.cancel()
        zoomPillFadeTask = nil
        guard abs(relativeZoom - 1.0) > 0.03 else {
            if isZoomPillVisible {
                withAnimation(NotatorTokens.Motion.popoverOut(reduceMotion: reduceMotion)) {
                    isZoomPillVisible = false
                }
            }
            return
        }
        if !isZoomPillVisible {
            withAnimation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion)) {
                isZoomPillVisible = true
            }
        }
        if !interacting {
            zoomPillFadeTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(2200))
                guard !Task.isCancelled else { return }
                withAnimation(NotatorTokens.Motion.popoverOut(reduceMotion: reduceMotion)) {
                    isZoomPillVisible = false
                }
            }
        }
    }

    private func triggerPDFExport() {
        if let url = store.exportNotebookPDF() {
            shareSheetURL = IdentifiableURL(url: url)
        }
    }
}

// MARK: - Single Persistent Origin-Anchored Morphing Popover Overlay

/// Caps a popover's maximum height while hugging its natural content height when shorter.
private struct CappedHeightLayout: Layout {
    let maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let cappedH = min(proposal.height ?? maxHeight, maxHeight)
        let childSize = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: cappedH))
        return CGSize(width: childSize.width, height: min(childSize.height, maxHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        child.place(
            at: CGPoint(x: bounds.minX, y: bounds.minY),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}

private struct AnchoredPopoverOverlay: View {
    @Bindable var store: NotatorStore
    let anchors: [PopoverAnchorID: Anchor<CGRect>]
    let containerSize: CGSize
    var onExportPDF: () -> Void
    var onImportPDFPages: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isCompactWidth: Bool { containerSize.width < 520 }

    private func cardWidth(for containerWidth: CGFloat) -> CGFloat {
        let raw: CGFloat = switch store.activePopover {
        case .none: 320
        case .toolSettings: 332
        case .colorPalette: 320
        case .sizeSlider: 324
        case .pageSettings: 360
        case .overflowMenu: 344
        case .pageInfo: 300
        }
        return min(raw, max(containerWidth - NotatorTokens.Layout.chromeInset * 2, 240))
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

    private var estimatedSideDockHeight: CGFloat {
        switch store.activePopover {
        case .toolSettings(.pen): 410
        case .toolSettings(.eraser): 240
        case .toolSettings: 210
        case .colorPalette: 260
        case .sizeSlider: 210
        case .pageSettings: 480
        case .overflowMenu: 640
        case .pageInfo: 280
        case .none: 260
        }
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if store.activePopover != .none, let id = anchorID {
                    let size = geo.size
                    let triggerRect: CGRect = if let anchor = anchors[id] {
                        geo[anchor]
                    } else {
                        fallbackTriggerRect(in: size)
                    }
                    let placement = computePlacement(triggerRect: triggerRect, containerSize: size)

                    CappedHeightLayout(maxHeight: placement.maxHeight) {
                        popoverCardContent
                            .frame(width: placement.width)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: NotatorTokens.Layout.popoverRadius, style: .continuous))
                    .solidPopoverSurface(cornerRadius: NotatorTokens.Layout.popoverRadius)
                    .transition(cardTransition(origin: placement.origin, nudge: placement.nudge))
                    .padding(placement.edgeInsets)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: placement.alignment)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(NotatorTokens.Motion.popoverIn(reduceMotion: reduceMotion), value: store.activePopover)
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
                PageSettingsPopover(store: store, onImportPDFPages: onImportPDFPages)
                    .id("pageSettings")
                    .transition(.opacity)
            case .overflowMenu:
                OverflowMenuPopover(
                    store: store,
                    isCompactWidth: isCompactWidth,
                    onExportPDF: onExportPDF,
                    onImportPDFPages: onImportPDFPages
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
        let width: CGFloat
        let maxHeight: CGFloat
        let alignment: Alignment
        let edgeInsets: EdgeInsets
        let origin: UnitPoint
        let nudge: CGSize
    }

    /// Single-pass exact edge pinning without any height-measurement feedback loop.
    private func computePlacement(triggerRect: CGRect, containerSize: CGSize) -> CardPlacement {
        let margin: CGFloat = NotatorTokens.Layout.chromeInset
        let gap: CGFloat = 10
        let sideGap: CGFloat = 12
        let containerW = max(containerSize.width, 320)
        let containerH = max(containerSize.height, 320)
        let w = cardWidth(for: containerW)
        let maxLeadingX = max(margin, containerW - w - margin)

        if isTopPopover {
            // Pin top edge 10pt below the top pill, right-aligned to trigger pill and clamped horizontally.
            let desiredLeadingX = triggerRect.maxX - w
            let leadingX = min(max(desiredLeadingX, margin), maxLeadingX)
            let topY = max(margin, triggerRect.maxY + gap)
            let maxH = max(180, containerH - (topY + margin))
            let originX = min(max((triggerRect.midX - leadingX) / w, 0.12), 0.92)
            return CardPlacement(
                width: w,
                maxHeight: maxH,
                alignment: .topLeading,
                edgeInsets: EdgeInsets(top: topY, leading: leadingX, bottom: 0, trailing: 0),
                origin: UnitPoint(x: originX, y: 0.0),
                nudge: CGSize(width: 0, height: -6)
            )
        }

        // Dock items are 44pt centered inside the 58pt FloatingPenDock capsule (+7pt capsule overhang).
        let dockHalfExtra = (NotatorTokens.Layout.penDockHeight - NotatorTokens.Layout.minTouchTarget) * 0.5

        switch store.dockEdge {
        case .bottom:
            let desiredLeadingX = triggerRect.midX - w * 0.5
            let leadingX = min(max(desiredLeadingX, margin), maxLeadingX)
            let dockTopY = triggerRect.minY - dockHalfExtra
            let bottomPad = max(margin, containerH - dockTopY + gap)
            let maxH = max(180, containerH - bottomPad - margin)
            let originX = min(max((triggerRect.midX - leadingX) / w, 0.08), 0.92)
            return CardPlacement(
                width: w,
                maxHeight: maxH,
                alignment: .bottomLeading,
                edgeInsets: EdgeInsets(top: 0, leading: leadingX, bottom: bottomPad, trailing: 0),
                origin: UnitPoint(x: originX, y: 1.0),
                nudge: CGSize(width: 0, height: 6)
            )

        case .top:
            let desiredLeadingX = triggerRect.midX - w * 0.5
            let leadingX = min(max(desiredLeadingX, margin), maxLeadingX)
            let dockBottomY = triggerRect.maxY + dockHalfExtra
            let topY = max(margin, dockBottomY + gap)
            let maxH = max(180, containerH - topY - margin)
            let originX = min(max((triggerRect.midX - leadingX) / w, 0.08), 0.92)
            return CardPlacement(
                width: w,
                maxHeight: maxH,
                alignment: .topLeading,
                edgeInsets: EdgeInsets(top: topY, leading: leadingX, bottom: 0, trailing: 0),
                origin: UnitPoint(x: originX, y: 0.0),
                nudge: CGSize(width: 0, height: -6)
            )

        case .left:
            let dockRightX = triggerRect.maxX + dockHalfExtra
            let leadingX = min(max(dockRightX + sideGap, margin), maxLeadingX)
            let estH = estimatedSideDockHeight
            let topMinY = NotatorTokens.Layout.topPillHeight + margin * 2
            let maxTopY = max(topMinY, containerH - margin - estH)
            let topY = min(max(triggerRect.midY - estH * 0.5, topMinY), maxTopY)
            let maxH = max(180, containerH - topY - margin)
            let originY = min(max((triggerRect.midY - topY) / max(estH, 1), 0.12), 0.88)
            return CardPlacement(
                width: w,
                maxHeight: maxH,
                alignment: .topLeading,
                edgeInsets: EdgeInsets(top: topY, leading: leadingX, bottom: 0, trailing: 0),
                origin: UnitPoint(x: 0.0, y: originY),
                nudge: CGSize(width: -6, height: 0)
            )

        case .right:
            let dockLeftX = triggerRect.minX - dockHalfExtra
            let maxTrailingPad = max(margin, containerW - w - margin)
            let trailingPad = min(max(margin, containerW - dockLeftX + sideGap), maxTrailingPad)
            let estH = estimatedSideDockHeight
            let topMinY = NotatorTokens.Layout.topPillHeight + margin * 2
            let maxTopY = max(topMinY, containerH - margin - estH)
            let topY = min(max(triggerRect.midY - estH * 0.5, topMinY), maxTopY)
            let maxH = max(180, containerH - topY - margin)
            let originY = min(max((triggerRect.midY - topY) / max(estH, 1), 0.12), 0.88)
            return CardPlacement(
                width: w,
                maxHeight: maxH,
                alignment: .topTrailing,
                edgeInsets: EdgeInsets(top: topY, leading: 0, bottom: 0, trailing: trailingPad),
                origin: UnitPoint(x: 1.0, y: originY),
                nudge: CGSize(width: 6, height: 0)
            )
        }
    }

    private func fallbackTriggerRect(in size: CGSize) -> CGRect {
        let inset = NotatorTokens.Layout.chromeInset
        let target = NotatorTokens.Layout.minTouchTarget
        let dockHalfExtra = (NotatorTokens.Layout.penDockHeight - target) * 0.5
        if isTopPopover {
            return CGRect(
                x: size.width - inset - target,
                y: inset,
                width: target,
                height: NotatorTokens.Layout.topPillHeight
            )
        }
        switch store.dockEdge {
        case .bottom:
            return CGRect(
                x: size.width * 0.5 - target * 0.5,
                y: size.height - inset - NotatorTokens.Layout.penDockHeight + dockHalfExtra,
                width: target,
                height: target
            )
        case .top:
            return CGRect(
                x: size.width * 0.5 - target * 0.5,
                y: NotatorTokens.Layout.topPillHeight + inset * 2 + dockHalfExtra,
                width: target,
                height: target
            )
        case .left:
            return CGRect(
                x: inset + dockHalfExtra,
                y: size.height * 0.5 - target * 0.5,
                width: target,
                height: target
            )
        case .right:
            return CGRect(
                x: size.width - inset - NotatorTokens.Layout.penDockHeight + dockHalfExtra,
                y: size.height * 0.5 - target * 0.5,
                width: target,
                height: target
            )
        }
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
