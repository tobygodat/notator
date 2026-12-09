import CNotatorCore
import SwiftUI
import UIKit

// MARK: - Bounded Raster Thumbnail Cache (Color-Batched CGMutablePath -> UIImage)

@MainActor
final class PageThumbnailCache {
    static let shared = PageThumbnailCache()

    private let cache = NSCache<NSString, UIImage>()
    private var memoryObserver: NSObjectProtocol?

    private init() {
        cache.countLimit = 64
        cache.totalCostLimit = 24 * 1024 * 1024 // 24 MB cap
        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.invalidateAll()
            }
        }
    }

    func invalidateAll() {
        cache.removeAllObjects()
    }

    func thumbnail(
        bridge: NotatorBridge,
        pageId: String?,
        surface: NotatorTokens.PaperSurface,
        template: NotatorTokens.PaperTemplate,
        widthPt: Float,
        heightPt: Float,
        revision: Int,
        pointSize: CGSize,
        displayScale: CGFloat
    ) -> UIImage {
        let w = max(Int(round(pointSize.width)), 16)
        let h = max(Int(round(pointSize.height)), 16)
        let scale = min(max(displayScale, 1.0), 2.0)
        let pixelW = Int(round(CGFloat(w) * scale))
        let pixelH = Int(round(CGFloat(h) * scale))

        let key = "\(pageId ?? "empty")|\(revision)|\(surface.rawValue)|\(template.rawValue)|\(pixelW)x\(pixelH)" as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }

        let size = CGSize(width: w, height: h)
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true

        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let image = renderer.image { ctx in
            let cg = ctx.cgContext
            let rect = CGRect(origin: .zero, size: size)
            cg.setFillColor(surface.fillUIColor.cgColor)
            cg.fill(rect)

            let scaleX = size.width / CGFloat(max(widthPt, 1))
            let scaleY = size.height / CGFloat(max(heightPt, 1))
            let uniformScale = min(scaleX, scaleY)

            drawMiniTemplate(
                in: cg,
                size: size,
                scale: uniformScale,
                surface: surface,
                template: template
            )

            if let pageId {
                // 1. Highlighters behind ink (color-batched CGMutablePath per color run)
                let hlVerts = bridge.copyThumbnailVertices(pageId: pageId, pass: NOTATOR_PASS_HIGHLIGHTER)
                if hlVerts.count >= 3 {
                    cg.saveGState()
                    cg.setBlendMode(surface.isDark ? .screen : .multiply)
                    drawBatchedTriangles(
                        hlVerts,
                        in: cg,
                        scaleX: scaleX,
                        scaleY: scaleY,
                        paperIsDark: surface.isDark,
                        adaptNeutralInk: false
                    )
                    cg.restoreGState()
                }

                // 2. Pen & Graphite Pencil on top (with adaptive Obsidian <-> Warm Ivory transform)
                let inkVerts = bridge.copyThumbnailVertices(pageId: pageId, pass: NOTATOR_PASS_INK)
                if inkVerts.count >= 3 {
                    drawBatchedTriangles(
                        inkVerts,
                        in: cg,
                        scaleX: scaleX,
                        scaleY: scaleY,
                        paperIsDark: surface.isDark,
                        adaptNeutralInk: true
                    )
                }
            }
        }

        cache.setObject(image, forKey: key, cost: pixelW * pixelH * 4)
        return image
    }

    private func drawMiniTemplate(
        in cg: CGContext,
        size: CGSize,
        scale: CGFloat,
        surface: NotatorTokens.PaperSurface,
        template: NotatorTokens.PaperTemplate
    ) {
        let sp = CGFloat(template.spacingPoints) * scale
        guard template != .blank, sp >= 2.5 else { return }

        cg.saveGState()
        let ruleCG = surface.ruleUIColor.cgColor
        let marginCG = surface.marginUIColor.cgColor

        switch template {
        case .blank:
            break
        case .dotted:
            let path = CGMutablePath()
            let step = max(sp, 6)
            var y = step
            while y < size.height - step * 0.5 {
                var x = step
                while x < size.width - step * 0.5 {
                    path.addEllipse(in: CGRect(x: x - 0.6, y: y - 0.6, width: 1.2, height: 1.2))
                    x += step
                }
                y += step
            }
            cg.setFillColor(ruleCG)
            cg.addPath(path)
            cg.fillPath()
        case .ruledNarrow, .ruledStandard:
            let rules = CGMutablePath()
            let top = max(64 * scale, 10)
            let step = max(sp, 4)
            var y = top
            while y < size.height - 6 {
                rules.move(to: CGPoint(x: 0, y: y))
                rules.addLine(to: CGPoint(x: size.width, y: y))
                y += step
            }
            cg.setStrokeColor(ruleCG)
            cg.setLineWidth(0.5)
            cg.addPath(rules)
            cg.strokePath()

            let mx = 68 * scale
            cg.setStrokeColor(marginCG)
            cg.setLineWidth(0.6)
            cg.move(to: CGPoint(x: mx, y: 0))
            cg.addLine(to: CGPoint(x: mx, y: size.height))
            cg.strokePath()
        case .grid:
            let grid = CGMutablePath()
            let step = max(sp, 5)
            var x = step
            while x < size.width {
                grid.move(to: CGPoint(x: x, y: 0))
                grid.addLine(to: CGPoint(x: x, y: size.height))
                x += step
            }
            var y = step
            while y < size.height {
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: size.width, y: y))
                y += step
            }
            cg.setStrokeColor(ruleCG)
            cg.setLineWidth(0.45)
            cg.addPath(grid)
            cg.strokePath()
        case .cornell:
            let headerY = 76 * scale
            let summaryY = size.height - 126 * scale
            let cueX = min(176 * scale, size.width * 0.29)
            let step = max(sp, 4)
            let rules = CGMutablePath()
            var y = headerY + step
            while y < size.height - 4 {
                let startX = y >= summaryY ? 0 : cueX
                rules.move(to: CGPoint(x: startX, y: y))
                rules.addLine(to: CGPoint(x: size.width, y: y))
                y += step
            }
            cg.setStrokeColor(ruleCG)
            cg.setLineWidth(0.45)
            cg.addPath(rules)
            cg.strokePath()

            let div = CGMutablePath()
            div.move(to: CGPoint(x: 0, y: headerY))
            div.addLine(to: CGPoint(x: size.width, y: headerY))
            div.move(to: CGPoint(x: 0, y: summaryY))
            div.addLine(to: CGPoint(x: size.width, y: summaryY))
            div.move(to: CGPoint(x: cueX, y: headerY))
            div.addLine(to: CGPoint(x: cueX, y: summaryY))
            cg.setStrokeColor(marginCG)
            cg.setLineWidth(0.6)
            cg.addPath(div)
            cg.strokePath()
        }

        cg.restoreGState()
    }

    /// Batches contiguous same-color triangles into a single `CGMutablePath` per color run
    /// (one CoreGraphics fill call per stroke/color instead of one per triangle).
    private func drawBatchedTriangles(
        _ verts: [NotatorInkVertex],
        in cg: CGContext,
        scaleX: CGFloat,
        scaleY: CGFloat,
        paperIsDark: Bool,
        adaptNeutralInk: Bool
    ) {
        guard verts.count >= 3 else { return }

        var batchPath = CGMutablePath()
        var currentKey: UInt32 = 0
        var currentRGBA: (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        var hasActiveBatch = false

        func flush() {
            guard hasActiveBatch else { return }
            cg.setFillColor(
                red: currentRGBA.0,
                green: currentRGBA.1,
                blue: currentRGBA.2,
                alpha: currentRGBA.3
            )
            cg.addPath(batchPath)
            cg.fillPath()
            batchPath = CGMutablePath()
            hasActiveBatch = false
        }

        var i = 0
        while i + 2 < verts.count {
            let v0 = verts[i]
            let v1 = verts[i + 1]
            let v2 = verts[i + 2]

            let rgb: (r: Float, g: Float, b: Float) = adaptNeutralInk
                ? NotatorTokens.adaptInkRGB(r: v0.r, g: v0.g, b: v0.b, paperIsDark: paperIsDark)
                : (v0.r, v0.g, v0.b)

            let r8 = UInt32(min(max(Int(round(rgb.r * 255.0)), 0), 255))
            let g8 = UInt32(min(max(Int(round(rgb.g * 255.0)), 0), 255))
            let b8 = UInt32(min(max(Int(round(rgb.b * 255.0)), 0), 255))
            let a8 = UInt32(min(max(Int(round(v0.a * 255.0)), 0), 255))
            let key = (r8 << 24) | (g8 << 16) | (b8 << 8) | a8

            if !hasActiveBatch {
                currentKey = key
                currentRGBA = (CGFloat(rgb.r), CGFloat(rgb.g), CGFloat(rgb.b), CGFloat(v0.a))
                hasActiveBatch = true
            } else if key != currentKey {
                flush()
                currentKey = key
                currentRGBA = (CGFloat(rgb.r), CGFloat(rgb.g), CGFloat(rgb.b), CGFloat(v0.a))
                hasActiveBatch = true
            }

            batchPath.move(to: CGPoint(x: CGFloat(v0.x) * scaleX, y: CGFloat(v0.y) * scaleY))
            batchPath.addLine(to: CGPoint(x: CGFloat(v1.x) * scaleX, y: CGFloat(v1.y) * scaleY))
            batchPath.addLine(to: CGPoint(x: CGFloat(v2.x) * scaleX, y: CGFloat(v2.y) * scaleY))
            batchPath.closeSubpath()

            i += 3
        }
        flush()
    }
}

