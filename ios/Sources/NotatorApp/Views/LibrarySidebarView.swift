import SwiftUI

/// Claude-inspired calm collapsible sidebar (300pt ideal width / interactive overlay drawer in portrait).
/// Header row: Serif `Notator` wordmark + instant terracotta `+` button with `.contextMenu` presets.
/// 42pt search pill, core views with `@Namespace` sliding selection pill, folders with 44x44pt `+`, and `#tag` pills.
struct LibrarySidebarView: View {
    @Bindable var store: NotatorStore
    var onSelectLibraryView: () -> Void
    var onNoteCreated: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var sidebarNamespace
    @State private var isCreatingFolder: Bool = false
    @State private var newFolderName: String = ""
    @FocusState private var folderFieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            // Header Row: Serif wordmark + instant 0ms tap `+` CTA (long-press contextMenu for presets)
            HStack(spacing: 12) {
                Text("Notator")
                    .font(NotatorTokens.Typography.wordmark)
                    .tracking(-0.3)
                    .foregroundStyle(NotatorTokens.inkPrimary)

                Spacer()

                Button {
                    store.createNotebook(title: "Untitled Note", surface: .warmAlabaster, template: .dotted)
                    onNoteCreated()
                } label: {
                    ZStack {
                        Circle()
                            .fill(NotatorTokens.accentPrimary)
                            .frame(width: 38, height: 38)
                        Image(systemName: "plus")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(Color.white)
                    }
                    .frame(width: NotatorTokens.Layout.minTouchTarget, height: NotatorTokens.Layout.minTouchTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(NotatorPressButtonStyle())
                .contextMenu {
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
                }
                .accessibilityLabel("New Note")
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 12)

            // Search Pill (42pt height, 21pt corner radius)
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(NotatorTokens.inkMuted)
                TextField("Search notes", text: $store.searchQuery)
                    .font(NotatorTokens.Typography.menuRow)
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
                            .font(.system(size: 16))
                            .foregroundStyle(NotatorTokens.inkMuted)
                            .frame(width: 32, height: 32)
                    }
                    .buttonStyle(NotatorPressButtonStyle())
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 42)
            .background(
                RoundedRectangle(cornerRadius: 21, style: .continuous)
                    .fill(NotatorTokens.surfaceControl)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 21, style: .continuous)
                    .strokeBorder(NotatorTokens.borderHairline, lineWidth: 1)
            )
            .padding(.horizontal, 16)
            .padding(.bottom, 16)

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

                    // Folders Section (with 44x44pt `+` on section header)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Folders")
                                .font(NotatorTokens.Typography.sectionLabel)
                                .textCase(.uppercase)
                                .foregroundStyle(NotatorTokens.inkMuted)
                            Spacer()
                            Button {
                                isCreatingFolder = true
                                newFolderName = ""
                                folderFieldFocused = true
                            } label: {
                                Image(systemName: "plus")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(NotatorTokens.inkSecondary)
                                    .frame(width: NotatorTokens.Layout.minTouchTarget, height: NotatorTokens.Layout.minTouchTarget)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(NotatorPressButtonStyle())
                            .accessibilityLabel("New Folder")
                        }
                        .padding(.leading, 10)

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
                                    .font(NotatorTokens.Typography.menuRow)
                                    .foregroundStyle(NotatorTokens.accentText)
                                    .buttonStyle(NotatorPressButtonStyle())
                            }
                            .padding(.horizontal, 12)
                            .frame(height: 46)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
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
                                .font(NotatorTokens.Typography.sectionLabel)
                                .textCase(.uppercase)
                                .foregroundStyle(NotatorTokens.inkMuted)
                                .padding(.horizontal, 10)

                            FlowLayout(spacing: 8) {
                                ForEach(store.tags) { tag in
                                    let selected = store.activeFilter == .tag(tag.id)
                                    Button {
                                        withAnimation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion)) {
                                            store.activeFilter = selected ? .allNotes : .tag(tag.id)
                                        }
                                        store.applyCurrentFilter()
                                        onSelectLibraryView()
                                    } label: {
                                        Text("#\(tag.name)")
                                            .font(NotatorTokens.Typography.sectionLabel)
                                            .foregroundStyle(selected ? NotatorTokens.accentText : NotatorTokens.inkSecondary)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 8)
                                            .background(
                                                Capsule()
                                                    .fill(selected ? NotatorTokens.accentSubtle : NotatorTokens.surfaceControl)
                                            )
                                    }
                                    .buttonStyle(NotatorPressButtonStyle())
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
            withAnimation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion)) {
                store.activeFilter = filter
            }
            store.applyCurrentFilter()
            onSelectLibraryView()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(isSelected ? NotatorTokens.accentPrimary : NotatorTokens.inkSecondary)
                    .frame(width: 24)

                Text(title)
                    .font(NotatorTokens.Typography.sidebarSection)
                    .foregroundStyle(isSelected ? NotatorTokens.inkPrimary : NotatorTokens.inkSecondary)
                    .lineLimit(1)

                Spacer()

                Text("\(count)")
                    .font(NotatorTokens.Typography.numericReadout)
                    .foregroundStyle(NotatorTokens.inkSecondary)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 46)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(NotatorTokens.accentSubtle)
                        .modifier(OptionalMatchedGeometry(
                            id: "activeSidebarRow",
                            namespace: sidebarNamespace,
                            enabled: !reduceMotion
                        ))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(NotatorRowPressStyle(cornerRadius: 12))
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
