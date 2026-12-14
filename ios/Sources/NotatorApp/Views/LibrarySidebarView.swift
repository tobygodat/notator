import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Claude-inspired calm collapsible sidebar (300pt ideal width / interactive overlay drawer in portrait).
/// Header row: Serif `Notator` wordmark + snappy terracotta `+` button (0ms tap quick-create, 190ms hold setup popover).
/// 42pt search pill, core views with `@Namespace` sliding selection pill, folders with 44x44pt `+`, and `#tag` pills.
struct LibrarySidebarView: View {
    @Bindable var store: NotatorStore
    var onSelectLibraryView: () -> Void
    var onNoteCreated: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var sidebarNamespace
    @State private var isCreatingFolder: Bool = false
    @State private var newFolderName: String = ""
    @State private var isPDFImporterPresented: Bool = false
    @State private var isBackupImporterPresented: Bool = false
    @State private var pendingRestoreBackupURL: URL? = nil
    @State private var exportedBackupShareItem: IdentifiableURL? = nil
    @FocusState private var folderFieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            // Header Row: Serif wordmark + instant 0ms tap / 190ms hold `+` CTA
            HStack(spacing: 12) {
                Text("Notator")
                    .font(NotatorTokens.Typography.wordmark)
                    .tracking(-0.3)
                    .foregroundStyle(NotatorTokens.inkPrimary)

                Spacer()

                QuickHoldNewNoteButton(
                    isSetupPresented: store.isNewNoteSetupPresented,
                    onQuickTap: {
                        store.isNewNoteSetupPresented = false
                        store.createNotebook(preset: store.defaultNewNotePreset)
                        onNoteCreated()
                    },
                    onHoldTriggered: {
                        withAnimation(
                            reduceMotion
                                ? .easeOut(duration: 0.14)
                                : .spring(duration: 0.18, bounce: 0.08)
                        ) {
                            store.isNewNoteSetupPresented = true
                        }
                    }
                )
                .contextMenu {
                    Button {
                        store.isNewNoteSetupPresented = false
                        store.createNotebook(preset: store.defaultNewNotePreset)
                        onNoteCreated()
                    } label: {
                        Label("New Note", systemImage: "plus")
                    }

                    Button {
                        store.isNewNoteSetupPresented = false
                        isPDFImporterPresented = true
                    } label: {
                        Label("Import PDF…", systemImage: "doc.badge.plus")
                    }
                }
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

            // Quiet footer row: optional iCloud sync status + Import PDF + Library Backup menu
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
                    Button {
                        store.isNewNoteSetupPresented = false
                        isPDFImporterPresented = true
                    } label: {
                        HStack(spacing: 12) {
                            if store.isImportingPDF {
                                ProgressView()
                                    .tint(NotatorTokens.accentPrimary)
                                    .frame(width: 24)
                            } else {
                                Image(systemName: "doc.badge.plus")
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(NotatorTokens.inkSecondary)
                                    .frame(width: 24)
                            }

                            Text(store.isImportingPDF ? "Importing PDF…" : "Import PDF")
                                .font(NotatorTokens.Typography.sidebarSection)
                                .foregroundStyle(NotatorTokens.inkPrimary)
                                .lineLimit(1)

                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .frame(minHeight: 46)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(NotatorRowPressStyle(cornerRadius: 12))
                    .disabled(store.isImportingPDF)
                    .accessibilityLabel("Import PDF as New Notebook")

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
            isPresented: $isPDFImporterPresented,
            allowedContentTypes: [.pdf],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                store.importPDFAsNewNotebook(from: url)
                if store.pdfImportError == nil {
                    onNoteCreated()
                }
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

// MARK: - Snappy 190ms Hold `+` New Note Button (0ms Tap Latency, Zero Native Context-Menu Lag)

private struct QuickHoldNewNoteButton: View {
    let isSetupPresented: Bool
    var onQuickTap: () -> Void
    var onHoldTriggered: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPressed: Bool = false
    @State private var holdProgress: CGFloat = 0
    @State private var isRebounding: Bool = false
    @State private var didTriggerHold: Bool = false
    @State private var pressActive: Bool = false
    @State private var holdTask: Task<Void, Never>? = nil
    @State private var reboundTask: Task<Void, Never>? = nil

    private var buttonScale: CGFloat {
        if reduceMotion { return 1.0 }
        if isRebounding { return 1.06 }
        if isPressed { return 0.90 }
        return 1.0
    }

    var body: some View {
        ZStack {
            // Subtle terracotta radial progress halo filling over 190ms hold
            Circle()
                .trim(from: 0, to: holdProgress)
                .stroke(
                    NotatorTokens.accentPrimary.opacity(0.65),
                    style: StrokeStyle(lineWidth: 2.5, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
                .frame(width: 44, height: 44)
                .opacity(holdProgress > 0.01 ? 1.0 : 0.0)

            Circle()
                .fill(isSetupPresented ? NotatorTokens.accentPressed : NotatorTokens.accentPrimary)
                .frame(width: 38, height: 38)

            Image(systemName: "plus")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Color.white)
                .rotationEffect(.degrees(isSetupPresented && !reduceMotion ? 45 : 0))
        }
        .scaleEffect(buttonScale)
        .frame(width: NotatorTokens.Layout.minTouchTarget, height: NotatorTokens.Layout.minTouchTarget)
        .contentShape(Rectangle())
        .popoverAnchor(.newNoteButton)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let drift = hypot(value.translation.width, value.translation.height)
                    if !pressActive {
                        pressActive = true
                        didTriggerHold = false
                        let medium = UIImpactFeedbackGenerator(style: .medium)
                        medium.prepare()

                        withAnimation(.easeOut(duration: 0.08)) {
                            isPressed = true
                        }
                        if !reduceMotion {
                            withAnimation(.linear(duration: 0.19)) {
                                holdProgress = 1.0
                            }
                        }

                        holdTask?.cancel()
                        holdTask = Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(190))
                            guard !Task.isCancelled, pressActive else { return }
                            didTriggerHold = true
                            medium.impactOccurred(intensity: 0.85)
                            withAnimation(.easeOut(duration: 0.08)) {
                                holdProgress = 0
                                isPressed = false
                                isRebounding = true
                            }
                            reboundTask?.cancel()
                            reboundTask = Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(90))
                                guard !Task.isCancelled else { return }
                                withAnimation(.spring(duration: 0.18, bounce: 0.08)) {
                                    isRebounding = false
                                }
                            }
                            onHoldTriggered()
                        }
                    } else if !didTriggerHold && drift >= 28 {
                        // Finger drifted away before 190ms -> cancel hold cleanly
                        cancelHoldState()
                    }
                }
                .onEnded { value in
                    let drift = hypot(value.translation.width, value.translation.height)
                    let wasHold = didTriggerHold
                    let wasActive = pressActive
                    cancelHoldState()
                    if wasActive && !wasHold && drift < 36 {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.45)
                        onQuickTap()
                    }
                }
        )
        .onDisappear {
            holdTask?.cancel()
            reboundTask?.cancel()
        }
        .accessibilityElement()
        .accessibilityLabel("New Note")
        .accessibilityHint("Tap to create a note immediately, or press and hold for paper and template options")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            onQuickTap()
        }
        .accessibilityAction(named: "New Note Options") {
            onHoldTriggered()
        }
    }

    private func cancelHoldState() {
        holdTask?.cancel()
        holdTask = nil
        pressActive = false
        didTriggerHold = false
        withAnimation(.easeOut(duration: 0.12)) {
            isPressed = false
            holdProgress = 0
        }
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
