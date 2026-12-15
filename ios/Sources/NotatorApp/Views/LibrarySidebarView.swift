import SwiftUI

struct LibrarySidebarView: View {
    @Bindable var store: NotatorStore
    var onSelectLibraryView: () -> Void
    var onNoteCreated: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.colorSchemeContrast) private var contrast
    @Namespace private var sidebarNamespace
    @State private var isCreatingFolder: Bool = false
    @State private var newFolderName: String = ""
    @State private var isBackupImporterPresented: Bool = false
    @State private var pendingRestoreBackupURL: URL? = nil
    @State private var exportedBackupShareItem: IdentifiableURL? = nil
    @State private var searchDebounceTask: Task<Void, Never>? = nil
    @FocusState private var searchFieldFocused: Bool
    @FocusState private var folderFieldFocused: Bool

    private var defaultBorderColor: Color {
        contrast == .increased ? NotatorTokens.borderHairlineHighContrast : NotatorTokens.borderHairline
    }

    private var defaultBorderWidth: CGFloat {
        contrast == .increased ? 1.5 : NotatorTokens.Layout.hairlineWidth
    }

    private var emphasizeSelection: Bool {
        contrast == .increased || differentiateWithoutColor
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Color.clear.frame(width: NotatorTokens.Layout.topPillHeight, height: NotatorTokens.Layout.topPillHeight)

                Text("Notator")
                    .font(NotatorTokens.Typography.wordmark)
                    .tracking(-0.3)
                    .foregroundStyle(NotatorTokens.inkPrimary)
                    .lineLimit(1)

                Spacer(minLength: 0)

                NewNoteButton(store: store, onNoteCreated: onNoteCreated) {
                    Image(systemName: "plus")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 38)
                        .background(Circle().fill(NotatorTokens.accentPrimary))
                        .frame(width: NotatorTokens.Layout.minTouchTarget, height: NotatorTokens.Layout.minTouchTarget)
                        .contentShape(Rectangle())
                }
            }
            .padding(.horizontal, NotatorTokens.Layout.chromeInset)
            .padding(.top, NotatorTokens.Layout.chromeInset)
            .padding(.bottom, 12)

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(searchFieldFocused ? NotatorTokens.accentPrimary : NotatorTokens.inkMuted)
                    .contentShape(Rectangle())
                    .onTapGesture { searchFieldFocused = true }
                    .accessibilityHidden(true)
                TextField("Search notes", text: $store.searchQuery)
                    .font(NotatorTokens.Typography.menuRow)
                    .foregroundStyle(NotatorTokens.inkPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($searchFieldFocused)
                    .submitLabel(.search)
                    .onSubmit { submitSearch() }
                    .onChange(of: store.searchQuery) { oldValue, newValue in
                        handleSearchQueryChange(from: oldValue, to: newValue)
                    }
                if !store.searchQuery.isEmpty {
                    Button {
                        store.searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.callout)
                            .foregroundStyle(NotatorTokens.inkMuted)
                            .frame(width: NotatorTokens.Layout.minTouchTarget, height: NotatorTokens.Layout.minTouchTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(NotatorPressButtonStyle())
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, store.searchQuery.isEmpty ? 14 : 2)
            .frame(height: NotatorTokens.Layout.minTouchTarget)
            .background(
                Capsule()
                    .fill(NotatorTokens.surfaceControl)
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        searchFieldFocused ? NotatorTokens.accentPrimary : defaultBorderColor,
                        lineWidth: searchFieldFocused ? 1.5 : defaultBorderWidth
                    )
            )
            .animation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion), value: searchFieldFocused)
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
                                withAnimation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion)) {
                                    if isCreatingFolder {
                                        if newFolderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                            cancelNewFolder()
                                        } else {
                                            folderFieldFocused = true
                                        }
                                    } else {
                                        newFolderName = ""
                                        isCreatingFolder = true
                                    }
                                }
                            } label: {
                                Image(systemName: "plus")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(NotatorTokens.inkSecondary)
                                    .frame(width: NotatorTokens.Layout.minTouchTarget, height: NotatorTokens.Layout.minTouchTarget)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(NotatorPressButtonStyle())
                            .accessibilityLabel("New Folder")
                        }
                        .padding(.leading, 10)

                        if isCreatingFolder {
                            let isFolderDraftEmpty = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            HStack(spacing: 8) {
                                Image(systemName: "folder")
                                    .font(.callout.weight(.medium))
                                    .foregroundStyle(NotatorTokens.accentPrimary)
                                    .accessibilityHidden(true)
                                TextField("Folder name", text: $newFolderName)
                                    .font(NotatorTokens.Typography.sidebarSection)
                                    .focused($folderFieldFocused)
                                    .submitLabel(.done)
                                    .onAppear { folderFieldFocused = true }
                                    .onSubmit { commitNewFolder() }
                                    .onKeyPress(.escape) {
                                        cancelNewFolder()
                                        return .handled
                                    }
                                    .onChange(of: folderFieldFocused) { _, focused in
                                        if !focused && isCreatingFolder && newFolderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                            cancelNewFolder()
                                        }
                                    }
                                Button {
                                    if isFolderDraftEmpty {
                                        cancelNewFolder()
                                    } else {
                                        commitNewFolder()
                                    }
                                } label: {
                                    Text(isFolderDraftEmpty ? "Cancel" : "Add")
                                        .font(NotatorTokens.Typography.menuRow)
                                        .foregroundStyle(isFolderDraftEmpty ? NotatorTokens.inkSecondary : NotatorTokens.accentText)
                                        .padding(.horizontal, 8)
                                        .frame(minWidth: NotatorTokens.Layout.minTouchTarget, minHeight: NotatorTokens.Layout.minTouchTarget)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(NotatorPressButtonStyle())
                            }
                            .padding(.leading, 12)
                            .padding(.trailing, 4)
                            .frame(height: 46)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(NotatorTokens.surfaceControl)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(
                                        folderFieldFocused ? NotatorTokens.accentPrimary : defaultBorderColor,
                                        lineWidth: folderFieldFocused ? 1.5 : defaultBorderWidth
                                    )
                            )
                            .transition(reduceMotion ? .opacity : .scale(scale: 0.96, anchor: .top).combined(with: .opacity))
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
                                    let selected = store.sidebarSelection == .tag(tag.id)
                                    Button {
                                        selectFilter(selected ? .allNotes : .tag(tag.id))
                                    } label: {
                                        Text("#\(tag.name)")
                                            .font(NotatorTokens.Typography.sectionLabel)
                                            .foregroundStyle(selected ? NotatorTokens.accentText : NotatorTokens.inkSecondary)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 8)
                                            .frame(minWidth: NotatorTokens.Layout.minTouchTarget, minHeight: 36)
                                            .background(
                                                Capsule()
                                                    .fill(selected ? NotatorTokens.accentSubtle : NotatorTokens.surfaceControl)
                                            )
                                            .overlay {
                                                if selected && emphasizeSelection {
                                                    Capsule()
                                                        .strokeBorder(
                                                            NotatorTokens.accentPrimary,
                                                            lineWidth: contrast == .increased ? 1.5 : 1
                                                        )
                                                }
                                            }
                                            .frame(minHeight: NotatorTokens.Layout.minTouchTarget)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(NotatorPressButtonStyle())
                                    .accessibilityAddTraits(selected ? .isSelected : [])
                                }
                            }
                            .padding(.horizontal, 6)
                        }
                    }
                }
                .animation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion), value: store.sidebarSelection)
                .padding(.horizontal, 10)
                .padding(.bottom, 20)
            }
            .scrollDismissesKeyboard(.interactively)

            // Quiet footer row: optional iCloud sync status + Import PDF + Library Backup menu
            VStack(spacing: 0) {
                Rectangle()
                    .fill(NotatorTokens.borderSubtle)
                    .frame(height: 1)

                if let syncLabel = store.coordinator.cloudSync.status.sidebarLabel {
                    HStack(spacing: 8) {
                        Image(systemName: store.coordinator.cloudSync.status.systemImage)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(syncStatusTint)
                            .frame(width: 20)
                            .accessibilityHidden(true)

                        Text(syncLabel)
                            .font(NotatorTokens.Typography.sectionLabel)
                            .foregroundStyle(NotatorTokens.inkSecondary)
                            .lineLimit(1)

                        Spacer()
                    }
                    .padding(.horizontal, 22)
                    .padding(.top, 8)
                    .padding(.bottom, 2)
                    .accessibilityElement(children: .combine)
                }

                HStack(spacing: 6) {
                    Spacer()
                    Menu {
                        Button {
                            if let url = store.exportLibraryBackup() {
                                exportedBackupShareItem = IdentifiableURL(url: url)
                            }
                        } label: {
                            Label("Export Backup…", systemImage: "square.and.arrow.up")
                        }

                        Button {
                            isBackupImporterPresented = true
                        } label: {
                            Label("Restore Backup…", systemImage: "arrow.counterclockwise")
                        }
                    } label: {
                        Image(systemName: "externaldrive")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(NotatorTokens.inkSecondary)
                            .frame(
                                width: NotatorTokens.Layout.minTouchTarget,
                                height: NotatorTokens.Layout.minTouchTarget
                            )
                            .contentShape(Rectangle())
                    }
                    .menuOrder(.fixed)
                    .accessibilityLabel("Library Backup")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
        }
        .background(NotatorTokens.surfaceSidebar.ignoresSafeArea())
        .onDisappear {
            // Closing the drawer during a debounce must still show the typed results.
            if searchDebounceTask != nil {
                cancelPendingSearch()
                if store.activeNotebook == nil { store.applyCurrentFilter() }
            }
        }
        .fileImporter(
            isPresented: $isBackupImporterPresented,
            allowedContentTypes: [.data],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                pendingRestoreBackupURL = url
            }
        }
        .sheet(item: $exportedBackupShareItem) { item in
            ActivityShareSheet(items: [item.url])
        }
        .confirmationDialog(
            "Restore Library Backup?",
            isPresented: Binding(
                get: { pendingRestoreBackupURL != nil },
                set: { if !$0 { pendingRestoreBackupURL = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Restore and Replace Library", role: .destructive) {
                if let url = pendingRestoreBackupURL {
                    pendingRestoreBackupURL = nil
                    _ = store.restoreLibraryBackup(from: url)
                }
            }
            Button("Cancel", role: .cancel) {
                pendingRestoreBackupURL = nil
            }
        } message: {
            Text("This replaces all notes, folders, tags, and imported PDFs on this device with the selected backup.")
        }
        .alert(
            "Backup Error",
            isPresented: Binding(
                get: { store.backupError != nil },
                set: { if !$0 { store.backupError = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                store.backupError = nil
            }
        } message: {
            if let error = store.backupError {
                Text(error)
            }
        }
        .alert(
            "PDF Import Failed",
            isPresented: Binding(
                get: { store.activeNotebook == nil && store.pdfImportError != nil },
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
    }

    private func sidebarRow(title: String, symbol: String, count: Int, filter: LibraryFilter) -> some View {
        let isSelected = store.sidebarSelection == filter
        return Button {
            selectFilter(filter)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(isSelected ? NotatorTokens.accentPrimary : NotatorTokens.inkSecondary)
                    .frame(width: 24)
                    .accessibilityHidden(true)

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
                        .overlay {
                            if emphasizeSelection {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(
                                        NotatorTokens.accentPrimary,
                                        lineWidth: contrast == .increased ? 1.5 : 1
                                    )
                            }
                        }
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
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func cancelPendingSearch() {
        searchDebounceTask?.cancel()
        searchDebounceTask = nil
    }

    private func selectFilter(_ filter: LibraryFilter) {
        cancelPendingSearch()
        searchFieldFocused = false
        store.activeFilter = filter
        onSelectLibraryView()
    }

    private func handleSearchQueryChange(from oldValue: String, to newValue: String) {
        let oldTrimmed = oldValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let newTrimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard oldTrimmed != newTrimmed else { return }

        cancelPendingSearch()

        // Skip filtering while the canvas covers the library; returning to the library applies `searchQuery`.
        guard store.activeNotebook == nil else { return }
        if newTrimmed.isEmpty {
            store.applyCurrentFilter()
            return
        }
        searchDebounceTask = Task {
            do {
                try await Task.sleep(for: .milliseconds(100))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            searchDebounceTask = nil
            if store.activeNotebook == nil { store.applyCurrentFilter() }
        }
    }

    private func submitSearch() {
        cancelPendingSearch()
        searchFieldFocused = false
        onSelectLibraryView()
    }

    private var syncStatusTint: Color {
        switch store.coordinator.cloudSync.status {
        case .quotaExceeded, .error:
            NotatorTokens.semanticDestructive
        case .synced:
            NotatorTokens.semanticSuccess
        case .syncing:
            NotatorTokens.accentPrimary
        default:
            NotatorTokens.inkSecondary
        }
    }

    private func cancelNewFolder() {
        withAnimation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion)) {
            isCreatingFolder = false
        }
        folderFieldFocused = false
        newFolderName = ""
    }

    private func commitNewFolder() {
        let trimmed = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            store.createFolder(name: trimmed)
        }
        cancelNewFolder()
    }
}

// MARK: - Lightweight Wrapping Flow Layout for `#tag` Pills

struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    private func itemSize(for subview: LayoutSubview, maxWidth: CGFloat) -> CGSize {
        let fitted = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
        return CGSize(width: min(fitted.width, maxWidth), height: fitted.height)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = max(proposal.width ?? 240, 0)
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = itemSize(for: subview, maxWidth: maxWidth)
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
        let maxWidth = max(bounds.width, 0)
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = itemSize(for: subview, maxWidth: maxWidth)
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
