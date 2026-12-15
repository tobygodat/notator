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
    @State private var drawerMounted = false
    @GestureState private var drawerDragActive = false
    @State private var horizontalDrag: Bool?

    public init(store: NotatorStore) {
        self.store = store
    }

    public var body: some View {
        GeometryReader { geo in
            let isLandscapeSplit = geo.size.width >= 900
            let drawerWidth = min(NotatorTokens.Layout.sidebarWidth, geo.size.width * 0.82)
            let rawX = (isPortraitDrawerOpen ? 0 : -drawerWidth) + drawerDragTranslation
            let progress = min(max(1 + rawX / max(drawerWidth, 1), 0), 1)

            ZStack {
                if isLandscapeSplit {
                    NavigationSplitView(columnVisibility: $store.columnVisibility) {
                        LibrarySidebarView(
                            store: store,
                            onSelectLibraryView: {
                                store.notebookZoom.closeToLibrary(store: store, reduceMotion: reduceMotion)
                            },
                            onNoteCreated: closeSidebar
                        )
                        .navigationSplitViewColumnWidth(
                            min: 280,
                            ideal: NotatorTokens.Layout.sidebarWidth,
                            max: 320
                        )
                        .toolbar(.hidden, for: .navigationBar)
                    } detail: {
                        detailContent(reservesSidebarToggle: store.columnVisibility == .detailOnly)
                            .toolbar(.hidden, for: .navigationBar)
                    }
                    .navigationSplitViewStyle(.balanced)
                } else {
                    // Portrait / Split View / Slide Over: 1:1 interactive finger-only edge drawer
                    let drawerOffsetX: CGFloat = if rawX > 0 {
                        NotatorTokens.Motion.rubberband(offset: rawX, dimension: drawerWidth)
                    } else {
                        max(-drawerWidth, rawX)
                    }
                    ZStack(alignment: .leading) {
                        detailContent(reservesSidebarToggle: true)

                        // Direct-touch-only left-edge pan strip (ignores Apple Pencil touches unconditionally!)
                        if !isPortraitDrawerOpen {
                            DirectTouchEdgePanOverlay(
                                edgeWidth: 24,
                                onDragChanged: { tx in
                                    drawerMounted = true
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

                        if isPortraitDrawerOpen || drawerMounted {
                            NotatorTokens.scrimModal
                                .opacity(Double(progress))
                                .ignoresSafeArea()
                                .allowsHitTesting(isPortraitDrawerOpen)
                                .onTapGesture(perform: closeSidebar)

                            LibrarySidebarView(
                                store: store,
                                onSelectLibraryView: {
                                    store.notebookZoom.closeToLibrary(store: store, reduceMotion: reduceMotion)
                                    closeSidebar()
                                },
                                onNoteCreated: closeSidebar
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
                            .allowsHitTesting(isPortraitDrawerOpen)
                            .accessibilityHidden(!isPortraitDrawerOpen)
                            .transition(reduceMotion ? .opacity : .move(edge: .leading))
                            .simultaneousGesture(
                                DragGesture(minimumDistance: 10, coordinateSpace: .global)
                                    .updating($drawerDragActive) { _, active, _ in active = true }
                                    .onChanged { value in
                                        if horizontalDrag == nil {
                                            horizontalDrag = abs(value.translation.width) > abs(value.translation.height) * 1.2
                                        }
                                        guard horizontalDrag == true else { return }
                                        drawerDragTranslation = value.translation.width
                                    }
                                    .onEnded { value in
                                        defer { horizontalDrag = nil }
                                        guard horizontalDrag == true else { return }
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
            // Keep one hit target outside the moving split columns and drawer.
            .overlay(alignment: .topLeading) {
                sidebarToggle(isSplit: isLandscapeSplit, progress: progress)
            }
            .onChange(of: drawerDragActive) { _, active in
                // GestureState also resets when a scroll or a system gesture cancels the drag.
                guard !active else { return }
                horizontalDrag = nil
                if isPortraitDrawerOpen && drawerDragTranslation != 0 {
                    settleDrawer(open: true)
                }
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

    private func sidebarToggle(isSplit: Bool, progress: CGFloat) -> some View {
        let isOpen = isSplit ? store.columnVisibility != .detailOnly : isPortraitDrawerOpen
        let followsEditor = !isOpen && store.activeNotebook != nil
        let hidden = followsEditor && store.focusMode
        let faded = followsEditor && store.isChromeAutoFaded
        return Button {
            store.dismissPopoverIfNeeded()
            if isSplit {
                withAnimation(NotatorTokens.Motion.drawer(reduceMotion: reduceMotion)) {
                    store.columnVisibility = isOpen ? .detailOnly : .all
                }
            } else {
                settleDrawer(open: !isOpen)
            }
        } label: {
            SidebarGlyph(progress: isSplit ? (isOpen ? 1 : 0) : progress)
                .frame(width: NotatorTokens.Layout.topPillHeight, height: NotatorTokens.Layout.topPillHeight)
                .background {
                    if !isOpen && store.activeNotebook == nil {
                        Color.clear.floatingPillSurface()
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(NotatorPressButtonStyle())
        .accessibilityLabel("Toggle Library Sidebar")
        .accessibilityValue(isOpen ? "Open" : "Closed")
        .opacity(hidden ? 0 : faded ? 0.22 : 1)
        .allowsHitTesting(!hidden && !faded)
        .accessibilityHidden(hidden || faded)
        .animation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion), value: faded)
        .animation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion), value: hidden)
        .padding(NotatorTokens.Layout.chromeInset)
    }

    private func closeSidebar() {
        withAnimation(NotatorTokens.Motion.drawer(reduceMotion: reduceMotion)) {
            store.columnVisibility = .detailOnly
        }
        settleDrawer(open: false)
    }

    private func settleDrawer(open: Bool) {
        // Keep the outgoing view alive while its offset settles, including a cancelled edge swipe.
        drawerMounted = drawerMounted || isPortraitDrawerOpen
        withAnimation(NotatorTokens.Motion.drawer(reduceMotion: reduceMotion), completionCriteria: .removed) {
            isPortraitDrawerOpen = open
            drawerDragTranslation = 0
        } completion: {
            if !isPortraitDrawerOpen && drawerDragTranslation == 0 { drawerMounted = false }
        }
    }

    private func finishPortraitDrawerDrag(translationX: CGFloat, velocityX: CGFloat, drawerWidth: CGFloat) {
        let baseX: CGFloat = isPortraitDrawerOpen ? 0 : -drawerWidth
        let projectedEndX = baseX + translationX + NotatorTokens.Motion.project(velocity: velocityX)
        let shouldOpen = projectedEndX > -drawerWidth * 0.48
        settleDrawer(open: shouldOpen)
    }

    @ViewBuilder
    private func detailContent(reservesSidebarToggle: Bool) -> some View {
        if store.activeNotebook != nil {
            EditorCanvasScreen(store: store, reservesSidebarToggle: reservesSidebarToggle)
                .background(NotatorTokens.surfaceDesk.ignoresSafeArea())
        } else {
            LibraryGridView(
                store: store,
                reservesSidebarToggle: reservesSidebarToggle,
                onNoteCreated: closeSidebar,
                onOpenNotebook: { id, frame in
                    // Present the editor at its final width so the outgoing sidebar never covers the title.
                    withTransaction(\.disablesAnimations, true) {
                        store.openNotebook(id: id)
                        guard store.activeNotebook?.id == id else { return }
                        store.notebookZoom.prepareOpen(id, frame: frame, reduceMotion: reduceMotion)
                        store.columnVisibility = .detailOnly
                        drawerMounted = false
                        isPortraitDrawerOpen = false
                        drawerDragTranslation = 0
                    }
                }
            )
        }
    }
}

struct SidebarGlyph: View {
    let progress: CGFloat

    var body: some View {
        let outline = RoundedRectangle(cornerRadius: 4, style: .continuous)
        outline
            .fill(NotatorTokens.accentPrimary.opacity(0.22 * progress))
            .mask(alignment: .leading) { Rectangle().frame(width: 8) }
            .overlay(alignment: .leading) {
                Rectangle().frame(width: 1.5).offset(x: 7)
                VStack(spacing: 2) {
                    Capsule().frame(width: 3.5, height: 1.25)
                    Capsule().frame(width: 3.5, height: 1.25)
                }
                .offset(x: 2.5)
                .opacity(0.25 + 0.75 * progress)
            }
            .overlay(outline.strokeBorder(lineWidth: 1.65))
            .foregroundStyle(NotatorTokens.inkPrimary)
            .frame(width: 22, height: 18)
            .accessibilityHidden(true)
    }
}

// MARK: - Direct-Touch-Only Left-Edge Drawer Gesture (Never Steals Apple Pencil Touches)

private struct DirectTouchEdgePanOverlay: UIViewRepresentable {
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
        case .ended:
            onDragEnded?(tx, vx)
        case .cancelled, .failed:
            onDragEnded?(0, 0)
        default:
            break
        }
    }
}