// MARK: - Cached Raster Page Thumbnail View (Paper Surface + Template + Rust Stroke Vertices)

struct PageVectorThumbnailView: View {
    let bridge: NotatorBridge
    let pageId: String?
    let surface: NotatorTokens.PaperSurface
    let template: NotatorTokens.PaperTemplate
    let widthPt: Float
    let heightPt: Float
    var revision: Int = 0

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        GeometryReader { geo in
            if geo.size.width >= 4 && geo.size.height >= 4 {
                let image = PageThumbnailCache.shared.thumbnail(
                    bridge: bridge,
                    pageId: pageId,
                    surface: surface,
                    template: template,
                    widthPt: widthPt,
                    heightPt: heightPt,
                    revision: revision,
                    pointSize: geo.size,
                    displayScale: displayScale
                )
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.high)
            } else {
                surface.fillColor
            }
        }
    }
}

// MARK: - Tool Settings Popover

struct ToolSettingsPopover: View {
    @Bindable var store: NotatorStore
    let tool: ToolKind

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch tool {
            case .pen:
                penControls
            case .pencil:
                pencilControls
            case .highlighter:
                highlighterControls
            case .eraser:
                eraserControls
            case .lasso:
                EmptyView()
            }
        }
        .padding(16)
        .frame(width: 268)
        .solidPopoverSurface()
        .onChange(of: store.toolSettings) { _, _ in
            store.syncBrush()
        }
    }

    @ViewBuilder
    private var penControls: some View {
        Picker("Pen Tip", selection: $store.toolSettings.penTip) {
            ForEach(PenTip.allCases) { tip in
                Text(tip.displayName).tag(tip)
            }
        }
        .pickerStyle(.segmented)

        Divider().overlay(NotatorTokens.borderSubtle)

        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Stabilization")
                    .font(NotatorTokens.Typography.controlLabel)
                    .foregroundStyle(NotatorTokens.inkPrimary)
                Spacer()
                Text("\(Int(round(store.toolSettings.smoothing * 100)))%")
                    .font(NotatorTokens.Typography.metadata)
                    .foregroundStyle(NotatorTokens.inkSecondary)
            }
            Slider(value: $store.toolSettings.smoothing, in: 0...1)
                .tint(NotatorTokens.accentPrimary)
        }

        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Pressure Dynamics")
                    .font(NotatorTokens.Typography.controlLabel)
                    .foregroundStyle(NotatorTokens.inkPrimary)
                Spacer()
                Text("\(Int(round(store.toolSettings.pressureDynamics * 100)))%")
                    .font(NotatorTokens.Typography.metadata)
                    .foregroundStyle(NotatorTokens.inkSecondary)
            }
            Slider(value: $store.toolSettings.pressureDynamics, in: 0...1)
                .tint(NotatorTokens.accentPrimary)
        }

        Toggle("Clean Ink", isOn: $store.toolSettings.cleanInk)
            .font(NotatorTokens.Typography.controlLabel)
            .foregroundStyle(NotatorTokens.inkPrimary)
            .tint(NotatorTokens.accentPrimary)
    }

    @ViewBuilder
    private var pencilControls: some View {
        Toggle("Tilt to Shade", isOn: $store.toolSettings.pencilTiltToShade)
            .font(NotatorTokens.Typography.controlLabel)
            .foregroundStyle(NotatorTokens.inkPrimary)
            .tint(NotatorTokens.accentPrimary)

        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Texture Softness")
                    .font(NotatorTokens.Typography.controlLabel)
                    .foregroundStyle(NotatorTokens.inkPrimary)
                Spacer()
                Text("\(Int(round(store.toolSettings.pencilSoftness * 100)))%")
                    .font(NotatorTokens.Typography.metadata)
                    .foregroundStyle(NotatorTokens.inkSecondary)
            }
            Slider(value: $store.toolSettings.pencilSoftness, in: 0.1...1.0)
                .tint(NotatorTokens.accentPrimary)
        }
    }

    @ViewBuilder
    private var highlighterControls: some View {
        Toggle("Straight-Line Snap", isOn: $store.toolSettings.highlighterStraightLineSnap)
            .font(NotatorTokens.Typography.controlLabel)
            .foregroundStyle(NotatorTokens.inkPrimary)
            .tint(NotatorTokens.accentPrimary)

        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Opacity")
                    .font(NotatorTokens.Typography.controlLabel)
                    .foregroundStyle(NotatorTokens.inkPrimary)
                Spacer()
                Text("\(Int(round(store.toolSettings.highlighterOpacity * 100)))%")
                    .font(NotatorTokens.Typography.metadata)
                    .foregroundStyle(NotatorTokens.inkSecondary)
            }
            Slider(value: $store.toolSettings.highlighterOpacity, in: 0.15...0.60)
                .tint(NotatorTokens.accentPrimary)
        }
    }

    @ViewBuilder
    private var eraserControls: some View {
        Picker("Eraser Mode", selection: $store.toolSettings.eraserMode) {
            ForEach(EraserMode.allCases) { mode in
                Text(mode.displayName).tag(mode)
            }
        }
        .pickerStyle(.segmented)

        Divider().overlay(NotatorTokens.borderSubtle)

        Toggle("Auto-Deselect", isOn: $store.toolSettings.eraserAutoDeselect)
            .font(NotatorTokens.Typography.controlLabel)
            .foregroundStyle(NotatorTokens.inkPrimary)
            .tint(NotatorTokens.accentPrimary)

        Toggle("Highlighter Only", isOn: $store.toolSettings.eraserHighlighterOnly)
            .font(NotatorTokens.Typography.controlLabel)
            .foregroundStyle(NotatorTokens.inkPrimary)
            .tint(NotatorTokens.accentPrimary)
    }
}

