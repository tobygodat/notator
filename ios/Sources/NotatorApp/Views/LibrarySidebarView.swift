import SwiftUI

/// Claude-inspired calm collapsible sidebar (280pt landscape / overlay drawer portrait).
/// Header row: Serif `Notator` wordmark + circular terracotta `+` button (zero tagline).
/// Compact search pill, core views with tabular counts, folders with inline `+`, and `#tag` pills.
struct LibrarySidebarView: View {
    @Bindable var store: NotatorStore
    var onSelectLibraryView: () -> Void
    var onNoteCreated: () -> Void

    @State private var isCreatingFolder: Bool = false
    @State private var newFolderName: String = ""
    @FocusState private var folderFieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            // Header Row: Serif wordmark + circular terracotta `+` CTA (long-press quick paper/template menu)
            HStack(spacing: 12) {
                Text("Notator")
                    .font(NotatorTokens.Typography.wordmark)
                    .tracking(-0.3)
                    .foregroundStyle(NotatorTokens.inkPrimary)

                Spacer()

                Menu {
                    Button {
                        store.createNotebook(title: "Untitled Note", surface: .warmAlabaster, template: .dotted)
                        onNoteCreated()
                    } label: {
                        Label("Dotted · Alabaster", systemImage: "circle.grid.3x3")
                    }
                    Button {
                        store.createNotebook(title: "Untitled Note", surface: .warmAlabaster, template: .ruledStandard)
                        onNoteCreated()
                    } label: {
                        Label("Ruled · Alabaster", systemImage: "text.justify.left")
                    }
                    Button {
                        store.createNotebook(title: "Untitled Note", surface: .purePaper, template: .blank)
                        onNoteCreated()
                    } label: {
                        Label("Blank · Pure Paper", systemImage: "doc")
                    }
                    Button {
                        store.createNotebook(title: "Untitled Note", surface: .sepia, template: .cornell)
                        onNoteCreated()
                    } label: {
                        Label("Cornell · Sepia", systemImage: "rectangle.split.2x1")
                    }
                    Button {
                        store.createNotebook(title: "Untitled Note", surface: .warmCharcoalDark, template: .grid)
                        onNoteCreated()
                    } label: {
                        Label("Grid · Dark Paper", systemImage: "grid")
                    }
                } label: {
                    ZStack {
                        Circle()
                            .fill(NotatorTokens.accentPrimary)
                            .frame(width: 36, height: 36)
                        Image(systemName: "plus")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Color.white)
                    }
                    .frame(width: NotatorTokens.Layout.minTouchTarget, height: NotatorTokens.Layout.minTouchTarget)
                } primaryAction: {
                    store.createNotebook(title: "Untitled Note", surface: .warmAlabaster, template: .dotted)
                    onNoteCreated()
                }
                .accessibilityLabel("New Note")
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 10)

            // Search Pill
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(NotatorTokens.inkMuted)
                TextField("Search notes", text: $store.searchQuery)
                    .font(NotatorTokens.Typography.controlLabel)
                    .foregroundStyle(NotatorTokens.inkPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onChange(of: store.searchQuery) { _, _ in
                        store.applyCurrentFilter()
                    }
                if !store.searchQuery.isEmpty {
                    Button {
                        store.searchQuery = ""
                        store.applyCurrentFilter()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(NotatorTokens.inkMuted)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(NotatorTokens.surfaceControl)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(NotatorTokens.borderHairline, lineWidth: 1)
            )
            .padding(.horizontal, 16)
            .padding(.bottom, 14)

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // Core Views
                    VStack(spacing: 2) {
                        sidebarRow(
                            title: "All Notes",
                            symbol: "doc.text",
                            count: store.allNotebooksCount,
                            filter: .allNotes
                        )
                        sidebarRow(
                            title: "Pinned",
                            symbol: "pin",
                            count: store.pinnedNotebooksCount,
                            filter: .pinned
                        )
                        sidebarRow(
                            title: "Recent",
                            symbol: "clock",
                            count: store.recentNotebooksCount,
                            filter: .recent
                        )
                    }

                    // Folders Section (with inline `+` on section header only)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Folders")
                                .font(NotatorTokens.Typography.metadata)
                                .textCase(.uppercase)
                                .foregroundStyle(NotatorTokens.inkMuted)
                            Spacer()
                            Button {
                                isCreatingFolder = true
                                newFolderName = ""
                                folderFieldFocused = true
                            } label: {
                                Image(systemName: "plus")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(NotatorTokens.inkSecondary)
                                    .frame(width: 32, height: 32)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("New Folder")
                        }
                        .padding(.horizontal, 10)

                        if isCreatingFolder {
                            HStack(spacing: 8) {
                                Image(systemName: "folder")
                                    .foregroundStyle(NotatorTokens.accentPrimary)
                                TextField("Folder name", text: $newFolderName)
                                    .font(NotatorTokens.Typography.sidebarSection)
                                    .focused($folderFieldFocused)
                                    .submitLabel(.done)
                                    .onSubmit { commitNewFolder() }
                                Button("Add") { commitNewFolder() }
                                    .font(NotatorTokens.Typography.controlLabel)
                                    .foregroundStyle(NotatorTokens.accentText)
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 44)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(NotatorTokens.surfaceControl)
                            )
                        }

                        ForEach(store.folders) { folder in
                            sidebarRow(
                                title: folder.name,
                                symbol: "folder",
                                count: folder.notebookCount,
                                filter: .folder(folder.id)
                            )
                            .contextMenu {
                                Button(role: .destructive) {
                                    store.deleteFolder(id: folder.id)
                                } label: {
                                    Label("Delete Folder", systemImage: "trash")
                                }
                            }
                        }
                    }

                    // Tags Section (compact horizontal wrapping `#tag` pills)
                    if !store.tags.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Tags")
                                .font(NotatorTokens.Typography.metadata)
                                .textCase(.uppercase)
                                .foregroundStyle(NotatorTokens.inkMuted)
                                .padding(.horizontal, 10)

                            FlowLayout(spacing: 6) {
                                ForEach(store.tags) { tag in
                                    let selected = store.activeFilter == .tag(tag.id)
                                    Button {
                                        store.activeFilter = selected ? .allNotes : .tag(tag.id)
                                        store.applyCurrentFilter()
                                        onSelectLibraryView()
                                    } label: {
                                        Text("#\(tag.name)")
                                            .font(NotatorTokens.Typography.tagPill)
                                            .foregroundStyle(selected ? NotatorTokens.accentText : NotatorTokens.inkSecondary)
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 6)
                                            .background(
                                                Capsule()
                                                    .fill(selected ? NotatorTokens.accentSubtle : NotatorTokens.surfaceControl)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 6)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 20)
            }
        }
        .background(NotatorTokens.surfaceSidebar.ignoresSafeArea())
    }

    private func sidebarRow(title: String, symbol: String, count: Int, filter: LibraryFilter) -> some View {
        let isSelected = store.activeFilter == filter
        return Button {
            store.activeFilter = filter
            store.applyCurrentFilter()
            onSelectLibraryView()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(isSelected ? NotatorTokens.accentPrimary : NotatorTokens.inkSecondary)
                    .frame(width: 22)

                Text(title)
                    .font(NotatorTokens.Typography.sidebarSection)
                    .foregroundStyle(isSelected ? NotatorTokens.inkPrimary : NotatorTokens.inkSecondary)
                    .lineLimit(1)

                Spacer()

                Text("\(count)")
                    .font(NotatorTokens.Typography.metadata)
                    .foregroundStyle(NotatorTokens.inkSecondary)
            }
            .padding(.horizontal, 10)
            .frame(minHeight: NotatorTokens.Layout.minTouchTarget)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isSelected ? NotatorTokens.accentSubtle : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func commitNewFolder() {
        let trimmed = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            store.createFolder(name: trimmed)
        }
        isCreatingFolder = false
        folderFieldFocused = false
        newFolderName = ""
    }
}

// MARK: - Lightweight Wrapping Flow Layout for `#tag` Pills

struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? 240
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x + size.width > maxWidth && x > 0 {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX && x > bounds.minX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
