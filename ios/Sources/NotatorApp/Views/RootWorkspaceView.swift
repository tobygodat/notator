import SwiftUI
import UIKit

/// Root workspace switching smoothly between the Claude-inspired 300pt collapsible sidebar
/// (`NavigationSplitView` on wide landscape / interactive 1:1 finger-only drawer with rubber-banding
/// & momentum projection on portrait) and either the Library grid/list or the full-bleed Metal canvas.
public struct RootWorkspaceView: View {
    @Bindable var store: NotatorStore

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPortraitDrawerOpen: Bool = false
    @State private var drawerDragTranslation: CGFloat = 0
    @State private var isDraggingDrawer: Bool = false

    public init(store: NotatorStore) {
        self.store = store
    }

    public var body: some View {
        GeometryReader { geo in
            let isLandscapeSplit = geo.size.width >= 900

            ZStack {
                if isLandscapeSplit {
                    NavigationSplitView(columnVisibility: $store.columnVisibility) {
                        LibrarySidebarView(
                            store: store,
                            onSelectLibraryView: {
                                store.closeActiveNotebookToLibrary()
                            },
                            onNoteCreated: {
                                withAnimation(NotatorTokens.Motion.drawer(reduceMotion: reduceMotion)) {
                                    store.columnVisibility = .detailOnly
                                }
                            }
                        )
                        .navigationSplitViewColumnWidth(
                            min: 280,
                            ideal: NotatorTokens.Layout.sidebarWidth,
                            max: 320
                        )
                        .toolbar(.hidden, for: .navigationBar)
                    } detail: {
                        detailContent(onToggleSidebar: {
                            withAnimation(NotatorTokens.Motion.drawer(reduceMotion: reduceMotion)) {
                                store.columnVisibility = (store.columnVisibility == .detailOnly) ? .all : .detailOnly
                            }
                        })
                        .toolbar(.hidden, for: .navigationBar)
                    }
                    .navigationSplitViewStyle(.balanced)
                } else {
                    // Portrait / Split View / Slide Over: 1:1 interactive finger-only edge drawer
                    let drawerWidth = min(NotatorTokens.Layout.sidebarWidth, geo.size.width * 0.82)
                    let baseX: CGFloat = isPortraitDrawerOpen ? 0 : -drawerWidth
                    let rawX = baseX + drawerDragTranslation
                    let drawerOffsetX: CGFloat = if rawX > 0 {
                        NotatorTokens.Motion.rubberband(offset: rawX, dimension: drawerWidth)
                    } else {
                        max(-drawerWidth, rawX)
                    }
                    let progress = min(max((drawerOffsetX + drawerWidth) / max(drawerWidth, 1), 0), 1)
                    let showDrawerLayer = isPortraitDrawerOpen || isDraggingDrawer || progress > 0.001

                    ZStack(alignment: .leading) {
                        detailContent(onToggleSidebar: {
                            withAnimation(NotatorTokens.Motion.drawer(reduceMotion: reduceMotion)) {
                                isPortraitDrawerOpen.toggle()
                                drawerDragTranslation = 0
                            }
                        })

                        // Direct-touch-only left-edge pan strip (ignores Apple Pencil touches unconditionally!)
                        if !isPortraitDrawerOpen {
                            DirectTouchEdgePanOverlay(
                                isOpen: false,
                                edgeWidth: 24,
                                onDragChanged: { tx in
                                    isDraggingDrawer = true
                                    drawerDragTranslation = max(0, tx)
                                },
                                onDragEnded: { tx, vx in
                                    finishPortraitDrawerDrag(
                                        translationX: tx,
                                        velocityX: vx,
                                        drawerWidth: drawerWidth
                                    )
                                }
                            )
                            .ignoresSafeArea()
                        }

                        if showDrawerLayer {
                            NotatorTokens.scrimModal
                                .opacity(Double(progress))
                                .ignoresSafeArea()
                                .allowsHitTesting(isPortraitDrawerOpen)
                                .onTapGesture {
                                    dismissNewNoteSetup()
                                    withAnimation(NotatorTokens.Motion.drawer(reduceMotion: reduceMotion)) {
                                        isPortraitDrawerOpen = false
                                        drawerDragTranslation = 0
                                    }
                                }

                            LibrarySidebarView(
                                store: store,
                                onSelectLibraryView: {
                                    dismissNewNoteSetup()
                                    store.closeActiveNotebookToLibrary()
                                    withAnimation(NotatorTokens.Motion.drawer(reduceMotion: reduceMotion)) {
                                        isPortraitDrawerOpen = false
                                        drawerDragTranslation = 0
                                    }
                                },
                                onNoteCreated: {
                                    dismissNewNoteSetup()
                                    withAnimation(NotatorTokens.Motion.drawer(reduceMotion: reduceMotion)) {
                                        isPortraitDrawerOpen = false
                                        drawerDragTranslation = 0
                                    }
                                }
                            )
                            .frame(width: drawerWidth)
                            .overlay(alignment: .trailing) {
                                Rectangle()
                                    .fill(NotatorTokens.borderHairline)
                                    .frame(width: 1)
                                    .ignoresSafeArea()
                            }
                            .offset(x: reduceMotion ? 0 : drawerOffsetX)
                            .opacity(reduceMotion ? Double(progress) : 1.0)
                            .gesture(
                                DragGesture(minimumDistance: 10, coordinateSpace: .global)
                                    .onChanged { value in
                                        isDraggingDrawer = true
                                        drawerDragTranslation = value.translation.width
                                    }
                                    .onEnded { value in
                                        finishPortraitDrawerDrag(
                                            translationX: value.translation.width,
                                            velocityX: value.velocity.width,
                                            drawerWidth: drawerWidth
                                        )
                                    }
                            )
                        }
                    }
                }
            }
            .overlayPreferenceValue(PopoverAnchorPreferenceKey.self) { anchors in
                rootNewNotePopoverOverlay(anchors: anchors)
            }
            .allowsHitTesting(!store.isBenchmarkRunning)
            .accessibilityHidden(store.isBenchmarkRunning)
            .overlay {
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
                } else if let saveError = store.lastSaveError {
                    VStack {
                        HStack(spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(NotatorTokens.semanticDestructive)
                                .accessibilityHidden(true)

                            Text("Couldn’t save changes")
                                .font(NotatorTokens.Typography.menuRow)
                                .foregroundStyle(NotatorTokens.inkPrimary)
                                .lineLimit(1)

                            Button {
                                store.flushPendingPageSave(force: true)
                            } label: {
                                Text("Retry")
                                    .font(NotatorTokens.Typography.sectionLabel)
                                    .foregroundStyle(NotatorTokens.accentText)
                                    .padding(.horizontal, 12)
                                    .frame(minHeight: 34)
                                    .background(Capsule().fill(NotatorTokens.accentSubtle))
                            }
                            .buttonStyle(NotatorPressButtonStyle())
                            .accessibilityLabel("Retry Save")

                            Button {
                                store.lastSaveError = nil
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(NotatorTokens.inkSecondary)
                                    .frame(width: 34, height: 34)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(NotatorPressButtonStyle())
                            .accessibilityLabel("Dismiss Save Error")
                        }
                        .padding(.leading, 16)
                        .padding(.trailing, 8)
                        .frame(minHeight: NotatorTokens.Layout.minTouchTarget)
                        .solidPopoverSurface(cornerRadius: 22)
                        .accessibilityElement(children: .contain)
                        .accessibilityHint(saveError)
                        .padding(.top, NotatorTokens.Layout.chromeInset + NotatorTokens.Layout.topPillHeight + 10)
                        Spacer()
                    }
                    .transition(.opacity)
                }
            }
        }
        .tint(NotatorTokens.accentPrimary)
    }