// MARK: - Color Palette Popover (4x2 Claude Ink Grid + Custom ColorPicker)

struct ColorPalettePopover: View {
    @Bindable var store: NotatorStore
    let slotIndex: Int
    @State private var customColor: Color = NotatorTokens.accentPrimary

    private var currentSurface: NotatorTokens.PaperSurface {
        store.activePage?.paperSurface ?? .warmAlabaster
    }

    private var isHighlighter: Bool {
        store.toolSettings.activeTool == .highlighter
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if isHighlighter {
                HStack(spacing: 12) {
                    ForEach(Array(NotatorTokens.highlighterSwatches.enumerated()), id: \.element.id) { idx, swatch in
                        let selected = store.toolSettings.selectedHighlighterIndex == idx
                        swatchButton(color: swatch.color(for: currentSurface), name: swatch.name, isSelected: selected) {
                            store.toolSettings.selectedHighlighterIndex = idx
                            store.syncBrush()
                        }
                    }
                }
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(44), spacing: 8), count: 4), spacing: 10) {
                    ForEach(Array(NotatorTokens.inkSwatches.enumerated()), id: \.element.id) { idx, swatch in
                        let selected = store.toolSettings.customInkRGBA8 == nil &&
                            store.toolSettings.selectedInkSwatchIndex == idx
                        swatchButton(color: swatch.color(for: currentSurface), name: swatch.name, isSelected: selected) {
                            store.toolSettings.customInkRGBA8 = nil
                            store.toolSettings.selectedInkSwatchIndex = idx
                            if (0..<3).contains(slotIndex) {
                                store.toolSettings.quickInkIndices[slotIndex] = idx
                            }
                            store.syncBrush()
                        }
                    }
                }

                Divider().overlay(NotatorTokens.borderSubtle)

                HStack {
                    Text("Custom Ink")
                        .font(NotatorTokens.Typography.controlLabel)
                        .foregroundStyle(NotatorTokens.inkPrimary)
                    Spacer()
                    ColorPicker("", selection: $customColor, supportsOpacity: false)
                        .labelsHidden()
                        .onChange(of: customColor) { _, newColor in
                            let ui = UIColor(newColor)
                            store.toolSettings.customInkRGBA8 = ui.packedRGBA8
                            store.syncBrush()
                        }
                }
            }
        }
        .padding(14)
        .solidPopoverSurface()
    }

    private func swatchButton(color: Color, name: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(color)
                    .frame(width: 28, height: 28)
                    .overlay(Circle().strokeBorder(NotatorTokens.borderHairline, lineWidth: 1))
                if isSelected {
                    Circle()
                        .strokeBorder(NotatorTokens.accentPrimary, lineWidth: 2)
                        .frame(width: 36, height: 36)
                }
            }
            .frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Continuous Stroke Size Slider Popover (0.2mm - 6.0mm + Live Curve Preview)

