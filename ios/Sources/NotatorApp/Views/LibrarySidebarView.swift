import SwiftUI

struct LibrarySidebarView: View {
    @Bindable var store: NotatorStore
    var onSelectLibraryView: () -> Void
    var onNoteCreated: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var sidebarNamespace
    @State private var isCreatingFolder: Bool = false
    @State private var newFolderName: String = ""
    @State private var isBackupImporterPresented: Bool = false
    @State private var pendingRestoreBackupURL: URL? = nil
    @State private var exportedBackupShareItem: IdentifiableURL? = nil
    @FocusState private var folderFieldFocused: Bool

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
            // Quiet footer row: optional iCloud sync status and Library Backup menu
            VStack(spacing: 0) {
                Rectangle()
                    .fill(NotatorTokens.borderSubtle)
                    .frame(height: 1)

                if let syncLabel = store.coordinator.cloudSync.status.sidebarLabel {
                    HStack(spacing: 8) {
                        Image(systemName: store.coordinator.cloudSync.status.systemImage)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(syncStatusTint)
                            .frame(width: 20)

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
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(NotatorTokens.inkSecondary)
                            .frame(
                                width: NotatorTokens.Layout.minTouchTarget,
                                height: NotatorTokens.Layout.minTouchTarget
                            )
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Library Backup")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
        }
        .background(NotatorTokens.surfaceSidebar.ignoresSafeArea())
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
