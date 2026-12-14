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
                        detailContent(reservesSidebarToggle: true)

                        // Direct-touch-only left-edge pan strip (ignores Apple Pencil touches unconditionally!)
                        if !isPortraitDrawerOpen {
                            DirectTouchEdgePanOverlay(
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
            // Keep one hit target outside the moving split columns and drawer.
            .overlay(alignment: .topLeading) {
                sidebarToggle(isSplit: isLandscapeSplit)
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

    private func sidebarToggle(isSplit: Bool) -> some View {
        let isOpen = isSplit ? store.columnVisibility != .detailOnly : isPortraitDrawerOpen
        let followsEditor = !isOpen && store.activeNotebook != nil
        let hidden = followsEditor && store.focusMode
        let faded = followsEditor && store.isChromeAutoFaded
        return Button {
            store.dismissPopoverIfNeeded()
            withAnimation(NotatorTokens.Motion.drawer(reduceMotion: reduceMotion)) {
                if isSplit {
                    store.columnVisibility = isOpen ? .detailOnly : .all
                } else {
                    isPortraitDrawerOpen.toggle()
                    drawerDragTranslation = 0
                }
            }
        } label: {
            Image(systemName: "sidebar.left")
                .font(.body.weight(.medium))
                .foregroundStyle(NotatorTokens.inkPrimary)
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
            isPortraitDrawerOpen = false
            drawerDragTranslation = 0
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