struct SizeSliderPopover: View {
    @Bindable var store: NotatorStore
    let slotIndex: Int

    private var currentSurface: NotatorTokens.PaperSurface {
        store.activePage?.paperSurface ?? .warmAlabaster
    }

    private var sizeBinding: Binding<Float> {
        Binding(
            get: { store.toolSettings.quickSizePresetsMM[slotIndex] },
            set: { newVal in
                store.toolSettings.quickSizePresetsMM[slotIndex] = min(max(newVal, 0.2), 6.0)
                store.syncBrush()
            }
        )
    }

    var body: some View {
        VStack(spacing: 12) {
            // Live rendered stroke curve preview on current paper surface
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(currentSurface.fillColor)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(NotatorTokens.borderSubtle, lineWidth: 1)
                    )
                Canvas { ctx, size in
                    var path = Path()
                    let yMid = size.height * 0.5
                    path.move(to: CGPoint(x: 20, y: yMid + 4))
                    path.addCurve(
                        to: CGPoint(x: size.width - 20, y: yMid - 3),
                        control1: CGPoint(x: size.width * 0.35, y: yMid - 14),
                        control2: CGPoint(x: size.width * 0.65, y: yMid + 14)
                    )
                    let rgba = store.toolSettings.resolvedStrokeSIMD(for: currentSurface)
                    let col = Color(.sRGB, red: Double(rgba.x), green: Double(rgba.y), blue: Double(rgba.z), opacity: Double(rgba.w))
                    let strokeWidth = max(CGFloat(store.toolSettings.quickSizePresetsMM[slotIndex]) * 2.835, 1.0)
                    ctx.stroke(
                        path,
                        with: .color(col),
                        style: StrokeStyle(lineWidth: min(strokeWidth, 24), lineCap: .round, lineJoin: .round)
                    )
                }
            }
            .frame(height: 54)