    @ViewBuilder
    private func rootNewNotePopoverOverlay(anchors: [PopoverAnchorID: Anchor<CGRect>]) -> some View {
        GeometryReader { overlayGeo in
            let containerW = max(overlayGeo.size.width, 320)
            let containerH = max(overlayGeo.size.height, 320)
            let margin = NotatorTokens.Layout.chromeInset
            let cardWidth = min(356, max(containerW - margin * 2, 260))
            let triggerRect: CGRect = if let anchor = anchors[.newNoteButton] {
                overlayGeo[anchor]
            } else {
                CGRect(x: 240, y: 14, width: 44, height: 44)
            }
            let maxLeadingX = max(margin, containerW - cardWidth - margin)
            let leadingX = min(max(triggerRect.minX - 24, margin), maxLeadingX)
            let topY = max(margin, triggerRect.maxY + 10)
            let maxCardHeight = max(240, containerH - topY - margin)
            let originX = min(max((triggerRect.midX - leadingX) / max(cardWidth, 1), 0.08), 0.92)
            let anchorOrigin = UnitPoint(x: originX, y: 0.0)

            ZStack(alignment: .topLeading) {
                if store.isNewNoteSetupPresented {
                    Color.clear
                        .contentShape(Rectangle())
                        .ignoresSafeArea()
                        .onTapGesture {
                            dismissNewNoteSetup()
                        }

                    ViewThatFits(in: .vertical) {
                        newNotePopoverCard(width: cardWidth)

                        ScrollView(.vertical, showsIndicators: false) {
                            newNotePopoverCard(width: cardWidth)
                        }
                        .frame(width: cardWidth, height: maxCardHeight)
                    }
                    .frame(maxHeight: maxCardHeight)
                    .clipShape(RoundedRectangle(cornerRadius: NotatorTokens.Layout.popoverRadius, style: .continuous))
                    .solidPopoverSurface(cornerRadius: NotatorTokens.Layout.popoverRadius)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .asymmetric(
                                insertion: .scale(scale: 0.90, anchor: anchorOrigin)
                                    .combined(with: .opacity)
                                    .combined(with: .offset(y: -4)),
                                removal: .scale(scale: 0.94, anchor: anchorOrigin)
                                    .combined(with: .opacity)
                            )
                    )
                    .padding(EdgeInsets(top: topY, leading: leadingX, bottom: 0, trailing: 0))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .animation(
                store.isNewNoteSetupPresented
                    ? (reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.18, bounce: 0.08))
                    : .easeOut(duration: 0.12),
                value: store.isNewNoteSetupPresented
            )
            .onChange(of: store.columnVisibility) { _, vis in
                if vis == .detailOnly {
                    dismissNewNoteSetup()
                }
            }
            .onChange(of: isPortraitDrawerOpen) { _, open in
                if !open {
                    dismissNewNoteSetup()
                }
            }
        }
    }

