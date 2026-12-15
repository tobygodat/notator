import SwiftUI

/// Single minimal 48pt floating top pill row (Left: Sidebar + inline-renamable serif title;
/// Right: Undo / Redo / Page Counter / Custom Anchored Overflow Menu).
/// Uses zero-blur high-opacity warm Claude surfaces to eliminate 120Hz WindowServer blur contention.
struct FloatingTopBar: View {
    @Bindable var store: NotatorStore
    let availableWidth: CGFloat
    let reservesSidebarToggle: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var editingNotebookID: String?
    @State private var draftTitle: String = ""
    @FocusState private var titleFieldFocused: Bool
    @State private var didHoldToRedo = false

    private var isCompactWidth: Bool { availableWidth < 520 }
    private var isEditingTitle: Bool { editingNotebookID != nil }

    private var isOverflowHighlightActive: Bool {
        store.activePopover == .overflowMenu || store.activePopover == .pageInfo(fromOverflow: true)
    }

    var body: some View {
        let topDock = store.dockEdge == .top
        let shared = topDock && availableWidth >= DockPlacement.sharedRowWidth
        HStack(spacing: isCompactWidth ? 4 : 12) {
            leftCapsule
                .frame(maxWidth: shared ? 246 : nil, alignment: .leading)
            Spacer(minLength: 8)
            rightCapsule
                .frame(maxWidth: shared ? 246 : nil, alignment: .trailing)
        }
        .padding(.horizontal, NotatorTokens.Layout.chromeInset)
        .padding(.top, NotatorTokens.Layout.chromeInset)
        .onChange(of: store.activeNotebook?.id) { _, _ in editingNotebookID = nil }
    }

    // MARK: - Left Capsule (Sidebar + Editorial Serif Note Title)

