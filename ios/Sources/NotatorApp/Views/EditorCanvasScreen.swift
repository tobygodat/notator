import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Isolated canvas host so mid-stroke chrome opacity/popover changes never trigger
/// `InkCanvasRepresentable.updateUIView`.
private struct IsolatedInkCanvasHost: View {
    let store: NotatorStore
    let dockEdge: DockEdge
    let writingStripReservedBottomHeight: CGFloat
    @State private var hostToken = UUID()

    var body: some View {
        if let page = store.activePage {
            ZStack {
                InkCanvasRepresentable(
                    store: store,
                    page: page,
                    toolSettings: store.toolSettings,
                    dockEdge: dockEdge,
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
/// trigger-anchored popovers, zero-swallow Apple Pencil pass-through,
/// Lasso quick actions, Apple Pencil Pro Squeeze palette, live 120Hz benchmark overlay,
/// and native PDF share sheet.
struct EditorCanvasScreen: View {
    @Bindable var store: NotatorStore
    let reservesSidebarToggle: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shareSheetURL: IdentifiableURL? = nil
    @State private var isLassoRecolorExpanded: Bool = false
    @State private var isPDFAppendImporterPresented: Bool = false

    private var currentSurface: NotatorTokens.PaperSurface {
        store.activePage?.paperSurface ?? .warmAlabaster
    }

    private var chromeOpacity: Double {
        if store.agentShare?.selecting == true { return 0 }
        if store.focusMode { return 0.0 }
        if store.isChromeAutoFaded { return 0.22 }
        return 1.0
    }

    var body: some View {
        GeometryReader { geo in
            let dock = FloatingPenDock(store: store, containerSize: geo.size)
            let bottomPillOffset = NotatorTokens.Layout.chromeInset + dock.stripReserved
                + (dock.edge == .bottom ? NotatorTokens.Layout.penDockHeight + 12 : 8)
            ZStack {
                // 1. Edge-to-edge 120Hz Metal paper canvas (isolated from chrome state)
                let split = ScratchPaperLayout(size: geo.size, dock: dock.edge)
                IsolatedInkCanvasHost(
                    store: store,
                    dockEdge: dock.edge,
                    writingStripReservedBottomHeight: dock.stripReserved
                )
                .padding(.trailing, store.scratchPaper == nil ? 0 : split.trailing)
                .padding(.bottom, store.scratchPaper == nil ? 0 : split.bottom)

                if let paper = store.scratchPaper {
                    ScratchPaperPanel(store: store, paper: paper, layout: split)
                        .transition(.opacity)
                }

                // 2. Lasso Selection floating action pill (46pt height, 44x44pt buttons + inline recolor strip)
                FloatingPresence(
                    animation: store.lassoSelectedCount > 0
                        ? NotatorTokens.Motion.micro(reduceMotion: reduceMotion)
                        : NotatorTokens.Motion.popoverOut(reduceMotion: reduceMotion),
                    value: store.lassoSelectedCount
                ) {
                    if store.lassoSelectedCount > 0, let selRect = store.lassoSelectionScreenRect {
                        let halfW: CGFloat = isLassoRecolorExpanded
                            ? min(192, max(geo.size.width * 0.5 - 12, 110))
                            : min(150, max(geo.size.width * 0.5 - 12, 110))
                        let minY: CGFloat = isLassoRecolorExpanded ? 116 : 86
                        let maxY: CGFloat = max(minY, geo.size.height - bottomPillOffset - 40)
                        let desiredY = selRect.minY - (isLassoRecolorExpanded ? 14 : 38)
                        let pillCenter = CGPoint(
                            x: min(max(selRect.midX, halfW), max(geo.size.width - halfW, halfW)),
                            y: min(max(desiredY, minY), maxY)
                        )
                        lassoActionPill(containerWidth: geo.size.width)
                            .position(pillCenter)
                            .transition(.floating(scale: 0.94, from: pillCenter, in: geo.size, reduceMotion: reduceMotion))
                    }
                }
                .animation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion), value: isLassoRecolorExpanded)

                // 2b. Lasso paste and pull-to-add pills
                LassoPastePill(store: store, bottomOffset: bottomPillOffset)
                PullToAddPill(store: store, bottomOffset: bottomPillOffset)

                // 3. Floating Top Pill Row (48pt)
                VStack(spacing: 0) {
                    FloatingTopBar(
                        store: store,
                        availableWidth: geo.size.width,
                        reservesSidebarToggle: reservesSidebarToggle
                    )
                    Spacer()
                }
                .opacity(chromeOpacity)
                .allowsHitTesting(!store.focusMode && !store.isChromeAutoFaded)
                .accessibilityHidden(store.focusMode || store.isChromeAutoFaded)
                .animation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion), value: store.isChromeAutoFaded)
                .animation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion), value: store.focusMode)

                // 4. Single Persistent Draggable Edge-Snapping Floating Pen Dock (58pt)
                MovablePenDock(store: store, dock: dock)
                    .onChange(of: dock.placement.frame, initial: true) { _, frame in
                        store.penDockFrame = frame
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

                // 5. Focus Mode subtle restore pill in top-right corner when fully hidden
                FloatingPresence(
                    animation: NotatorTokens.Motion.standard(reduceMotion: reduceMotion),
                    value: store.focusMode
                ) {
                    if store.focusMode {
                        VStack {
                            HStack {
                                Spacer()
                                if let share = store.agentShare {
                                    Button {
                                        share.stop()
                                    } label: {
                                        Image(systemName: "stop.circle")
                                            .foregroundStyle(NotatorTokens.accentText)
                                            .frame(width: 48, height: 48)
                                            .floatingPillSurface(cornerRadius: 24)
                                            .contentShape(Circle())
                                    }
                                    .buttonStyle(NotatorPressButtonStyle())
                                    .accessibilityLabel("Stop Sharing")
                                    .padding(.top, NotatorTokens.Layout.chromeInset)
                                }
                                Button {
                                    withAnimation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion)) {
                                        store.restoreWritingControls()
                                    }
                                } label: {
                                    Image(systemName: "eye")
                                        .font(.system(size: 16, weight: .medium))
                                        .foregroundStyle(NotatorTokens.inkSecondary)
                                        .frame(width: 48, height: 48)
                                        .floatingPillSurface(cornerRadius: 24)
                                        .contentShape(Circle())
                                }
                                .buttonStyle(NotatorPressButtonStyle())
                                .opacity(store.isChromeAutoFaded ? 0 : 0.75)
                                .allowsHitTesting(!store.isChromeAutoFaded)
                                .animation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion), value: store.isChromeAutoFaded)
                                .padding(.top, NotatorTokens.Layout.chromeInset)
                                .padding(.trailing, NotatorTokens.Layout.chromeInset)
                                .accessibilityLabel("Exit Focus Mode")
                            }
                            Spacer()
                        }
                        .transition(.opacity.combined(with: .releasesTouches))
                    }
                }

                SqueezePlacement(anchor: store.squeezePaletteAnchor) {
                    if store.isSqueezePaletteVisible {
                        PencilSqueezePalette(store: store)
                            .transition(reduceMotion ? .opacity : .scale(scale: 0.97).combined(with: .opacity))
                    }
                }
                .animation(NotatorTokens.Motion.squeezePalette(reduceMotion: reduceMotion), value: store.isSqueezePaletteVisible)

                // 7a. Opt-In Physical Pencil Latency Recording Pill (non-blocking)
                FloatingPresence(
                    animation: NotatorTokens.Motion.micro(reduceMotion: reduceMotion),
                    value: store.isPencilLatencyRecording || store.isPencilLatencyFinalizing
                ) {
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
                                            .frame(minWidth: NotatorTokens.Layout.minTouchTarget,
                                                   minHeight: NotatorTokens.Layout.minTouchTarget)
                                            .contentShape(Rectangle())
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
                                            .frame(minWidth: NotatorTokens.Layout.minTouchTarget,
                                                   minHeight: NotatorTokens.Layout.minTouchTarget)
                                            .contentShape(Rectangle())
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
                        .transition(.opacity.combined(with: .releasesTouches))
                    }
                }

                // 7b. Non-blocking PDF Import Progress Pill
                FloatingPresence(
                    animation: NotatorTokens.Motion.micro(reduceMotion: reduceMotion),
                    value: store.isImportingPDF
                ) {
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
                }

                // 8. Whisper Toast for 2-finger Undo / 3-finger Redo when chrome is hidden
                FloatingPresence(animation: .easeOut(duration: 0.15), value: store.whisperToastText) {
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
                    }
                }

                // 9. Zoom readout
                FloatingZoomPill(store: store)
            }
            .coordinateSpace(name: "NotatorChrome")
            .animation(.easeOut(duration: 0.15), value: store.scratchPaper != nil)
            .animation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion), value: store.isWritingStripVisible)
            .task(id: store.isChromeAutoFaded) {
                await store.restoreChromeAfterWriting()
            }
            .onChange(of: store.focusMode) { _, focused in
                if focused {
                    store.dismissPopoverIfNeeded()
                    store.columnVisibility = .detailOnly
                }
            }
            .onChange(of: store.lassoSelectedCount) { _, count in
                if count == 0 && isLassoRecolorExpanded {
                    isLassoRecolorExpanded = false
                }
            }
            .overlayPreferenceValue(PopoverAnchorPreferenceKey.self) { anchors in
                AnchoredPopoverOverlay(
                    store: store,
                    anchors: anchors,
                    dockEdge: dock.placement.popoverEdge,
                    containerSize: geo.size,
                    onExportPDF: { triggerPDFExport() },
                    onImportPDFPages: { isPDFAppendImporterPresented = true }
                )
            }
            .overlay {
                if let share = store.agentShare, share.selecting {
                    AnswerSelectionOverlay(store: store, share: share)
                        .onChange(of: store.activePage?.id) { share.selecting = false }
                        .onDisappear { share.selecting = false }
                }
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
        .sheet(isPresented: $store.showingAgentSheet) {
            AgentSharingSheet(store: store)
        }
        .sheet(item: $shareSheetURL) { item in
            ActivityShareSheet(items: [item.url])
                .ignoresSafeArea()
        }
        .sheet(item: $store.latestBenchmarkReport) { report in
            BenchmarkResultsSheet(
                report: report,
                onRerun: { usePDF in
                    store.latestBenchmarkReport = nil
                    store.startBenchmark(iterations: 5, usePDF: usePDF, replayHandwriting: report.handwriting != nil)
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

    private func triggerPDFExport() {
        if let url = store.exportNotebookPDF() {
            shareSheetURL = IdentifiableURL(url: url)
        }
    }
}

// MARK: - Interruptible Floating Chrome

/// Owns the animation outside the conditional content. An `.animation(value:)` placed on the
/// conditional view itself is inserted and removed with it, so its transition never runs.
private struct FloatingPresence<Value: Equatable, Content: View>: View {
    let animation: Animation
    let value: Value
    @ViewBuilder let content: Content

    var body: some View {
        ZStack { content }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(animation, value: value)
    }
}

/// Lets touches reach the canvas as soon as a floating control starts to leave.
private struct TransitionHitTesting: ViewModifier {
    let isEnabled: Bool

    func body(content: Content) -> some View {
        content.allowsHitTesting(isEnabled)
    }
}

@MainActor
private extension AnyTransition {
    static var releasesTouches: AnyTransition {
        .modifier(
            active: TransitionHitTesting(isEnabled: false),
            identity: TransitionHitTesting(isEnabled: true)
        )
    }

    /// Positioned chrome fills the editor, so a default `.center` scale would slide it toward
    /// the middle of the screen. Scale about its source point in editor coordinates instead.
    static func floating(
        scale: CGFloat,
        from point: CGPoint,
        in size: CGSize,
        reduceMotion: Bool
    ) -> AnyTransition {
        let fade = AnyTransition.opacity.combined(with: releasesTouches)
        guard !reduceMotion else { return fade }
        let anchor = UnitPoint(x: point.x / max(size.width, 1), y: point.y / max(size.height, 1))
        return .scale(scale: scale, anchor: anchor).combined(with: fade)
    }
}

/// Paste stays available while the lasso has no selection and the clipboard has strokes.
private struct LassoPastePill: View {
    let store: NotatorStore
    let bottomOffset: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isVisible: Bool {
        store.toolSettings.activeTool == .lasso
            && store.lassoSelectedCount == 0
            && store.lassoHasClipboard
            && store.pullToAddProgress <= 0.08
    }

    var body: some View {
        GeometryReader { geo in
            FloatingPresence(
                animation: isVisible
                    ? NotatorTokens.Motion.micro(reduceMotion: reduceMotion)
                    : NotatorTokens.Motion.popoverOut(reduceMotion: reduceMotion),
                value: isVisible
            ) {
                if isVisible {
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
                        .padding(.bottom, bottomOffset)
                        .accessibilityLabel("Paste Copied Strokes")
                    }
                    .frame(maxWidth: .infinity)
                    .transition(.floating(
                        scale: 0.94,
                        from: CGPoint(
                            x: geo.size.width * 0.5,
                            y: geo.size.height - bottomOffset - NotatorTokens.Layout.minTouchTarget * 0.5
                        ),
                        in: geo.size,
                        reduceMotion: reduceMotion
                    ))
                }
            }
        }
    }
}

/// Follows the pull directly. Only its arrival, armed state and release animate.
private struct PullToAddPill: View {
    let store: NotatorStore
    let bottomOffset: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isVisible = store.pullToAddProgress > 0.08
        FloatingPresence(
            animation: isVisible
                ? NotatorTokens.Motion.micro(reduceMotion: reduceMotion)
                : NotatorTokens.Motion.popoverOut(reduceMotion: reduceMotion),
            value: isVisible
        ) {
            if isVisible {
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
                    .padding(.bottom, bottomOffset)
                }
                .animation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion), value: armed)
                .transition(.opacity)
            }
        }
        .allowsHitTesting(false)
    }
}

