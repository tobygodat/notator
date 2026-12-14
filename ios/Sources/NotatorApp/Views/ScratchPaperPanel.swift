import SwiftUI

/// On narrow windows keep the main page and scratch sheet at writing width by stacking them.
struct ScratchPaperLayout {
    let trailing: CGFloat
    let bottom: CGFloat
    let insets: EdgeInsets

    init(size: CGSize, dock: DockEdge) {
        let stacked = size.width < 680
        trailing = stacked ? 0 : min(560, floor(size.width * 0.4))
        bottom = stacked ? min(480, floor(size.height * 0.46)) : 0
        let inset = NotatorTokens.Layout.chromeInset
        let dockSpace = NotatorTokens.Layout.penDockHeight + inset * 2
        let topBar = NotatorTokens.Layout.topPillHeight + inset * 2
        insets = EdgeInsets(
            top: stacked ? 0 : (dock == .top ? DockPlacement.topInset(width: size.width) + dockSpace : topBar),
            leading: stacked && dock == .left ? dockSpace : 0,
            bottom: dock == .bottom ? dockSpace : 0,
            trailing: dock == .right ? dockSpace : 0
        )
    }
}

struct ScratchPaperPanel: View {
    let store: NotatorStore
    let paper: NotatorStore
    let layout: ScratchPaperLayout

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Text("Scratch Paper")
                    .font(NotatorTokens.Typography.menuRow)
                    .foregroundStyle(NotatorTokens.inkSecondary)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                control("Undo on scratch paper", "arrow.uturn.backward", enabled: paper.canUndo) { paper.performUndo() }
                control("Redo on scratch paper", "arrow.uturn.forward", enabled: paper.canRedo) { paper.performRedo() }
                control("Close scratch paper", "xmark") { store.closeScratchPaper() }
                    .accessibilityHint("Your scratch paper stays with this notebook.")
            }
            .padding(.leading, 16)
            .padding(.trailing, 6)

            if let page = paper.activePage {
                InkCanvasRepresentable(
                    store: paper,
                    page: page,
                    toolSettings: paper.toolSettings,
                    dockEdge: .bottom,
                    canvasRevision: paper.canvasRevision
                )
                .id(page.notebookId)
                .clipped()
                .accessibilityLabel("Scratch paper canvas")
            }
        }
        .padding(layout.insets)
        .frame(width: layout.trailing > 0 ? layout.trailing : nil, height: layout.bottom > 0 ? layout.bottom : nil)
        .background(NotatorTokens.surfaceDesk)
        .overlay(alignment: .topLeading) {
            if layout.trailing > 0 {
                Rectangle().fill(NotatorTokens.borderSubtle).frame(width: 1)
            } else {
                Rectangle().fill(NotatorTokens.borderSubtle).frame(height: 1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
    }

    private func control(
        _ label: String,
        _ icon: String,
        enabled: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.body.weight(.medium))
                .foregroundStyle(enabled ? NotatorTokens.inkPrimary : NotatorTokens.inkMuted.opacity(0.35))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(NotatorPressButtonStyle())
        .disabled(!enabled)
        .accessibilityLabel(Text(label))
    }
}
