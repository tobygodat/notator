import SwiftUI

/// Single minimal 44pt floating top pill row (Left: Sidebar + inline-renamable serif title;
/// Right: Undo / Redo / Page Counter / Overflow Menu). Adapts gracefully to iPad Split View / Slide Over.
struct FloatingTopBar: View {
    @Bindable var store: NotatorStore
    let availableWidth: CGFloat
    var onToggleSidebar: () -> Void
    var onExportPDF: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isEditingTitle: Bool = false
    @State private var draftTitle: String = ""
    @FocusState private var titleFieldFocused: Bool

    private var isCompactWidth: Bool { availableWidth < 520 }

    var body: some View {
        HStack(spacing: 12) {
            leftCapsule
            Spacer(minLength: 8)
            rightCapsule
        }
        .padding(.horizontal, NotatorTokens.Layout.chromeInset)
        .padding(.top, NotatorTokens.Layout.chromeInset)
    }

    // MARK: - Left Capsule (Sidebar + Editorial Serif Note Title)

    private var leftCapsule: some View {
        HStack(spacing: 4) {
            Button(action: onToggleSidebar) {
                Image(systemName: "sidebar.left")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(NotatorTokens.inkPrimary)
                    .frame(width: NotatorTokens.Layout.minTouchTarget, height: NotatorTokens.Layout.topPillHeight)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Toggle Library Sidebar")

            Rectangle()
                .fill(NotatorTokens.borderSubtle)
                .frame(width: 1, height: 18)

            if isEditingTitle {
                TextField("Note title", text: $draftTitle)
                    .font(NotatorTokens.Typography.noteTitlePill)
                    .foregroundStyle(NotatorTokens.inkPrimary)
                    .focused($titleFieldFocused)
                    .submitLabel(.done)
                    .frame(minWidth: 140, maxWidth: 260)
                    .padding(.horizontal, 10)
                    .onSubmit { commitInlineRename() }
                    .onChange(of: titleFieldFocused) { _, focused in
                        if !focused && isEditingTitle {
                            commitInlineRename()
                        }
                    }
            } else {
                Button {
                    draftTitle = store.activeNotebook?.title ?? ""
                    isEditingTitle = true
                    titleFieldFocused = true
                } label: {
                    CappedWidthLayout(maxWidth: isCompactWidth ? 160 : 280) {
                        Text(store.activeNotebook?.title ?? "Untitled Note")
                            .font(NotatorTokens.Typography.noteTitlePill)
                            .foregroundStyle(NotatorTokens.inkPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: NotatorTokens.Layout.topPillHeight)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Note Title, tap to rename")
            }
        }
        .padding(.trailing, 6)
        .frame(height: NotatorTokens.Layout.topPillHeight)
        .floatingPillSurface(cornerRadius: 22)
    }

    // MARK: - Right Capsule (Undo / Redo | Page Counter | Overflow Menu)

    private var rightCapsule: some View {
        HStack(spacing: 0) {
            // Undo (long-press = Redo when in compact Slide Over width)
            Button {
                store.performUndo()
            } label: {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(store.canUndo ? NotatorTokens.inkPrimary : NotatorTokens.inkMuted.opacity(0.35))
                    .frame(width: NotatorTokens.Layout.minTouchTarget, height: NotatorTokens.Layout.topPillHeight)
            }
            .buttonStyle(.plain)
            .disabled(!store.canUndo)
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.4).onEnded { _ in
                    if isCompactWidth && store.canRedo {
                        store.performRedo()
                    }
                }
            )
            .accessibilityLabel("Undo")

            if !isCompactWidth {
                Button {
                    store.performRedo()
                } label: {
                    Image(systemName: "arrow.uturn.forward")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(store.canRedo ? NotatorTokens.inkPrimary : NotatorTokens.inkMuted.opacity(0.35))
                        .frame(width: NotatorTokens.Layout.minTouchTarget, height: NotatorTokens.Layout.topPillHeight)
                }
                .buttonStyle(.plain)
                .disabled(!store.canRedo)
                .accessibilityLabel("Redo")

                dividerHairline

                // Page Indicator Pill (`3 / 12`) -> opens compact Page Settings popover
                Button {
                    withAnimation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion)) {
                        store.activePopover = store.activePopover == .pageSettings ? .none : .pageSettings
                    }
                } label: {
                    let count = max(store.activeNotebook?.pages.count ?? 1, 1)
                    let current = min(store.activePageIndex + 1, count)
                    Text("\(current) / \(count)")
                        .font(NotatorTokens.Typography.metadata)
                        .foregroundStyle(
                            store.activePopover == .pageSettings
                                ? NotatorTokens.accentText
                                : NotatorTokens.inkSecondary
                        )
                        .padding(.horizontal, 12)
                        .frame(minWidth: 52)
                        .frame(height: NotatorTokens.Layout.topPillHeight)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Pages and Paper Settings")
            }

            dividerHairline

            // Overflow menu (`•••`)
            Menu {
                if isCompactWidth {
                    Button {
                        withAnimation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion)) {
                            store.activePopover = .pageSettings
                        }
                    } label: {
                        let count = max(store.activeNotebook?.pages.count ?? 1, 1)
                        Label("Pages (\(store.activePageIndex + 1) / \(count))", systemImage: "doc.on.doc")
                    }
                    if store.canRedo {
                        Button {
                            store.performRedo()
                        } label: {
                            Label("Redo", systemImage: "arrow.uturn.forward")
                        }
                    }
                    Divider()
                }

                Button(action: onExportPDF) {
                    Label("Export PDF", systemImage: "square.and.arrow.up")
                }

                Divider()

                Toggle(isOn: $store.toolSettings.cleanInk) {
                    Label("Handwriting Smoothing", systemImage: "scribble.variable")
                }
                Toggle(isOn: $store.toolSettings.scribbleToEraseEnabled) {
                    Label("Scribble to Erase", systemImage: "eraser.line.dashed")
                }
                Toggle(isOn: $store.toolSettings.holdToSnapEnabled) {
                    Label("Hold to Snap Shapes", systemImage: "pentagon")
                }
                Toggle(isOn: $store.toolSettings.drawWithFinger) {
                    Label("Draw with Finger", systemImage: "hand.draw")
                }

                Divider()

                Toggle(isOn: $store.focusMode) {
                    Label("Focus Mode", systemImage: "eye.slash")
                }

                Button {
                    store.resetZoom()
                } label: {
                    Label("Fit Width (100%)", systemImage: "arrow.up.left.and.arrow.down.right")
                }

                Button {
                    withAnimation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion)) {
                        store.activePopover = .pageInfo
                    }
                } label: {
                    Label("Page Info", systemImage: "info.circle")
                }

                Divider()

                Button(role: .destructive) {
                    store.clearActivePage()
                } label: {
                    Label("Clear Page", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(NotatorTokens.inkPrimary)
                    .frame(width: NotatorTokens.Layout.minTouchTarget, height: NotatorTokens.Layout.topPillHeight)
            }
            .onChange(of: store.toolSettings) { _, _ in
                store.syncBrush()
            }
            .accessibilityLabel("More Options")
        }
        .padding(.horizontal, 4)
        .frame(height: NotatorTokens.Layout.topPillHeight)
        .floatingPillSurface(cornerRadius: 22)
    }

    private var dividerHairline: some View {
        Rectangle()
            .fill(NotatorTokens.borderSubtle)
            .frame(width: 1, height: 18)
    }

    private func commitInlineRename() {
        isEditingTitle = false
        titleFieldFocused = false
        if let id = store.activeNotebook?.id {
            store.renameNotebook(id: id, newTitle: draftTitle)
        }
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
