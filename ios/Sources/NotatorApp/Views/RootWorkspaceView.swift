import SwiftUI

/// Root workspace switching smoothly between the Claude-inspired 280pt collapsible sidebar
/// (NavigationSplitView on wide landscape / swipeable drawer with scrim on portrait) and
/// either the Library grid/list or the full-bleed edge-to-edge Metal editor canvas.
public struct RootWorkspaceView: View {
    @Bindable var store: NotatorStore

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPortraitDrawerOpen: Bool = false

    public init(store: NotatorStore) {
        self.store = store
    }

    public var body: some View {
        GeometryReader { geo in
            let isLandscapeSplit = geo.size.width >= 900

            if isLandscapeSplit {
                NavigationSplitView(columnVisibility: $store.columnVisibility) {
                    LibrarySidebarView(
                        store: store,
                        onSelectLibraryView: {
                            store.closeActiveNotebookToLibrary()
                        },
                        onNoteCreated: {
                            withAnimation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion)) {
                                store.columnVisibility = .detailOnly
                            }
                        }
                    )
                    .navigationSplitViewColumnWidth(
                        min: NotatorTokens.Layout.sidebarWidth,
                        ideal: NotatorTokens.Layout.sidebarWidth,
                        max: 300
                    )
                    .toolbar(.hidden, for: .navigationBar)
                } detail: {
                    detailContent(onToggleSidebar: {
                        withAnimation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion)) {
                            store.columnVisibility = (store.columnVisibility == .detailOnly) ? .all : .detailOnly
                        }
                    })
                    .toolbar(.hidden, for: .navigationBar)
                }
                .navigationSplitViewStyle(.balanced)
            } else {
                // Portrait / Split View / Slide Over: swipeable overlay drawer with `scrim.modal`
                ZStack(alignment: .leading) {
                    detailContent(onToggleSidebar: {
                        withAnimation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion)) {
                            isPortraitDrawerOpen.toggle()
                        }
                    })

                    if isPortraitDrawerOpen {
                        NotatorTokens.scrimModal
                            .ignoresSafeArea()
                            .onTapGesture {
                                withAnimation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion)) {
                                    isPortraitDrawerOpen = false
                                }
                            }
                            .transition(.opacity)

                        LibrarySidebarView(
                            store: store,
                            onSelectLibraryView: {
                                store.closeActiveNotebookToLibrary()
                                withAnimation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion)) {
                                    isPortraitDrawerOpen = false
                                }
                            },
                            onNoteCreated: {
                                withAnimation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion)) {
                                    isPortraitDrawerOpen = false
                                }
                            }
                        )
                        .frame(width: min(NotatorTokens.Layout.sidebarWidth, geo.size.width * 0.82))
                        .overlay(alignment: .trailing) {
                            Rectangle()
                                .fill(NotatorTokens.borderHairline)
                                .frame(width: 1)
                                .ignoresSafeArea()
                        }
                        .transition(reduceMotion ? .opacity : .move(edge: .leading))
                    }
                }
                .gesture(leftEdgeSwipeGesture)
            }
        }
        .tint(NotatorTokens.accentPrimary)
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
                    withAnimation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion)) {
                        store.columnVisibility = .detailOnly
                        isPortraitDrawerOpen = false
                    }
                }
            )
        }
    }

    private var leftEdgeSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 20, coordinateSpace: .global)
            .onEnded { value in
                if !isPortraitDrawerOpen && value.startLocation.x < 28 && value.translation.width > 52 {
                    withAnimation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion)) {
                        isPortraitDrawerOpen = true
                    }
                } else if isPortraitDrawerOpen && value.translation.width < -52 {
                    withAnimation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion)) {
                        isPortraitDrawerOpen = false
                    }
                }
            }
    }
}