/// Reads the live zoom on its own so a pinch does not re-evaluate the rest of the editor chrome.
/// Shows away from 100% and fades 2.2s after the last zoom change.
private struct FloatingZoomPill: View {
    let store: NotatorStore

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isAwake = false
    @State private var fadeTask: Task<Void, Never>?

    private var isZoomed: Bool { abs(store.currentRelativeZoom - 1.0) > 0.03 }
    private var isVisible: Bool {
        isAwake && isZoomed && !store.focusMode && !store.isChromeAutoFaded
    }

    var body: some View {
        GeometryReader { geo in
            FloatingPresence(
                animation: isVisible
                    ? NotatorTokens.Motion.micro(reduceMotion: reduceMotion)
                    : NotatorTokens.Motion.popoverOut(reduceMotion: reduceMotion),
                value: isVisible
            ) {
                if isVisible {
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
                                .frame(height: NotatorTokens.Layout.minTouchTarget)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(NotatorPressButtonStyle())
                            .padding(.top, NotatorTokens.Layout.chromeInset + NotatorTokens.Layout.topPillHeight + 6)
                            .padding(.trailing, NotatorTokens.Layout.chromeInset)
                            .accessibilityLabel("Zoom \(Int(round(store.currentRelativeZoom * 100))) percent, tap to fit page")
                        }
                        Spacer()
                    }
                    .transition(.floating(
                        scale: 0.92,
                        from: CGPoint(
                            x: geo.size.width - NotatorTokens.Layout.chromeInset,
                            y: NotatorTokens.Layout.chromeInset + NotatorTokens.Layout.topPillHeight + 28
                        ),
                        in: geo.size,
                        reduceMotion: reduceMotion
                    ))
                }
            }
        }
        .onChange(of: store.currentRelativeZoom) { wake() }
        .onChange(of: store.isZoomInteracting) { wake() }
        .onDisappear { fadeTask?.cancel() }
    }

    private func wake() {
        fadeTask?.cancel()
        fadeTask = nil
        isAwake = isZoomed
        guard isZoomed, !store.isZoomInteracting else { return }
        fadeTask = Task {
            try? await Task.sleep(for: .milliseconds(2200))
            guard !Task.isCancelled else { return }
            isAwake = false
        }
    }
}

