import SwiftUI

extension PenQuickPreset {
    func color(on surface: NotatorTokens.PaperSurface) -> Color {
        if let customInkRGBA8 { return Color.fromPackedRGBA8(customInkRGBA8) }
        let swatches = NotatorTokens.inkSwatches
        return swatches[min(max(inkSwatchIndex, 0), swatches.count - 1)].color(for: surface)
    }
}

struct PenGallery: View {
    @Bindable var store: NotatorStore
    @State private var naming = false
    @State private var name = ""
    @State private var editingID: String?
    @State private var deleting: PenQuickPreset?

    var body: some View {
        VStack(spacing: 2) {
            Button {
                editingID = nil
                name = ""
                naming = true
            } label: {
                Label("Save Current Pen", systemImage: "plus")
                    .foregroundStyle(NotatorTokens.accentText)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            ForEach(Array(store.toolSettings.penPresets.enumerated()), id: \.element.id) { index, pen in
                row(pen, index: index)
            }
        }
        .buttonStyle(NotatorPressButtonStyle())
        .alert(editingID == nil ? "Save Current Pen" : "Rename Pen", isPresented: $naming) {
            TextField("Pen name", text: $name)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                if let editingID {
                    if let index = store.toolSettings.penPresets.firstIndex(where: { $0.id == editingID }) {
                        store.toolSettings.penPresets[index].name = trimmed
                    }
                } else {
                    store.toolSettings.addPen(named: trimmed)
                }
            }
            .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("Delete \(deleting?.name ?? "pen") from the gallery?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), presenting: deleting) { pen in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                if let index = store.toolSettings.penPresets.firstIndex(where: { $0.id == pen.id }) {
                    store.toolSettings.removePen(at: index)
                }
            }
        }
    }

    private func row(_ pen: PenQuickPreset, index: Int) -> some View {
        let pinned = pen.onToolbar == true
        let surface = store.activePage?.paperSurface ?? .warmAlabaster
        return HStack(spacing: 0) {
            Button {
                store.applyPenPreset(at: index)
            } label: {
                HStack {
                    Circle().fill(pen.color(on: surface)).frame(width: 16, height: 16)
                        .overlay(Circle().strokeBorder(NotatorTokens.borderHairline))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(pen.name).lineLimit(1)
                        Text("\(pen.penTip.displayName) · \(StrokeWidthControl.label(pen.widthMm))")
                            .font(NotatorTokens.Typography.sectionLabel)
                            .foregroundStyle(NotatorTokens.inkSecondary)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityHint("Use this pen")
            Button {
                store.toolSettings.penPresets[index].onToolbar = !pinned
            } label: {
                Image(systemName: pinned ? "pin.fill" : "pin")
                    .foregroundStyle(pinned ? NotatorTokens.accentText : NotatorTokens.inkSecondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(pinned ? "Remove \(pen.name) from toolbar" : "Pin \(pen.name) to toolbar")
            Menu {
                Button("Replace with Current Pen", systemImage: "arrow.triangle.2.circlepath") {
                    store.saveCurrentAsPenPreset(at: index)
                }
                Button("Rename", systemImage: "pencil") {
                    editingID = pen.id
                    name = pen.name
                    naming = true
                }
                Button("Delete from Gallery", systemImage: "trash", role: .destructive) { deleting = pen }
            } label: {
                Image(systemName: "ellipsis")
                    .foregroundStyle(NotatorTokens.inkSecondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .menuOrder(.fixed)
            .accessibilityLabel("Edit \(pen.name)")
        }
    }
}