    private func newNotePopoverCard(width: CGFloat) -> some View {
        NewNoteSetupPopover(store: store) { preset in
            dismissNewNoteSetup()
            store.createNotebook(preset: preset)
            withAnimation(NotatorTokens.Motion.drawer(reduceMotion: reduceMotion)) {
                store.columnVisibility = .detailOnly
                isPortraitDrawerOpen = false
                drawerDragTranslation = 0
            }
        }
        .frame(width: width)
    }

    private func dismissNewNoteSetup() {
        guard store.isNewNoteSetupPresented else { return }
        withAnimation(.easeOut(duration: 0.12)) {
            store.isNewNoteSetupPresented = false
        }
    }

    private func finishPortraitDrawerDrag(translationX: CGFloat, velocityX: CGFloat, drawerWidth: CGFloat) {
        let baseX: CGFloat = isPortraitDrawerOpen ? 0 : -drawerWidth
        let projectedEndX = baseX + translationX + NotatorTokens.Motion.project(velocity: velocityX)
        let shouldOpen = projectedEndX > -drawerWidth * 0.48
        withAnimation(NotatorTokens.Motion.drawer(reduceMotion: reduceMotion)) {
            isPortraitDrawerOpen = shouldOpen
            drawerDragTranslation = 0
            isDraggingDrawer = false
        }
    }

    @ViewBuilder
    private func detailContent(onToggleSidebar: @escaping () -> Void) -> some View {
        if store.activeNotebook != nil {
            EditorCanvasScreen(store: store, onToggleSidebar: onToggleSidebar)
        } else {
            LibraryGridView(
                store: store,
                onToggleSidebar: onToggleSidebar,
                onOpenNotebook: { id in
                    store.openNotebook(id: id)
                    withAnimation(NotatorTokens.Motion.drawer(reduceMotion: reduceMotion)) {
                        store.columnVisibility = .detailOnly
                        isPortraitDrawerOpen = false
                        drawerDragTranslation = 0
                    }
                }
            )
        }
    }
}

// MARK: - Direct-Touch-Only Left-Edge Drawer Gesture (Never Steals Apple Pencil Touches)

private struct DirectTouchEdgePanOverlay: UIViewRepresentable {
    let isOpen: Bool
    let edgeWidth: CGFloat
    var onDragChanged: (_ translationX: CGFloat) -> Void
    var onDragEnded: (_ translationX: CGFloat, _ velocityX: CGFloat) -> Void

    func makeUIView(context: Context) -> EdgePanPassThroughView {
        let view = EdgePanPassThroughView()
        view.backgroundColor = .clear
        view.edgeWidth = edgeWidth
        view.onDragChanged = onDragChanged
        view.onDragEnded = onDragEnded
        return view
    }

    func updateUIView(_ uiView: EdgePanPassThroughView, context: Context) {
        uiView.edgeWidth = edgeWidth
        uiView.onDragChanged = onDragChanged
        uiView.onDragEnded = onDragEnded
    }
}

@MainActor
private final class EdgePanPassThroughView: UIView, UIGestureRecognizerDelegate {
    var edgeWidth: CGFloat = 24
    var onDragChanged: ((_ translationX: CGFloat) -> Void)?
    var onDragEnded: ((_ translationX: CGFloat, _ velocityX: CGFloat) -> Void)?

    private var edgePan: UIPanGestureRecognizer!

    override init(frame: CGRect) {
        super.init(frame: frame)
        edgePan = UIPanGestureRecognizer(target: self, action: #selector(handleEdgePan(_:)))
        edgePan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        edgePan.maximumNumberOfTouches = 1
        edgePan.delegate = self
        addGestureRecognizer(edgePan)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        // Strictly ignore Apple Pencil and multi-touch gestures so writing or pinching near the left edge is never intercepted.
        if let touches = event?.allTouches {
            if touches.contains(where: { $0.type == .pencil }) || touches.count > 1 {
                return false
            }
        }
        return point.x >= 0 && point.x <= edgeWidth
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        touch.type == .direct
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === edgePan else { return true }
        let vel = edgePan.velocity(in: self)
        // Require intentional rightward horizontal swipe from the left edge
        return vel.x > 0 && abs(vel.x) > abs(vel.y) * 1.1
    }

    @objc private func handleEdgePan(_ recognizer: UIPanGestureRecognizer) {
        let tx = recognizer.translation(in: self).x
        let vx = recognizer.velocity(in: self).x
        switch recognizer.state {
        case .began, .changed:
            onDragChanged?(tx)
        case .ended, .cancelled, .failed:
            onDragEnded?(tx, vx)
        default:
            break
        }
    }
}