// MARK: - Trigger-Anchored Popover Overlay

/// Caps a popover's maximum height while hugging its natural content height when shorter.
private struct CappedHeightLayout: Layout {
    let maxHeight: CGFloat
    let sideAnchor: CGFloat?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let cappedH = min(proposal.height ?? maxHeight, maxHeight)
        let childSize = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: cappedH))
        return CGSize(width: childSize.width, height: sideAnchor == nil ? min(childSize.height, cappedH) : cappedH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        let available = ProposedViewSize(width: bounds.width, height: bounds.height)
        var top: CGFloat = 0
        if let sideAnchor {
            // Keep the first controls beside the tool as the panel expands. Shift only to clear the bottom edge.
            let height = child.sizeThatFits(available).height
            top = max(0, min(sideAnchor - 72, bounds.height - height))
        }
        child.place(at: CGPoint(x: bounds.minX, y: bounds.minY + top), anchor: .topLeading, proposal: available)
    }
}

private struct AnchoredPopoverOverlay: View {
    @Bindable var store: NotatorStore
    let anchors: [PopoverAnchorID: Anchor<CGRect>]
    let dockEdge: DockEdge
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
        case .overflowMenu, .pageInfo: 344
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

                    CappedHeightLayout(maxHeight: placement.maxHeight, sideAnchor: placement.sideAnchor) {
                        popoverCardContent
                            .frame(width: placement.width)
                            .clipShape(RoundedRectangle(cornerRadius: NotatorTokens.Layout.popoverRadius, style: .continuous))
                            .solidPopoverSurface(cornerRadius: NotatorTokens.Layout.popoverRadius)
                    }
                    .padding(placement.edgeInsets)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: placement.alignment)
                    // Keep each transition at its own button, even across opposite dock edges.
                    .id(id)
                    .transition(cardTransition(origin: UnitPoint(
                        x: triggerRect.midX / max(size.width, 1),
                        y: triggerRect.midY / max(size.height, 1)
                    )))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(store.activePopover == .none
                       ? NotatorTokens.Motion.popoverOut(reduceMotion: reduceMotion)
                       : NotatorTokens.Motion.popoverIn(reduceMotion: reduceMotion), value: store.activePopover)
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
        var sideAnchor: CGFloat? = nil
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
            return CardPlacement(
                width: w,
                maxHeight: maxH,
                alignment: .topLeading,
                edgeInsets: EdgeInsets(top: topY, leading: leadingX, bottom: 0, trailing: 0)
            )
        }

        // Dock items are 44pt centered inside the 58pt FloatingPenDock capsule (+7pt capsule overhang).
        let dockHalfExtra = (NotatorTokens.Layout.penDockHeight - NotatorTokens.Layout.minTouchTarget) * 0.5

        switch dockEdge {
        case .bottom, .floating:
            let desiredLeadingX = triggerRect.midX - w * 0.5
            let leadingX = min(max(desiredLeadingX, margin), maxLeadingX)
            let dockTopY = triggerRect.minY - dockHalfExtra
            let bottomPad = max(margin, containerH - dockTopY + gap)
            let maxH = max(180, containerH - bottomPad - margin)
            return CardPlacement(
                width: w,
                maxHeight: maxH,
                alignment: .bottomLeading,
                edgeInsets: EdgeInsets(top: 0, leading: leadingX, bottom: bottomPad, trailing: 0)
            )

        case .top:
            let desiredLeadingX = triggerRect.midX - w * 0.5
            let leadingX = min(max(desiredLeadingX, margin), maxLeadingX)
            let dockBottomY = triggerRect.maxY + dockHalfExtra
            let topY = max(margin, dockBottomY + gap)
            let maxH = max(180, containerH - topY - margin)
            return CardPlacement(
                width: w,
                maxHeight: maxH,
                alignment: .topLeading,
                edgeInsets: EdgeInsets(top: topY, leading: leadingX, bottom: 0, trailing: 0)
            )

        case .left, .right:
            let left = dockEdge == .left
            let desiredX = left ? triggerRect.maxX + dockHalfExtra + sideGap
                                : triggerRect.minX - dockHalfExtra - sideGap - w
            let leadingX = min(max(desiredX, margin), maxLeadingX)
            let top = NotatorTokens.Layout.topPillHeight + margin * 2
            let height = max(180, containerH - top - margin)
            let anchor = triggerRect.midY - top
            return CardPlacement(
                width: w,
                maxHeight: height,
                alignment: .topLeading,
                edgeInsets: EdgeInsets(top: top, leading: leadingX, bottom: 0, trailing: 0),
                sideAnchor: anchor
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
        switch dockEdge {
        case .bottom, .floating:
            return CGRect(
                x: size.width * 0.5 - target * 0.5,
                y: size.height - inset - NotatorTokens.Layout.penDockHeight + dockHalfExtra,
                width: target,
                height: target
            )
        case .top:
            return CGRect(
                x: size.width * 0.5 - target * 0.5,
                y: DockPlacement.topInset(width: size.width) + dockHalfExtra,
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

    private func cardTransition(origin: UnitPoint) -> AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .asymmetric(
            insertion: .scale(scale: 0.975, anchor: origin)
                .combined(with: .opacity),
            removal: .scale(scale: 0.985, anchor: origin)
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