    private var leftCapsule: some View {
        HStack(spacing: 4) {
            if reservesSidebarToggle {
                Color.clear.frame(width: NotatorTokens.Layout.minTouchTarget)
                dividerHairline
            }

            if isEditingTitle {
                TextField("Note title", text: $draftTitle)
                    .font(NotatorTokens.Typography.noteTitlePill)
                    .foregroundStyle(NotatorTokens.inkPrimary)
                    .focused($titleFieldFocused)
                    .submitLabel(.done)
                    .frame(minWidth: isCompactWidth || (store.dockEdge == .top && availableWidth >= DockPlacement.sharedRowWidth) ? 44 : 150, maxWidth: isCompactWidth ? 180 : 320)
                    .padding(.leading, 12)
                    .padding(.trailing, 14)
                    .onSubmit { commitInlineRename() }
                    .onChange(of: titleFieldFocused) { _, focused in
                        if !focused && isEditingTitle {
                            commitInlineRename()
                        }
                    }
            } else {
                Button {
                    draftTitle = store.activeNotebook?.title ?? ""
                    editingNotebookID = store.activeNotebook?.id
                    titleFieldFocused = true
                } label: {
                    CappedWidthLayout(maxWidth: isCompactWidth ? 168 : 340) {
                        Text(store.activeNotebook?.title ?? "Untitled Note")
                            .font(NotatorTokens.Typography.noteTitlePill)
                            .foregroundStyle(NotatorTokens.inkPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .padding(.leading, 12)
                    .padding(.trailing, store.notebookShortcuts.isEmpty ? 14 : 4)
                    .frame(minWidth: NotatorTokens.Layout.minTouchTarget, minHeight: NotatorTokens.Layout.topPillHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(NotatorPressButtonStyle(scale: 0.98))
                .accessibilityLabel(store.activeNotebook?.title ?? "Untitled Note")
                .accessibilityHint("Rename this notebook")
                if !store.notebookShortcuts.isEmpty {
                    recentNotebooks
                }
            }
        }
        .padding(.trailing, 6)
        .frame(height: NotatorTokens.Layout.topPillHeight)
        .floatingPillSurface(cornerRadius: NotatorTokens.Layout.topPillRadius)
    }

    private var recentNotebooks: some View {
        Menu {
            Section("Switch Notebook") {
                ForEach(store.notebookShortcuts) { notebook in
                    Button {
                        store.switchNotebook(to: notebook.id)
                    } label: {
                        let template = NotatorTokens.PaperTemplate(rawValue: notebook.template)
                        Label(notebook.title, systemImage: template?.symbolName ?? "book.closed")
                    }
                }
            }
        } label: {
            Image(systemName: "chevron.down")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(NotatorTokens.inkSecondary)
                .frame(width: NotatorTokens.Layout.minTouchTarget, height: NotatorTokens.Layout.topPillHeight)
                .contentShape(Rectangle())
        }
        .menuOrder(.fixed)
        .disabled(store.isBenchmarkRunning || store.isImportingPDF || store.isPencilLatencyRecording || store.isPencilLatencyFinalizing)
        .accessibilityLabel("Switch notebooks")
        .accessibilityHint("Choose a recently opened notebook")
    }

    // MARK: - Right Capsule (Undo / Redo | Page Counter | Custom Anchored Overflow Menu)

    private var rightCapsule: some View {
        HStack(spacing: 0) {
            // Undo (long-press = Redo when in compact Slide Over width)
            Button {
                // Releasing a completed hold also fires the button, which would undo the redo.
                if didHoldToRedo {
                    didHoldToRedo = false
                } else if store.canUndo {
                    store.performUndo()
                }
            } label: {
                HistoryGlyph(redo: false, available: store.canUndo)
            }
            .buttonStyle(InstrumentPressStyle())
            .disabled(!store.canUndo && !(isCompactWidth && store.canRedo))
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.4)
                    .onChanged { _ in didHoldToRedo = false }
                    .onEnded { _ in
                        if isCompactWidth && store.canRedo {
                            didHoldToRedo = true
                            store.performRedo()
                        }
                    }
            )
            .accessibilityLabel("Undo")
            .accessibilityActions {
                if isCompactWidth && store.canRedo {
                    Button("Redo") { store.performRedo() }
                }
            }

            if !isCompactWidth {
                Button {
                    store.performRedo()
                } label: {
                    HistoryGlyph(redo: true, available: store.canRedo)
                }
                .buttonStyle(InstrumentPressStyle())
                .disabled(!store.canRedo)
                .accessibilityLabel("Redo")

                dividerHairline

                // Page Indicator Pill (`3 / 12`) -> opens anchored Page Settings popover
                let isPageOpen = store.activePopover == .pageSettings
                Button {
                    let closing = isPageOpen
                    withAnimation(
                        closing
                            ? NotatorTokens.Motion.popoverOut(reduceMotion: reduceMotion)
                            : NotatorTokens.Motion.popoverIn(reduceMotion: reduceMotion)
                    ) {
                        store.activePopover = closing ? .none : .pageSettings
                    }
                } label: {
                    let count = max(store.activeNotebook?.pages.count ?? 1, 1)
                    let current = min(store.activePageIndex + 1, count)
                    Text("\(current) / \(count)")
                        .font(NotatorTokens.Typography.numericReadout)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .foregroundStyle(isPageOpen ? NotatorTokens.accentText : NotatorTokens.inkSecondary)
                        .padding(.horizontal, 12)
                        .frame(minWidth: 64)
                        .frame(height: 34)
                        .background(
                            Capsule()
                                .fill(isPageOpen ? NotatorTokens.accentSubtle : .clear)
                        )
                        .padding(.horizontal, 4)
                        .frame(height: NotatorTokens.Layout.topPillHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(NotatorPressButtonStyle())
                .popoverAnchor(.pagePill)
                .accessibilityLabel("Pages and Paper Settings")
            }

            dividerHairline

            if let share = store.agentShare {
                Button {
                    store.dismissPopoverIfNeeded()
                    share.selecting = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "rectangle.dashed")
                        if availableWidth >= 880 {
                            Text("Check Answer").lineLimit(1)
                        }
                    }
                    .font(NotatorTokens.Typography.controlLabel)
                    .padding(.horizontal, 10)
                    .frame(minWidth: 36, minHeight: 36)
                    .foregroundStyle(NotatorTokens.accentText)
                    .background(NotatorTokens.accentSubtle, in: Capsule())
                    .frame(minWidth: 44, minHeight: 48)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Check Answer")
                .disabled(!share.ready || share.checking)
                .accessibilityHint("Drag around your answer or choose the whole page.")
            }

            // Custom Anchored Overflow Menu Trigger (`•••`)
            Button {
                let closing = isOverflowHighlightActive
                withAnimation(
                    closing
                        ? NotatorTokens.Motion.popoverOut(reduceMotion: reduceMotion)
                        : NotatorTokens.Motion.popoverIn(reduceMotion: reduceMotion)
                ) {
                    store.activePopover = closing ? .none : .overflowMenu
                }
            } label: {
                ZStack {
                    if isOverflowHighlightActive {
                        Circle()
                            .fill(NotatorTokens.accentSubtle)
                            .frame(width: 36, height: 36)
                    }
                    HStack(spacing: 3) {
                        ForEach(-1...1, id: \.self) { index in
                            Circle().frame(width: 3.5, height: 3.5)
                                .offset(x: isOverflowHighlightActive && !reduceMotion ? CGFloat(index) : 0)
                        }
                    }
                    .foregroundStyle(isOverflowHighlightActive ? NotatorTokens.accentPrimary : NotatorTokens.inkPrimary)
                    .accessibilityHidden(true)
                }
                .frame(width: NotatorTokens.Layout.minTouchTarget, height: NotatorTokens.Layout.topPillHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(NotatorPressButtonStyle())
            .popoverAnchor(.overflowMenu)
            .accessibilityLabel("More Options")
            .accessibilityAddTraits(isOverflowHighlightActive ? .isSelected : [])
        }
        .padding(.horizontal, 4)
        .frame(height: NotatorTokens.Layout.topPillHeight)
        .floatingPillSurface(cornerRadius: NotatorTokens.Layout.topPillRadius)
    }

    private var dividerHairline: some View {
        Rectangle()
            .fill(NotatorTokens.borderSubtle)
            .frame(width: 1, height: 20)
    }

    private func commitInlineRename() {
        let id = editingNotebookID
        editingNotebookID = nil
        titleFieldFocused = false
        guard let id, store.activeNotebook?.id == id else { return }
        store.renameNotebook(id: id, newTitle: draftTitle)
    }
}

/// Proposes at most `maxWidth` to its child while hugging the child's intrinsic width when shorter.
private struct CappedWidthLayout: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let cappedWidth = min(proposal.width ?? maxWidth, maxWidth)
        return child.sizeThatFits(ProposedViewSize(width: cappedWidth, height: proposal.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        child.place(
            at: CGPoint(x: bounds.minX, y: bounds.midY),
            anchor: .leading,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}