            HStack(spacing: 10) {
                Slider(value: sizeBinding, in: 0.2...6.0)
                    .tint(NotatorTokens.accentPrimary)
                Text(String(format: "%.1f mm", store.toolSettings.quickSizePresetsMM[slotIndex]))
                    .font(NotatorTokens.Typography.metadata)
                    .foregroundStyle(NotatorTokens.inkSecondary)
                    .frame(width: 48, alignment: .trailing)
            }
        }
        .padding(14)
        .frame(width: 248)
        .solidPopoverSurface()
    }
}

// MARK: - Page Strip, Paper Surface & Template Popover

struct PageSettingsPopover: View {
    @Bindable var store: NotatorStore

    private var currentSurface: NotatorTokens.PaperSurface {
        store.activePage?.paperSurface ?? .warmAlabaster
    }

    private var currentTemplate: NotatorTokens.PaperTemplate {
        store.activePage?.template ?? .dotted
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Horizontal page thumbnail strip + Add Page button
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    if let nb = store.activeNotebook {
                        ForEach(Array(nb.pages.enumerated()), id: \.element.id) { idx, page in
                            let selected = idx == store.activePageIndex
                            Button {
                                store.selectPage(at: idx)
                            } label: {
                                VStack(spacing: 4) {
                                    PageVectorThumbnailView(
                                        bridge: store.bridge,
                                        pageId: page.id,
                                        surface: page.paperSurface,
                                        template: page.template,
                                        widthPt: page.widthPoints,
                                        heightPt: page.heightPoints,
                                        revision: store.thumbnailRevision
                                    )
                                    .frame(width: 56, height: 72)
                                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(
                                                selected ? NotatorTokens.accentPrimary : NotatorTokens.borderHairline,
                                                lineWidth: selected ? 2 : 1
                                            )
                                    )
                                    Text("\(idx + 1)")
                                        .font(NotatorTokens.Typography.metadata)
                                        .foregroundStyle(selected ? NotatorTokens.accentText : NotatorTokens.inkSecondary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    Button {
                        store.addPageToActiveNotebook()
                    } label: {
                        VStack(spacing: 4) {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(NotatorTokens.surfaceControl)
                                .frame(width: 56, height: 72)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(NotatorTokens.borderHairline, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                                )
                                .overlay {
                                    Image(systemName: "plus")
                                        .font(.system(size: 18, weight: .medium))
                                        .foregroundStyle(NotatorTokens.accentPrimary)
                                }
                            Text("Add")
                                .font(NotatorTokens.Typography.metadata)
                                .foregroundStyle(NotatorTokens.accentText)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Add Page")
                }
                .padding(.vertical, 2)
            }

            Divider().overlay(NotatorTokens.borderSubtle)

            // 4 Paper Surface Swatches
            VStack(alignment: .leading, spacing: 8) {
                Text("Paper Surface")
                    .font(NotatorTokens.Typography.controlLabel)
                    .foregroundStyle(NotatorTokens.inkSecondary)

                HStack(spacing: 10) {
                    ForEach(NotatorTokens.PaperSurface.allCases) { surface in
                        let selected = surface == currentSurface
                        Button {
                            store.updateActivePageAppearance(surface: surface)
                        } label: {
                            VStack(spacing: 4) {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(surface.fillColor)
                                    .frame(width: 60, height: 36)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(
                                                selected ? NotatorTokens.accentPrimary : NotatorTokens.borderHairline,
                                                lineWidth: selected ? 2 : 1
                                            )
                                    )
                                Text(surface.shortName)
                                    .font(.caption2)
                                    .foregroundStyle(selected ? NotatorTokens.accentText : NotatorTokens.inkSecondary)
                                    .lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Divider().overlay(NotatorTokens.borderSubtle)

            // 6 Paper Templates
            VStack(alignment: .leading, spacing: 8) {
                Text("Template")
                    .font(NotatorTokens.Typography.controlLabel)
                    .foregroundStyle(NotatorTokens.inkSecondary)

                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                    ForEach(NotatorTokens.PaperTemplate.allCases) { template in
                        let selected = template == currentTemplate
                        Button {
                            store.updateActivePageAppearance(template: template)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: template.symbolName)
                                    .font(.caption)
                                Text(template.displayName)
                                    .font(NotatorTokens.Typography.controlLabel)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: 36)
                            .foregroundStyle(selected ? NotatorTokens.accentText : NotatorTokens.inkPrimary)
                            .background(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(selected ? NotatorTokens.accentSubtle : NotatorTokens.surfaceControl)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(selected ? NotatorTokens.accentPrimary : .clear, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 304)
        .solidPopoverSurface()
    }
}

// MARK: - Page Info Popover

struct PageInfoPopover: View {
    let store: NotatorStore

    var body: some View {
        let strokes = store.bridge.pageStrokeCount()
        let bytes = store.bridge.pageEncodedByteSize()
        let kbString = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)

        VStack(alignment: .leading, spacing: 10) {
            infoRow(label: "Strokes", value: "\(strokes)")
            infoRow(label: "Vector Size", value: kbString)
            if let page = store.activePage {
                infoRow(label: "Surface", value: page.paperSurface.displayName)
                infoRow(label: "Template", value: page.template.displayName)
                infoRow(label: "Zoom", value: "\(Int(round(store.currentRelativeZoom * 100)))%")
            }
        }
        .padding(16)
        .frame(width: 224)
        .solidPopoverSurface()
    }

    private func infoRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(NotatorTokens.Typography.controlLabel)
                .foregroundStyle(NotatorTokens.inkSecondary)
            Spacer()
            Text(value)
                .font(NotatorTokens.Typography.metadata)
                .foregroundStyle(NotatorTokens.inkPrimary)
        }
    }
}

// MARK: - Apple Pencil Pro Squeeze Compact Floating Palette (Anchored Beside Nib)

struct PencilSqueezePalette: View {
    @Bindable var store: NotatorStore

    private var currentSurface: NotatorTokens.PaperSurface {
        store.activePage?.paperSurface ?? .warmAlabaster
    }

    var body: some View {
        HStack(spacing: 4) {
            ForEach(ToolKind.allCases) { tool in
                let active = store.toolSettings.activeTool == tool
                Button {
                    store.selectTool(tool)
                    store.isSqueezePaletteVisible = false
                } label: {
                    Image(systemName: tool.symbolName)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(active ? NotatorTokens.accentPrimary : NotatorTokens.inkSecondary)
                        .frame(width: 36, height: 36)
                        .background(
                            Capsule()
                                .fill(active ? NotatorTokens.accentSubtle : .clear)
                        )
                }
                .buttonStyle(.plain)
            }

            Rectangle()
                .fill(NotatorTokens.borderSubtle)
                .frame(width: 1, height: 20)
                .padding(.horizontal, 4)

            ForEach(0..<3, id: \.self) { slot in
                let idx = store.toolSettings.quickInkIndices[slot]
                let swatch = NotatorTokens.inkSwatches[min(idx, NotatorTokens.inkSwatches.count - 1)]
                let active = store.toolSettings.selectedQuickColorSlot == slot && store.toolSettings.customInkRGBA8 == nil
                Button {
                    store.selectQuickColorSlot(slot)
                    store.isSqueezePaletteVisible = false
                } label: {
                    ZStack {
                        Circle()
                            .fill(swatch.color(for: currentSurface))
                            .frame(width: 20, height: 20)
                        if active {
                            Circle()
                                .strokeBorder(NotatorTokens.accentPrimary, lineWidth: 1.8)
                                .frame(width: 26, height: 26)
                        }
                    }
                    .frame(width: 32, height: 36)
                }
                .buttonStyle(.plain)
            }

            Rectangle()
                .fill(NotatorTokens.borderSubtle)
                .frame(width: 1, height: 20)
                .padding(.horizontal, 4)

            Button {
                store.performUndo()
                store.isSqueezePaletteVisible = false
            } label: {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(store.canUndo ? NotatorTokens.inkPrimary : NotatorTokens.inkMuted)
                    .frame(width: 36, height: 36)
            }
            .disabled(!store.canUndo)
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .frame(height: 46)
        .solidPopoverSurface(cornerRadius: 23)
    }
}
