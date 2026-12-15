import SwiftUI

/// Calm Grid / List notebook library canvas with live vector page-1 preview thumbnails,
/// 2 lines max below cards (`Title` + `4 pages · 2h ago`), liquid Grid/List switcher,
/// tactile pointer-down feedback, and native context actions.
struct LibraryGridView: View {
    @Bindable var store: NotatorStore
    let reservesSidebarToggle: Bool
    var onNoteCreated: () -> Void
    var onOpenNotebook: (String, CGRect) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.colorSchemeContrast) private var contrast
    @Namespace private var layoutModeNamespace
    @State private var renamingNotebook: NotebookItem? = nil
    @State private var renameDraft: String = ""
    @State private var taggingNotebook: NotebookItem? = nil
    @State private var newTagDraft: String = ""
    @State private var deletingNotebook: NotebookItem? = nil
    @State private var shareSheetURL: IdentifiableURL? = nil

    private var cardBorderColor: Color {
        contrast == .increased ? NotatorTokens.borderHairlineHighContrast : NotatorTokens.borderHairline
    }

    private var cardBorderWidth: CGFloat {
        contrast == .increased ? 1.5 : NotatorTokens.Layout.hairlineWidth
    }

    nonisolated static func gridColumnCount(for width: CGFloat) -> Int {
        if width >= 1020 {
            4
        } else if width >= 700 {
            3
        } else {
            2
        }
    }

    private var headerTitle: String {
        switch store.activeFilter {
        case .allNotes: "All Notes"
        case .pinned: "Pinned"
        case .recent: "Recent"
        case .folder(let id): store.folders.first(where: { $0.id == id })?.name ?? "Folder"
        case .tag(let id):
            if let name = store.tags.first(where: { $0.id == id })?.name {
                "#\(name)"
            } else {
                "Tag"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if reservesSidebarToggle {
                    Color.clear.frame(width: NotatorTokens.Layout.topPillHeight, height: NotatorTokens.Layout.topPillHeight)
                }

                Text(headerTitle)
                    .font(NotatorTokens.Typography.libraryHeader)
                    .tracking(-0.3)
                    .foregroundStyle(NotatorTokens.inkPrimary)
                    .lineLimit(1)
                    .id(store.activeFilter)

                Spacer()

                // Grid / List liquid segmented pill
                HStack(spacing: 0) {
                    layoutToggleButton(mode: .grid, symbol: "square.grid.2x2")
                    layoutToggleButton(mode: .list, symbol: "list.bullet")
                }
                .animation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion), value: store.layoutMode)
                .padding(.horizontal, 2)
                .frame(height: NotatorTokens.Layout.topPillHeight)
                .floatingPillSurface(cornerRadius: NotatorTokens.Layout.topPillRadius)
            }
            .padding(.horizontal, NotatorTokens.Layout.chromeInset)
            .padding(.top, NotatorTokens.Layout.chromeInset)
            .padding(.bottom, 16)

            if store.notebooks.isEmpty {
                emptyLibraryState
            } else {
                ScrollViewReader { proxy in
                    Group {
                        if store.layoutMode == .grid {
                            GeometryReader { geometry in
                                gridBody(columnCount: Self.gridColumnCount(for: geometry.size.width))
                            }
                        } else {
                            listBody
                        }
                    }
                    .onAppear {
                        if let id = store.notebookZoom.returnID { proxy.scrollTo(id) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(NotatorTokens.surfaceDesk.ignoresSafeArea())
        .alert("Rename Note", isPresented: Binding(
            get: { renamingNotebook != nil },
            set: { if !$0 { renamingNotebook = nil } }
        )) {
            TextField("Note title", text: $renameDraft)
            Button("Cancel", role: .cancel) { renamingNotebook = nil }
            Button("Save") {
                if let nb = renamingNotebook {
                    store.renameNotebook(id: nb.id, newTitle: renameDraft)
                }
                renamingNotebook = nil
            }
        }
        .alert("Add Tag", isPresented: Binding(
            get: { taggingNotebook != nil },
            set: { if !$0 { taggingNotebook = nil } }
        )) {
            TextField("tag name", text: $newTagDraft)
            Button("Cancel", role: .cancel) { taggingNotebook = nil }
            Button("Add") {
                if let nb = taggingNotebook {
                    store.createAndAttachTag(name: newTagDraft, toNotebookId: nb.id)
                }
                taggingNotebook = nil
                newTagDraft = ""
            }
        }
        .confirmationDialog(
            "Delete \"\(deletingNotebook?.title ?? "Note")\"?",
            isPresented: Binding(
                get: { deletingNotebook != nil },
                set: { if !$0 { deletingNotebook = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete Note", role: .destructive) {
                if let nb = deletingNotebook {
                    store.deleteNotebook(id: nb.id)
                }
                deletingNotebook = nil
            }
            Button("Cancel", role: .cancel) { deletingNotebook = nil }
        }
        .sheet(item: $shareSheetURL) { item in
            ActivityShareSheet(items: [item.url])
                .ignoresSafeArea()
        }
    }

    private func layoutToggleButton(mode: LibraryLayoutMode, symbol: String) -> some View {
        let active = store.layoutMode == mode
        let emphasizeSelection = contrast == .increased || differentiateWithoutColor
        return Button {
            guard !active else { return }
            store.layoutMode = mode
        } label: {
            Image(systemName: symbol)
                .font(.callout.weight(.medium))
                .foregroundStyle(active ? NotatorTokens.accentPrimary : NotatorTokens.inkSecondary)
                .frame(width: 44, height: 44)
                .background {
                    if active {
                        Capsule()
                            .fill(NotatorTokens.accentSubtle)
                            .overlay {
                                if emphasizeSelection {
                                    Capsule()
                                        .strokeBorder(
                                            NotatorTokens.accentPrimary,
                                            lineWidth: contrast == .increased ? 1.5 : 1
                                        )
                                }
                            }
                            .modifier(OptionalMatchedGeometry(
                                id: "layoutModePill",
                                namespace: layoutModeNamespace,
                                enabled: !reduceMotion
                            ))
                            .padding(2)
                    }
                }
                .frame(width: NotatorTokens.Layout.minTouchTarget, height: NotatorTokens.Layout.topPillHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(NotatorPressButtonStyle())
        .accessibilityLabel(mode == .grid ? "Grid View" : "List View")
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    // MARK: - Grid Layout (3-4 cols landscape / 2-3 portrait, 16pt gutter)

    private func gridBody(columnCount: Int) -> some View {
        let columns = Array(
            repeating: GridItem(.flexible(), spacing: NotatorTokens.Layout.gridGutter),
            count: columnCount
        )

        return ScrollView {
            LazyVGrid(columns: columns, spacing: 22) {
                ForEach(store.notebooks) { notebook in
                    notebookGridCard(notebook)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 4)
            .padding(.bottom, 32)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func notebookGridCard(_ notebook: NotebookItem) -> some View {
        let aspect = CGFloat(notebook.firstPageWidthPt / max(notebook.firstPageHeightPt, 1))
        let metadata = notebook.metadataSummary
        return NotebookButton(id: notebook.id, radius: NotatorTokens.Layout.cardRadius, zoom: store.notebookZoom, open: onOpenNotebook) { track in
            VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .topTrailing) {
                    PageVectorThumbnailView(
                        bridge: store.bridge,
                        pageId: notebook.firstPageId,
                        surface: notebook.coverSurface,
                        revision: store.thumbnailRevision
                    )
                    .aspectRatio(aspect, contentMode: .fit)
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }, action: track)
                    .clipShape(RoundedRectangle(cornerRadius: NotatorTokens.Layout.cardRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: NotatorTokens.Layout.cardRadius, style: .continuous)
                            .strokeBorder(cardBorderColor, lineWidth: cardBorderWidth)
                    )
                    .shadow(color: Color.black.opacity(0.05), radius: 8, x: 0, y: 3)

                    if notebook.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(NotatorTokens.accentPrimary)
                            .padding(7)
                            .background(Circle().fill(NotatorTokens.surfacePopover.opacity(0.95)))
                            .padding(8)
                            .accessibilityHidden(true)
                    }
                }

                // Strictly 2 lines max below thumbnail
                VStack(alignment: .leading, spacing: 2) {
                    Text(notebook.title)
                        .font(NotatorTokens.Typography.cardTitle)
                        .foregroundStyle(NotatorTokens.inkPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Text(metadata)
                        .font(NotatorTokens.Typography.metadata)
                        .foregroundStyle(NotatorTokens.inkSecondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 2)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(NotatorPressButtonStyle(scale: 0.98))
        .accessibilityLabel(notebookAccessibilityLabel(for: notebook, metadata: metadata))
        .contextMenu { notebookContextMenu(notebook) }
    }

    // MARK: - Compact List Layout

    private var listBody: some View {
        ScrollView {
            LazyVStack(spacing: 1) {
                ForEach(store.notebooks) { notebook in
                    let metadata = notebook.metadataSummary
                    NotebookButton(id: notebook.id, radius: 5, zoom: store.notebookZoom, open: onOpenNotebook) { track in
                        HStack(spacing: 12) {
                            let thumbW: CGFloat = notebook.isFirstPageLandscape ? 46 : 36
                            let thumbH: CGFloat = notebook.isFirstPageLandscape ? 34 : 46
                            PageVectorThumbnailView(
                                bridge: store.bridge,
                                pageId: notebook.firstPageId,
                                surface: notebook.coverSurface,
                                revision: store.thumbnailRevision
                            )
                            .frame(width: thumbW, height: thumbH)
                            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }, action: track)
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(cardBorderColor, lineWidth: cardBorderWidth)
                            )
                            .frame(width: 46, height: 46)

                            Text(notebook.title)
                                .font(NotatorTokens.Typography.cardTitle)
                                .foregroundStyle(NotatorTokens.inkPrimary)
                                .lineLimit(1)
                                .truncationMode(.tail)

                            if notebook.isPinned {
                                Image(systemName: "pin.fill")
                                    .font(.footnote)
                                    .foregroundStyle(NotatorTokens.accentPrimary)
                                    .accessibilityHidden(true)
                            }

                            Spacer()

                            Text(metadata)
                                .font(NotatorTokens.Typography.metadata)
                                .foregroundStyle(NotatorTokens.inkSecondary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(NotatorRowPressStyle(cornerRadius: 0))
                    .background(NotatorTokens.surfaceSidebar)
                    .accessibilityLabel(notebookAccessibilityLabel(for: notebook, metadata: metadata))
                    .contextMenu { notebookContextMenu(notebook) }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: NotatorTokens.Layout.cardRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: NotatorTokens.Layout.cardRadius, style: .continuous)
                    .strokeBorder(cardBorderColor, lineWidth: cardBorderWidth)
            )
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func notebookAccessibilityLabel(for notebook: NotebookItem, metadata: String) -> String {
        if notebook.isPinned {
            "\(notebook.title), Pinned, \(metadata)"
        } else {
            "\(notebook.title), \(metadata)"
        }
    }

    // MARK: - Empty State (Minimal & Calm)

    private var emptyLibraryState: some View {
        VStack(spacing: 14) {
            Spacer()
            NewNoteButton(store: store, onNoteCreated: onNoteCreated) {
                Label("New Note", systemImage: "plus")
                    .font(NotatorTokens.Typography.menuRow)
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 20)
                    .frame(height: 48)
                    .background(Capsule().fill(NotatorTokens.accentPrimary))
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Native Context Menu

    @ViewBuilder
    private func notebookContextMenu(_ notebook: NotebookItem) -> some View {
        Button {
            renameDraft = notebook.title
            renamingNotebook = notebook
        } label: {
            Label("Rename", systemImage: "pencil")
        }

        Button {
            store.togglePinNotebook(id: notebook.id, currentlyPinned: notebook.isPinned)
        } label: {
            Label(notebook.isPinned ? "Unpin" : "Pin", systemImage: notebook.isPinned ? "pin.slash" : "pin")
        }

        Menu {
            Button {
                if notebook.folderId != nil {
                    store.moveNotebook(id: notebook.id, toFolderId: nil)
                }
            } label: {
                Label("No Folder", systemImage: notebook.folderId == nil ? "checkmark" : "tray")
            }
            ForEach(store.folders) { folder in
                let isCurrent = notebook.folderId == folder.id
                Button {
                    if !isCurrent {
                        store.moveNotebook(id: notebook.id, toFolderId: folder.id)
                    }
                } label: {
                    Label(folder.name, systemImage: isCurrent ? "checkmark" : "folder")
                }
            }
        } label: {
            Label("Move", systemImage: "folder")
        }
        .menuOrder(.fixed)

        Menu {
            ForEach(store.tags) { tag in
                let hasTag = notebook.tags.contains(where: { $0.id == tag.id })
                Button {
                    store.toggleTag(tag, onNotebook: notebook)
                } label: {
                    Label("#\(tag.name)", systemImage: hasTag ? "checkmark" : "tag")
                }
            }
            Divider()
            Button {
                newTagDraft = ""
                taggingNotebook = notebook
            } label: {
                Label("New Tag…", systemImage: "plus")
            }
        } label: {
            Label("Tag", systemImage: "tag")
        }
        .menuOrder(.fixed)

        Button {
            store.duplicateNotebook(id: notebook.id)
        } label: {
            Label("Duplicate", systemImage: "plus.square.on.square")
        }

        Button {
            if let url = store.exportNotebookPDF(notebookId: notebook.id) {
                shareSheetURL = IdentifiableURL(url: url)
            }
        } label: {
            Label("Export PDF", systemImage: "square.and.arrow.up")
        }

        Divider()

        Button(role: .destructive) {
            deletingNotebook = notebook
        } label: {
            Label("Delete", systemImage: "trash")
        }
    }
}

/// Stores each cell's latest global thumbnail frame without invalidating SwiftUI body on scroll.
@MainActor
private final class FrameBox {
    var rect: CGRect = .zero

    nonisolated init() {}
}

private struct NotebookButton<Label: View>: View {
    let id: String
    let radius: CGFloat
    let zoom: NotebookZoom
    let open: (String, CGRect) -> Void
    @ViewBuilder var label: (@escaping (CGRect) -> Void) -> Label
    @State private var frameBox = FrameBox()

    var body: some View {
        Button {
            open(id, frameBox.rect)
        } label: {
            label { rect in
                frameBox.rect = rect
                zoom.landIfNeeded(id, frame: rect, radius: radius)
            }
        }
    }
}
