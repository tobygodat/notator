import CNotatorCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Bounded Per-Page Raster Thumbnail Cache (Color-Batched CGMutablePath -> UIImage)

@MainActor
final class PageThumbnailCache {
    static let shared = PageThumbnailCache()

    private let cache = NSCache<NSString, UIImage>()
    private var keysByPageId: [String: Set<NSString>] = [:]
    private var rendering = false
    private var renderingPageID: String?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var memoryObserver: NSObjectProtocol?

    private init() {
        cache.countLimit = 32
        cache.totalCostLimit = 12 * 1024 * 1024 // 12 MB cap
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

    func invalidate(pageId: String) {
        if renderingPageID == pageId { renderingPageID = nil }
        guard let keys = keysByPageId.removeValue(forKey: pageId) else { return }
        for key in keys {
            cache.removeObject(forKey: key)
        }
    }

    func invalidateAll() {
        cache.removeAllObjects()
        keysByPageId.removeAll(keepingCapacity: false)
        renderingPageID = nil
    }

    struct Request: Equatable, Sendable {
        let pageID: String
        let size: CGSize
        let scale: CGFloat
        let revision: Int

        // Edits evict every size of the affected page. Other pages survive a revision change.
        var key: NSString { "\(pageID)|\(size.width)x\(size.height)@\(scale)" as NSString }
    }

    func cached(_ request: Request) -> UIImage? {
        cache.object(forKey: request.key)
    }

    func cachedPreview(pageID: String) -> UIImage? {
        guard let keys = keysByPageId[pageID] else { return nil }
        return keys.compactMap { cache.object(forKey: $0) }.max { $0.size.width < $1.size.width }
    }

    func thumbnail(bridge: NotatorBridge, request: Request) async -> UIImage? {
        if let image = cached(request) { return image }

        // Take only one page of live vertices at a time, even for a whole grid of misses.
        if rendering {
            await withCheckedContinuation { waiters.append($0) }
        }
        rendering = true
        defer {
            renderingPageID = nil
            if waiters.isEmpty {
                rendering = false
            } else {
                waiters.removeFirst().resume()
            }
        }
        guard !Task.isCancelled else { return nil }
        if let image = cached(request) { return image }
        let id = request.pageID
        guard let page = bridge.pageInfo(id: id) else { return nil }
        renderingPageID = id
        let image = await Self.render(
            page: page, size: request.size, scale: request.scale,
            pdfURL: page.pdfAssetId.map { PDFDocumentStore.shared.assetURL(for: $0) },
            highlighter: bridge.copyThumbnailVertices(pageId: id, pass: NOTATOR_PASS_HIGHLIGHTER),
            ink: bridge.copyThumbnailVertices(pageId: id, pass: NOTATOR_PASS_INK)
        )
        guard !Task.isCancelled, renderingPageID == id else { return nil }
        guard let bitmap = image.cgImage else { return image }
        cache.setObject(image, forKey: request.key, cost: bitmap.bytesPerRow * bitmap.height)
        keysByPageId[id, default: []].insert(request.key)
        return image
    }

    nonisolated private static func render(
        page: PageSummary, size: CGSize, scale: CGFloat, pdfURL: URL?,
        highlighter: [NotatorInkVertex], ink: [NotatorInkVertex]
    ) async -> UIImage {
        let surface = page.paperSurface
        let template = page.template
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true

        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { ctx in
            let cg = ctx.cgContext
            let rect = CGRect(origin: .zero, size: size)
            let scaleX = size.width / CGFloat(max(page.canvasWidthPoints, 1))
            let scaleY = size.height / CGFloat(max(page.heightPoints, 1))
            let uniformScale = min(scaleX, scaleY)

            if let pdfURL, let index = page.pdfPageIndex {
                cg.setFillColor(UIColor.white.cgColor)
                cg.fill(rect)
                if let doc = CGPDFDocument(pdfURL as CFURL), index >= 0, index < doc.numberOfPages,
                   let pdfPage = doc.page(at: index + 1) {
                    cg.saveGState()
                    cg.translateBy(x: 0, y: size.height)
                    cg.scaleBy(x: 1, y: -1)
                    let target = CGRect(x: 0, y: 0, width: CGFloat(page.widthPoints) * scaleX, height: size.height)
                    cg.clip(to: target)
                    cg.interpolationQuality = .high
                    PDFDocumentStore.drawPDFPageYUp(pdfPage, in: cg, targetYUpRect: target)
                    cg.restoreGState()
                }
                if surface != .purePaper || template != .blank {
                if surface.isDark {
                    cg.setBlendMode(.difference)
                    cg.setFillColor(UIColor.white.cgColor)
                    cg.fill(rect)
                }
                cg.setBlendMode(surface.isDark ? .screen : .multiply)
                }
            }
            if pdfURL == nil || surface != .purePaper || template != .blank {
                if pdfURL != nil { cg.beginTransparencyLayer(auxiliaryInfo: nil) }
                cg.setFillColor(surface.fillUIColor.cgColor)
                cg.fill(rect)
                drawMiniTemplate(
                    in: cg,
                    size: size,
                    scale: uniformScale,
                    surface: surface,
                    template: template
                )
                if pdfURL != nil {
                    cg.endTransparencyLayer()
                    cg.setBlendMode(.normal)
                }
            }

            let effectivePaperIsDark = surface.isDark

            if !highlighter.isEmpty {
                cg.saveGState()
                cg.setBlendMode(effectivePaperIsDark ? .screen : .multiply)
                drawBatchedTriangles(highlighter, in: cg, scaleX: scaleX, scaleY: scaleY,
                                     paperIsDark: effectivePaperIsDark, adaptNeutralInk: false)
                cg.restoreGState()
            }
            drawBatchedTriangles(ink, in: cg, scaleX: scaleX, scaleY: scaleY,
                                 paperIsDark: effectivePaperIsDark, adaptNeutralInk: true)
        }
    }

    nonisolated private static func drawMiniTemplate(
        in cg: CGContext,
        size: CGSize,
        scale: CGFloat,
        surface: NotatorTokens.PaperSurface,
        template: NotatorTokens.PaperTemplate
    ) {
        let sp = CGFloat(template.spacingPoints) * scale
        guard template != .blank, sp > 0 else { return }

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

    /// Batches contiguous same-color triangles into a single `CGMutablePath` per color run.
    nonisolated private static func drawBatchedTriangles(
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
            if i.isMultiple(of: 3 * 1024) {
                if Task.isCancelled { return }
                // Bound Core Graphics path complexity for long runs of opaque ink.
                if currentRGBA.3 == 1 { flush() }
            }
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

            if v0.grain > 0 {
                v0.appendGraphiteSweep(v1, v2, to: batchPath, scaleX: scaleX, scaleY: scaleY)
                i += 6
                continue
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

// MARK: - Cached Raster Page Thumbnail View

struct PageVectorThumbnailView: View {
    let bridge: NotatorBridge
    let pageId: String?
    let surface: NotatorTokens.PaperSurface
    let revision: Int

    @Environment(\.displayScale) private var displayScale
    @State private var loaded: (PageThumbnailCache.Request, UIImage)?

    var body: some View {
        GeometryReader { geo in
            if let pageId, geo.size.width >= 4, geo.size.height >= 4 {
                let request = PageThumbnailCache.Request(
                    pageID: pageId,
                    size: CGSize(width: max(geo.size.width.rounded(), 16), height: max(geo.size.height.rounded(), 16)),
                    scale: min(max(displayScale, 1), 2),
                    revision: revision
                )
                let image = loaded?.0 == request ? loaded?.1 : PageThumbnailCache.shared.cached(request)
                surface.fillColor
                    .overlay {
                        if let image {
                            Image(uiImage: image).resizable().interpolation(.high)
                        }
                    }
                    .task(id: request) {
                        guard let image = await PageThumbnailCache.shared.thumbnail(bridge: bridge, request: request),
                              !Task.isCancelled else { return }
                        loaded = (request, image)
                    }
                    .onDisappear { loaded = nil }
            } else {
                surface.fillColor
            }
        }
    }
}

// MARK: - Tool Settings Popover (332pt Claude Card)

struct ToolSettingsPopover: View {
    @Bindable var store: NotatorStore
    let tool: ToolKind

    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    @State private var showingSetup = false
    @State private var showingSavedPens = false
    @State private var showingPenFeel = false

    var body: some View {
        ViewThatFits(in: .vertical) {
            controls
            ScrollView { controls }
        }
        .sheet(isPresented: $showingSetup) { PersonalPenSetup(store: store) }
        .onChange(of: store.toolSettings) { _, _ in store.syncBrush() }
    }

    private var toolTitle: String {
        switch tool {
        case .pencil: "Graphite Pencil"
        case .eraser: "\(store.toolSettings.eraserMode.displayName) Eraser"
        default: tool.displayName
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(toolTitle)
                    .font(NotatorTokens.Typography.popoverHeader)
                    .foregroundStyle(NotatorTokens.inkPrimary)
                if tool == .pen {
                    Spacer()
                    Button("Personalize") { showingSetup = true }
                        .font(NotatorTokens.Typography.menuRow)
                        .foregroundStyle(NotatorTokens.accentText)
                        .frame(minHeight: 44)
                }
            }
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
                Button {
                    store.beginSpaceInsertion()
                } label: {
                    Label("Insert Space", systemImage: "arrow.up.and.down")
                        .font(NotatorTokens.Typography.menuRow)
                        .foregroundStyle(NotatorTokens.inkPrimary)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(NotatorPressButtonStyle())
                .accessibilityHint("Tap a gap to move the ink below it down one line.")
                .disabled(store.activePage?.hasPDFBackground != false)
            }
        }
        .padding(NotatorTokens.Layout.popoverPadding)
    }

    @ViewBuilder
    private var penControls: some View {
        if let profile = store.toolSettings.personalPen {
            let selected = profile.response == store.toolSettings.penResponse
            Button {
                store.toolSettings.usePersonalPen(profile.response)
                store.syncBrush()
                store.activePopover = .none
            } label: {
                HStack {
                    Label("My pen", systemImage: "signature")
                    Spacer()
                    if selected { Image(systemName: "checkmark") }
                }
                .font(NotatorTokens.Typography.menuRow)
                .foregroundStyle(NotatorTokens.accentText)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(NotatorPressButtonStyle())
            .accessibilityAddTraits(selected ? .isSelected : [])
        }

        if !PenTip.writingTips.contains(store.toolSettings.penTip) {
            Label(store.toolSettings.penTip.displayName, systemImage: "checkmark")
                .font(NotatorTokens.Typography.menuRow)
        }
        PenTipPicker(store: store)
        StrokeWidthControl(store: store, slotIndex: store.toolSettings.penQuickSizeSlot)

        VStack(spacing: 0) {
            DisclosureGroup("Pen Gallery", isExpanded: $showingSavedPens) {
                PenGallery(store: store)
            }
            .frame(minHeight: 44)
            Divider().overlay(NotatorTokens.borderSubtle)
            DisclosureGroup("Pen Feel", isExpanded: $showingPenFeel) {
                VStack(spacing: 8) {
                    Toggle("Clean Ink", isOn: $store.toolSettings.cleanInk)
                        .frame(minHeight: 44)
                    if store.toolSettings.cleanInk {
                        adjustment("Stabilization", value: $store.toolSettings.smoothing)
                    }
                    if store.toolSettings.penTip != .fineliner {
                        adjustment("Pressure", value: $store.toolSettings.pressureDynamics)
                        adjustment("Tip Sharpness", value: $store.toolSettings.tipSharpness)
                    }
                }
            }
            .frame(minHeight: 44)
        }
        .font(NotatorTokens.Typography.menuRow)
        .foregroundStyle(NotatorTokens.inkPrimary)
        .tint(NotatorTokens.accentPrimary)
    }

    private func adjustment(_ name: String, value: Binding<Float>) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text(name)
                Spacer()
                Text(value.wrappedValue, format: .percent.precision(.fractionLength(0)))
                    .font(NotatorTokens.Typography.numericReadout)
                    .foregroundStyle(NotatorTokens.inkSecondary)
            }
            NotatorFluidSlider(value: value, in: 0...1)
                .accessibilityLabel(name)
        }
    }

    @ViewBuilder
    private var pencilControls: some View {
        Toggle("Tilt to Shade", isOn: $store.toolSettings.pencilTiltToShade)
            .font(NotatorTokens.Typography.menuRow)
            .foregroundStyle(NotatorTokens.inkPrimary)
            .tint(NotatorTokens.accentPrimary)
            .frame(minHeight: 40)

        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Texture Softness")
                    .font(NotatorTokens.Typography.menuRow)
                    .foregroundStyle(NotatorTokens.inkPrimary)
                Spacer()
                Text("\(Int(round(store.toolSettings.pencilSoftness * 100)))%")
                    .font(NotatorTokens.Typography.numericReadout)
                    .foregroundStyle(NotatorTokens.inkSecondary)
            }
            NotatorFluidSlider(value: $store.toolSettings.pencilSoftness, in: 0.1...1.0)
        }
    }

    @ViewBuilder
    private var highlighterControls: some View {
        Toggle("Straight-Line Snap", isOn: $store.toolSettings.highlighterStraightLineSnap)
            .font(NotatorTokens.Typography.menuRow)
            .foregroundStyle(NotatorTokens.inkPrimary)
            .tint(NotatorTokens.accentPrimary)
            .frame(minHeight: 40)

        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Opacity")
                    .font(NotatorTokens.Typography.menuRow)
                    .foregroundStyle(NotatorTokens.inkPrimary)
                Spacer()
                Text("\(Int(round(store.toolSettings.highlighterOpacity * 100)))%")
                    .font(NotatorTokens.Typography.numericReadout)
                    .foregroundStyle(NotatorTokens.inkSecondary)
            }
            let surface = store.activePage?.paperSurface ?? .warmAlabaster
            let swatches = NotatorTokens.highlighterSwatches
            let index = min(max(0, store.toolSettings.selectedHighlighterIndex), swatches.count - 1)
            NotatorFluidSlider(value: $store.toolSettings.highlighterOpacity, in: 0.15...0.60,
                               marker: swatches[index].color(for: surface), paper: surface.fillColor)
                .accessibilityLabel("Highlighter opacity")
        }
    }

    @ViewBuilder
    private var eraserControls: some View {
        NotatorSegmentedControl(
            options: EraserMode.allCases,
            selection: $store.toolSettings.eraserMode,
            title: \.displayName
        )

        if store.toolSettings.eraserMode != .stroke {
            let sizes = store.toolSettings.quickSizePresetsMM
            HStack(spacing: 8) {
                ForEach(sizes.prefix(3).indices, id: \.self) { slot in
                    let selected = store.toolSettings.selectedQuickSizeSlot == slot
                    Button {
                        store.toolSettings.selectedQuickSizeSlot = slot
                    } label: {
                        Text(String(format: "%.1f mm", sizes[slot]))
                            .font(NotatorTokens.Typography.numericReadout)
                            .foregroundStyle(selected ? NotatorTokens.accentText : NotatorTokens.inkPrimary)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(selected ? NotatorTokens.accentSubtle : NotatorTokens.surfaceControl,
                                        in: RoundedRectangle(cornerRadius: 12))
                    }
                    .buttonStyle(NotatorPressButtonStyle())
                    .overlay {
                        if selected && differentiateWithoutColor {
                            RoundedRectangle(cornerRadius: 12)
                                .strokeBorder(NotatorTokens.accentPrimary, lineWidth: 1.5)
                        }
                    }
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        } else {
            HStack(spacing: 10) {
                Rectangle().fill(NotatorTokens.borderSubtle).frame(height: 1)
                Text("Entire stroke")
                    .font(NotatorTokens.Typography.sectionLabel)
                    .foregroundStyle(NotatorTokens.inkSecondary)
                    .fixedSize()
                Rectangle().fill(NotatorTokens.borderSubtle).frame(height: 1)
            }
            .frame(height: 44)
        }

        Toggle("Auto-Deselect", isOn: $store.toolSettings.eraserAutoDeselect)
            .font(NotatorTokens.Typography.menuRow)
            .foregroundStyle(NotatorTokens.inkPrimary)
            .tint(NotatorTokens.accentPrimary)
            .frame(minHeight: 40)

        Toggle("Highlighter Only", isOn: $store.toolSettings.eraserHighlighterOnly)
            .font(NotatorTokens.Typography.menuRow)
            .foregroundStyle(NotatorTokens.inkPrimary)
            .tint(NotatorTokens.accentPrimary)
            .frame(minHeight: 40)
    }
}

// MARK: - Color Palette Popover (320pt Claude Card — 4×2 Swatches + Full-Width Custom Ink)

struct ColorPalettePopover: View {
    @Bindable var store: NotatorStore
    let slotIndex: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var swatchSelection

    private var customColor: Binding<Color> {
        Binding {
            let settings = store.toolSettings
            if let rgba = settings.customInkRGBA8 { return Color.fromPackedRGBA8(rgba) }
            let colors = NotatorTokens.inkSwatches
            return colors[min(max(settings.selectedInkSwatchIndex, 0), colors.count - 1)].color(for: currentSurface)
        } set: { color in
            store.toolSettings.customInkRGBA8 = UIColor(color).packedRGBA8
            store.syncBrush()
        }
    }

    private var currentSurface: NotatorTokens.PaperSurface {
        store.activePage?.paperSurface ?? .warmAlabaster
    }

    private var isHighlighter: Bool {
        store.toolSettings.activeTool == .highlighter
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isHighlighter ? "Highlighter" : "Ink Color")
                .font(NotatorTokens.Typography.popoverHeader)
                .foregroundStyle(NotatorTokens.inkPrimary)

            if isHighlighter {
                HStack(spacing: 8) {
                    ForEach(Array(NotatorTokens.highlighterSwatches.enumerated()), id: \.element.id) { idx, swatch in
                        let selected = store.toolSettings.selectedHighlighterIndex == idx
                        swatchButton(color: swatch.color(for: currentSurface), name: swatch.name, isSelected: selected) {
                            store.toolSettings.selectedHighlighterIndex = idx
                            store.syncBrush()
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 12) {
                    ForEach(Array(NotatorTokens.inkSwatches.enumerated()), id: \.element.id) { idx, swatch in
                        let selected = store.toolSettings.customInkRGBA8 == nil &&
                            store.toolSettings.selectedInkSwatchIndex == idx
                        swatchButton(color: swatch.color(for: currentSurface), name: swatch.name, isSelected: selected) {
                            store.toolSettings.customInkRGBA8 = nil
                            store.toolSettings.selectedInkSwatchIndex = idx
                            if store.toolSettings.quickInkIndices.indices.contains(slotIndex) {
                                store.toolSettings.quickInkIndices[slotIndex] = idx
                            }
                            store.syncBrush()
                        }
                    }
                }

                Divider().overlay(NotatorTokens.borderSubtle)

                HStack {
                    Text("Custom Ink")
                        .font(NotatorTokens.Typography.menuRow)
                        .foregroundStyle(NotatorTokens.inkPrimary)
                    Spacer()
                    ColorPicker("Custom Ink", selection: customColor, supportsOpacity: false)
                        .labelsHidden()
                        .frame(minWidth: 44, minHeight: 44)
                }
                .frame(height: 44)
            }
        }
        .padding(18)
    }

    private func swatchButton(color: Color, name: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            withAnimation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion), action)
        } label: {
            ZStack {
                Circle()
                    .fill(color)
                    .frame(width: 34, height: 34)
                    .overlay(Circle().strokeBorder(NotatorTokens.borderHairline, lineWidth: 1))
                if isSelected {
                    Circle()
                        .strokeBorder(NotatorTokens.accentPrimary, lineWidth: 2.2)
                        .frame(width: 42, height: 42)
                        .modifier(OptionalMatchedGeometry(id: "ink", namespace: swatchSelection, enabled: !reduceMotion))
                }
            }
            .frame(width: 48, height: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(NotatorPressButtonStyle())
        .accessibilityLabel(name)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct StrokeWidthControl: View {
    @Bindable var store: NotatorStore
    let slotIndex: Int

    static func label(_ width: Float) -> String {
        width.formatted(.number.precision(.fractionLength(1...2))) + " mm"
    }

    var body: some View {
        let settings = store.toolSettings
        let title = settings.activeTool == .eraser ? "Eraser Size" : "Stroke Width"
        let width = settings.activeStrokeWidthMM
        let scale = StrokeWidthScale(range: settings.activeStrokeWidthRangeMM,
                                     handwriting: settings.activeTool == .pen || settings.activeTool == .pencil)
        VStack(spacing: 0) {
            HStack {
                Text(title)
                    .font(NotatorTokens.Typography.menuRow)
                    .foregroundStyle(NotatorTokens.inkPrimary)
                Spacer()
                Text(Self.label(width))
                    .font(NotatorTokens.Typography.numericReadout)
                    .foregroundStyle(NotatorTokens.accentText)
            }
            NotatorFluidSlider(value: Binding(
                get: { scale.position(for: width) },
                set: { position in
                    guard store.toolSettings.selectedQuickSizeSlot == slotIndex else { return }
                    store.toolSettings.activeStrokeWidthMM = scale.width(at: position)
                    if case .sizeSlider = store.activePopover { store.syncBrush() }
                }
            ), in: 0...1)
            .accessibilityLabel(title)
            .accessibilityValue(Self.label(width))
        }
    }
}

// MARK: - Continuous Stroke Size Slider Popover (324pt Claude Card + 72pt Curve Preview)

struct SizeSliderPopover: View {
    @Bindable var store: NotatorStore
    let slotIndex: Int

    private var currentSurface: NotatorTokens.PaperSurface {
        store.activePage?.paperSurface ?? .warmAlabaster
    }

    var body: some View {
        let currentWidthMM = store.toolSettings.activeStrokeWidthMM
        VStack(alignment: .leading, spacing: 8) {
            StrokeWidthControl(store: store, slotIndex: slotIndex)

            // Live rendered stroke curve preview on current paper surface
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(currentSurface.fillColor)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(NotatorTokens.borderSubtle, lineWidth: 1)
                    )
                Canvas { ctx, size in
                    let p0 = CGPoint(x: 24, y: size.height * 0.5 + 6)
                    let c1 = CGPoint(x: size.width * 0.34, y: size.height * 0.5 - 20)
                    let c2 = CGPoint(x: size.width * 0.66, y: size.height * 0.5 + 20)
                    let p3 = CGPoint(x: size.width - 24, y: size.height * 0.5 - 5)

                    let rgba = store.toolSettings.resolvedStrokeSIMD(for: currentSurface)
                    let col: Color = if store.toolSettings.activeTool == .eraser {
                        NotatorTokens.inkMuted.opacity(0.45)
                    } else {
                        Color(.sRGB, red: Double(rgba.x), green: Double(rgba.y), blue: Double(rgba.z), opacity: Double(rgba.w))
                    }
                    let baseWidth = store.toolSettings.activeTool == .eraser
                        ? CGFloat(store.toolSettings.eraserRadiusPoints * 2)
                        : min(max(CGFloat(currentWidthMM) * 2.835, 0.5), 36)
                    let isFountain = store.toolSettings.activeTool == .pen && store.toolSettings.penTip == .fountain
                    let isBrush = store.toolSettings.activeTool == .pen && store.toolSettings.penTip == .brush
                    let isHighlighter = store.toolSettings.activeTool == .highlighter
                    let isPencil = store.toolSettings.activeTool == .pencil
                    let pSens = CGFloat(store.toolSettings.pressureDynamics)
                    let sharpness = CGFloat(store.toolSettings.tipSharpness)

                    let steps = 28
                    func cubic(_ t: CGFloat) -> CGPoint {
                        let u = 1 - t
                        let x = u * u * u * p0.x + 3 * u * u * t * c1.x + 3 * u * t * t * c2.x + t * t * t * p3.x
                        let y = u * u * u * p0.y + 3 * u * u * t * c1.y + 3 * u * t * t * c2.y + t * t * t * p3.y
                        return CGPoint(x: x, y: y)
                    }

                    if isHighlighter {
                        var path = Path()
                        path.move(to: p0)
                        path.addCurve(to: p3, control1: c1, control2: c2)
                        ctx.stroke(
                            path,
                            with: .color(col),
                            style: StrokeStyle(lineWidth: min(max(baseWidth, 4), 32), lineCap: .butt, lineJoin: .round)
                        )
                    } else if (isFountain || isBrush) && pSens > 0.05 {
                        // Expressive variable-width curve matching Fountain Pen / Brush Pen dynamics + Tip Sharpness
                        let minScale: CGFloat = isBrush ? (0.34 - 0.14 * sharpness) : (0.56 - 0.16 * sharpness)
                        let swellBoost: CGFloat = isBrush ? 1.15 : (0.72 + 0.24 * sharpness)
                        for i in 0..<steps {
                            let t0 = CGFloat(i) / CGFloat(steps)
                            let t1 = CGFloat(i + 1) / CGFloat(steps)
                            let tm = (t0 + t1) * 0.5
                            let swell = sin(tm * .pi)
                            let factor = (1.0 - pSens) + pSens * (minScale + swellBoost * swell)
                            var seg = Path()
                            seg.move(to: cubic(t0))
                            seg.addLine(to: cubic(t1))
                            ctx.stroke(
                                seg,
                                with: .color(col),
                                style: StrokeStyle(lineWidth: max(baseWidth * factor, 0.8), lineCap: .round, lineJoin: .round)
                            )
                        }
                    } else {
                        var path = Path()
                        path.move(to: p0)
                        path.addCurve(to: p3, control1: c1, control2: c2)
                        let previewColor = isPencil ? col.opacity(0.76) : col
                        ctx.stroke(
                            path,
                            with: .color(previewColor),
                            style: StrokeStyle(lineWidth: baseWidth, lineCap: .round, lineJoin: .round)
                        )
                    }
                }
            }
            .frame(height: 72)
        }
        .padding(NotatorTokens.Layout.popoverPadding)
    }
}

// MARK: - Shared Pure-SwiftUI Visual Template Preview (Zero Offscreen Bitmaps)

struct MiniTemplatePreview: View {
    let surface: NotatorTokens.PaperSurface
    let template: NotatorTokens.PaperTemplate
    var isLandscape: Bool = false

    var body: some View {
        Canvas { ctx, size in
            let rect = CGRect(origin: .zero, size: size)
            ctx.fill(Path(rect), with: .color(surface.fillColor))

            let ruleColor = surface.ruleColor
            let marginColor = surface.marginColor

            switch template {
            case .blank:
                break

            case .dotted:
                let step = max(min(size.width, size.height) / (isLandscape ? 5.2 : 6.0), 6.5)
                let dotR: CGFloat = 0.9
                var dots = Path()
                var y = step * 0.85
                while y < size.height - step * 0.45 {
                    var x = step * 0.85
                    while x < size.width - step * 0.45 {
                        dots.addEllipse(in: CGRect(x: x - dotR, y: y - dotR, width: dotR * 2, height: dotR * 2))
                        x += step
                    }
                    y += step
                }
                ctx.fill(dots, with: .color(ruleColor))

            case .ruledNarrow, .ruledStandard:
                let step: CGFloat = template == .ruledNarrow
                    ? max(size.height / 9.5, 5.0)
                    : max(size.height / 6.5, 7.0)
                let top = max(size.height * 0.18, 7.0)
                var rules = Path()
                var y = top
                while y < size.height - 3.5 {
                    rules.move(to: CGPoint(x: 0, y: y))
                    rules.addLine(to: CGPoint(x: size.width, y: y))
                    y += step
                }
                ctx.stroke(rules, with: .color(ruleColor), lineWidth: 0.75)

                let mx = size.width * (isLandscape ? 0.12 : 0.15)
                var margin = Path()
                margin.move(to: CGPoint(x: mx, y: 0))
                margin.addLine(to: CGPoint(x: mx, y: size.height))
                ctx.stroke(margin, with: .color(marginColor), lineWidth: 0.9)

            case .grid:
                let step = max(min(size.width, size.height) / (isLandscape ? 5.2 : 6.0), 6.5)
                var grid = Path()
                var x = step
                while x < size.width - 1 {
                    grid.move(to: CGPoint(x: x, y: 0))
                    grid.addLine(to: CGPoint(x: x, y: size.height))
                    x += step
                }
                var y = step
                while y < size.height - 1 {
                    grid.move(to: CGPoint(x: 0, y: y))
                    grid.addLine(to: CGPoint(x: size.width, y: y))
                    y += step
                }
                ctx.stroke(grid, with: .color(ruleColor), lineWidth: 0.65)

            case .cornell:
                let headerY = size.height * 0.19
                let summaryY = size.height * 0.80
                let cueX = size.width * 0.28
                let step = max(size.height / 7.5, 6.0)

                var rules = Path()
                var y = headerY + step
                while y < size.height - 3.0 {
                    let startX: CGFloat = y >= summaryY ? 0 : cueX
                    rules.move(to: CGPoint(x: startX, y: y))
                    rules.addLine(to: CGPoint(x: size.width, y: y))
                    y += step
                }
                ctx.stroke(rules, with: .color(ruleColor), lineWidth: 0.65)

                var dividers = Path()
                dividers.move(to: CGPoint(x: 0, y: headerY))
                dividers.addLine(to: CGPoint(x: size.width, y: headerY))
                dividers.move(to: CGPoint(x: 0, y: summaryY))
                dividers.addLine(to: CGPoint(x: size.width, y: summaryY))
                dividers.move(to: CGPoint(x: cueX, y: headerY))
                dividers.addLine(to: CGPoint(x: cueX, y: summaryY))
                ctx.stroke(dividers, with: .color(marginColor), lineWidth: 0.9)
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - New Note

struct NewNoteButton<Label: View>: View {
    let store: NotatorStore
    let onNoteCreated: () -> Void
    @ViewBuilder var label: () -> Label

    @State private var isSetupPresented = false

    var body: some View {
        Menu {
            ForEach(store.newNoteStyles.presets, id: \.self) { preset in
                Button {
                    create(preset)
                } label: {
                    Text("\(preset.template.displayName) · \(preset.surface.shortName)")
                    Text("\(preset.sizePreset.displayName) · \(preset.orientation.displayName)")
                    Image(systemName: preset.template.symbolName)
                }
            }
        } label: {
            label()
        } primaryAction: {
            isSetupPresented = true
        }
        .menuOrder(.fixed)
        .menuIndicator(.hidden)
        .accessibilityLabel("New Note")
        .accessibilityHint("Tap for note options or press and hold for recent styles.")
        .popover(isPresented: $isSetupPresented) {
            NewNoteSetupPopover(
                initialPreset: store.newNoteStyles.presets[0],
                onCreate: create,
                onImportPDF: { url in
                    store.importPDFAsNewNotebook(from: url)
                    if let error = store.pdfImportError {
                        store.pdfImportError = nil
                        return error
                    }
                    isSetupPresented = false
                    onNoteCreated()
                    return nil
                }
            )
        }
    }

    private func create(_ preset: NewNotePreset) {
        guard store.createNotebook(preset: preset) != nil else { return }
        isSetupPresented = false
        onNoteCreated()
    }
}

private struct NewNoteSetupPopover: View {
    let onCreate: (NewNotePreset) -> Void
    let onImportPDF: (URL) -> String?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var draft: NewNotePreset
    @State private var isPDFImporterPresented = false
    @State private var importError: String?

    init(
        initialPreset: NewNotePreset,
        onCreate: @escaping (NewNotePreset) -> Void,
        onImportPDF: @escaping (URL) -> String?
    ) {
        self.onCreate = onCreate
        self.onImportPDF = onImportPDF
        self._draft = State(initialValue: initialPreset)
    }

    var body: some View {
        ViewThatFits(in: .vertical) {
            options.fixedSize(horizontal: false, vertical: true)
            ScrollView { options }
        }
        .frame(idealWidth: 356, maxWidth: 356)
        .presentationBackground(NotatorTokens.surfacePopover)
        .fileImporter(isPresented: $isPDFImporterPresented, allowedContentTypes: [.pdf]) { result in
            switch result {
            case .success(let url): importError = onImportPDF(url)
            case .failure(let error): importError = error.localizedDescription
            }
        }
        .alert("PDF Import Failed", isPresented: Binding(
            get: { importError != nil },
            set: { if !$0 { importError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(importError ?? "")
        }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("New Note")
                    .font(NotatorTokens.Typography.popoverHeader)
                    .foregroundStyle(NotatorTokens.inkPrimary)

                Spacer()

                Button {
                    commitAndCreate(draft)
                } label: {
                    Text("Create")
                        .font(NotatorTokens.Typography.sectionLabel.weight(.semibold))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 14)
                        .frame(height: 32)
                        .background(Capsule().fill(NotatorTokens.accentPrimary))
                        .frame(minHeight: NotatorTokens.Layout.minTouchTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(NotatorPressButtonStyle())
            }

            Button {
                isPDFImporterPresented = true
            } label: {
                Label("Import PDF", systemImage: "doc.badge.plus")
                    .font(NotatorTokens.Typography.menuRow)
                    .foregroundStyle(NotatorTokens.accentText)
                    .frame(maxWidth: .infinity, minHeight: NotatorTokens.Layout.minTouchTarget)
                    .background(NotatorTokens.surfaceControl, in: RoundedRectangle(cornerRadius: 12))
            }
            .buttonStyle(NotatorPressButtonStyle())

            // Paper Surface strip (4 mini paper cards, 44pt tall)
            VStack(alignment: .leading, spacing: 8) {
                Text("Paper")
                    .font(NotatorTokens.Typography.sectionLabel)
                    .foregroundStyle(NotatorTokens.inkSecondary)

                HStack(spacing: 8) {
                    ForEach(NotatorTokens.PaperSurface.allCases) { surface in
                        let selected = draft.surface == surface
                        Button {
                            withAnimation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion)) {
                                draft.surface = surface
                            }
                        } label: {
                            VStack(spacing: 5) {
                                PaperSample(surface: surface, selected: selected)
                                Text(surface.shortName)
                                    .font(NotatorTokens.Typography.sectionLabel)
                                    .foregroundStyle(selected ? NotatorTokens.accentText : NotatorTokens.inkSecondary)
                                    .lineLimit(1)
                            }
                        }
                        .buttonStyle(NotatorPressButtonStyle())
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }

            Divider().overlay(NotatorTokens.borderSubtle)

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Template")
                        .font(NotatorTokens.Typography.sectionLabel)
                        .foregroundStyle(NotatorTokens.inkSecondary)
                    Spacer()
                    Text("Tap to create")
                        .font(NotatorTokens.Typography.metadata)
                        .foregroundStyle(NotatorTokens.inkMuted)
                }

                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                    ForEach(NotatorTokens.PaperTemplate.allCases) { template in
                        let selected = draft.template == template
                        Button {
                            var next = draft
                            next.template = template
                            commitAndCreate(next)
                        } label: {
                            VStack(spacing: 6) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .fill(NotatorTokens.surfaceControl.opacity(0.6))
                                    MiniTemplatePreview(
                                        surface: draft.surface,
                                        template: template,
                                        isLandscape: draft.isLandscape
                                    )
                                    .aspectRatio(
                                        draft.isLandscape ? (792.0 / 612.0) : (612.0 / 792.0),
                                        contentMode: .fit
                                    )
                                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                                            .strokeBorder(NotatorTokens.borderHairline, lineWidth: 0.75)
                                    )
                                    .padding(6)
                                }
                                .frame(height: 64)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .strokeBorder(
                                            selected ? NotatorTokens.accentPrimary : NotatorTokens.borderSubtle,
                                            lineWidth: selected ? 1.8 : 1
                                        )
                                )

                                Text(template.displayName)
                                    .font(NotatorTokens.Typography.sectionLabel)
                                    .foregroundStyle(selected ? NotatorTokens.accentText : NotatorTokens.inkPrimary)
                                    .lineLimit(1)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(NotatorPressButtonStyle(scale: 0.96))
                        .accessibilityLabel("\(template.displayName) \(draft.surface.displayName)")
                    }
                }
            }

            Divider().overlay(NotatorTokens.borderSubtle)

            // Page Size & Orientation bar: Letter | A4 segmented + compact Portrait | Landscape capsule
            HStack(spacing: 10) {
                NotatorSegmentedControl(
                    options: PageSizePreset.allCases,
                    selection: $draft.sizePreset,
                    title: \.displayName
                )

                HStack(spacing: 2) {
                    ForEach(PageOrientation.allCases) { orientation in
                        let selected = draft.orientation == orientation
                        Button {
                            withAnimation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion)) {
                                draft.orientation = orientation
                            }
                        } label: {
                            Image(systemName: orientation.symbolName)
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(selected ? NotatorTokens.accentPrimary : NotatorTokens.inkSecondary)
                                .frame(width: 36, height: 36)
                                .background(
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .fill(selected ? NotatorTokens.surfacePopover : .clear)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                .strokeBorder(
                                                    selected ? NotatorTokens.borderHairline.opacity(0.6) : .clear,
                                                    lineWidth: 1
                                                )
                                        )
                                )
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(NotatorPressButtonStyle(scale: 0.96))
                        .accessibilityLabel(orientation.displayName)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                .padding(3)
                .frame(height: 42)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(NotatorTokens.surfaceControl)
                )
            }
        }
        .padding(18)
    }

    private func commitAndCreate(_ preset: NewNotePreset) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.5)
        onCreate(preset)
    }
}

// MARK: - Page Strip, Paper Surface & Template Popover (360pt Claude Card)

private struct PaperSample: View {
    let surface: NotatorTokens.PaperSurface
    let selected: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        shape.fill(surface.fillColor)
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .overlay(shape.strokeBorder(selected ? NotatorTokens.accentPrimary : NotatorTokens.borderHairline,
                                        lineWidth: selected ? 2 : 1))
            .overlay {
                Image(systemName: "checkmark")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(surface.isDark ? Color.white : Color.black.opacity(0.76))
                    .scaleEffect(selected || reduceMotion ? 1 : 0.76)
                    .opacity(selected ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .animation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion), value: selected)
    }
}

struct PageSettingsPopover: View {
    @Bindable var store: NotatorStore
    var onImportPDFPages: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private enum Scope: String, Identifiable, CaseIterable {
        case page = "This Page"
        case notebook = "All Pages"
        var id: Self { self }
    }

    @State private var scope = Scope.page
    private var allPages: Bool { scope == .notebook }

    private var currentSurface: NotatorTokens.PaperSurface {
        store.activePage?.paperSurface ?? .warmAlabaster
    }

    private var currentTemplate: NotatorTokens.PaperTemplate {
        store.activePage?.template ?? .dotted
    }

    private var activeIsLandscape: Bool {
        guard let p = store.activePage else { return false }
        return p.widthPoints > p.heightPoints
    }

    private var activeIsPDFPage: Bool {
        store.activePage?.hasPDFBackground == true
    }

    private static let quickAddTemplates: [(label: String, template: NotatorTokens.PaperTemplate?)] = [
        ("Same", nil),
        ("Blank", .blank),
        ("Dotted", .dotted),
        ("Ruled", .ruledStandard),
        ("Grid", .grid),
        ("Cornell", .cornell),
    ]

    var body: some View {
        ViewThatFits(in: .vertical) {
            popoverContent
            ScrollView(.vertical, showsIndicators: false) {
                popoverContent
            }
        }
    }

    private var popoverContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Text("Pages & Paper")
                    .font(NotatorTokens.Typography.popoverHeader)
                    .foregroundStyle(NotatorTokens.inkPrimary)

                if activeIsPDFPage {
                    Label("PDF", systemImage: "doc.richtext")
                        .font(NotatorTokens.Typography.sectionLabel)
                        .foregroundStyle(NotatorTokens.accentText)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(NotatorTokens.accentSubtle))
                }

                Spacer()
                let count = max(store.activeNotebook?.pages.count ?? 1, 1)
                Text("\(min(store.activePageIndex + 1, count)) of \(count)")
                    .font(NotatorTokens.Typography.numericReadout)
                    .foregroundStyle(NotatorTokens.inkSecondary)
            }

            // Horizontal orientation-proportional page thumbnail strip + 1-tap Add Same as Current
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .bottom, spacing: 12) {
                        if let nb = store.activeNotebook {
                            ForEach(Array(nb.pages.enumerated()), id: \.element.id) { idx, page in
                                let selected = idx == store.activePageIndex
                                let isLandscape = page.canvasWidthPoints > page.heightPoints
                                let thumbW: CGFloat = isLandscape ? 88 : 64
                                let thumbH: CGFloat = isLandscape ? 64 : 88
                                Button {
                                    store.selectPage(at: idx)
                                } label: {
                                    VStack(spacing: 6) {
                                        PageVectorThumbnailView(
                                            bridge: store.bridge,
                                            pageId: page.id,
                                            surface: page.paperSurface,
                                            revision: store.thumbnailRevision
                                        )
                                        .frame(width: thumbW, height: thumbH)
                                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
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
                                .buttonStyle(NotatorPressButtonStyle())
                                .accessibilityLabel("Page \(idx + 1)")
                                .accessibilityAddTraits(selected ? .isSelected : [])
                                .id(page.id)
                                .scrollTransition(.interactive, axis: .horizontal) { view, phase in
                                    view.opacity(phase.isIdentity ? 1 : 0.54)
                                }
                            }
                        }

                        let addW: CGFloat = activeIsLandscape ? 88 : 64
                        let addH: CGFloat = activeIsLandscape ? 64 : 88
                        Button {
                            store.addPageToActiveNotebook()
                        } label: {
                            VStack(spacing: 6) {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(NotatorTokens.surfaceControl)
                                    .frame(width: addW, height: addH)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(NotatorTokens.borderHairline, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                                    )
                                    .overlay {
                                        Image(systemName: "plus")
                                            .font(.system(size: 20, weight: .medium))
                                            .foregroundStyle(NotatorTokens.accentPrimary)
                                    }
                                Text("Add")
                                    .font(NotatorTokens.Typography.sectionLabel)
                                    .foregroundStyle(NotatorTokens.accentText)
                            }
                        }
                        .buttonStyle(NotatorPressButtonStyle())
                        .accessibilityLabel("Add Page Same as Current")
                    }
                    .padding(.vertical, 2)
                }
                .onAppear {
                    if let id = store.activePage?.id { proxy.scrollTo(id, anchor: .center) }
                }
                .onChange(of: store.activePage?.id) { _, id in
                    if let id {
                        withAnimation(reduceMotion ? nil : NotatorTokens.Motion.micro(reduceMotion: false)) {
                            proxy.scrollTo(id)
                        }
                    }
                }
            }
            .frame(height: 118)

            let pages = store.activeNotebook?.pages ?? []
            if pages.count > 1 {
                NotatorSegmentedControl(options: Scope.allCases, selection: $scope, title: \.rawValue)
                    .accessibilityLabel("Change paper on")
            }
            let mixedColors = allPages && pages.contains { $0.paperSurface != currentSurface }
            let mixedTemplates = allPages && pages.contains { $0.template != currentTemplate }

            // 4 Paper Surface Swatches (44pt tall)
            VStack(alignment: .leading, spacing: 8) {
                Text(mixedColors ? "Paper Color · Mixed" : "Paper Color")
                    .font(NotatorTokens.Typography.sectionLabel)
                    .foregroundStyle(NotatorTokens.inkSecondary)

                HStack(spacing: 10) {
                    ForEach(NotatorTokens.PaperSurface.allCases) { surface in
                        let selected = surface == currentSurface && !mixedColors
                        Button {
                            store.updateActivePageAppearance(surface: surface, allPages: allPages)
                        } label: {
                            VStack(spacing: 6) {
                                PaperSample(surface: surface, selected: selected)
                                Text(surface.shortName)
                                    .font(NotatorTokens.Typography.sectionLabel)
                                    .foregroundStyle(selected ? NotatorTokens.accentText : NotatorTokens.inkSecondary)
                                    .lineLimit(1)
                            }
                        }
                        .buttonStyle(NotatorPressButtonStyle())
                        .accessibilityLabel(surface.displayName)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }

            Divider().overlay(NotatorTokens.borderSubtle)

            templateOptions(mixedTemplates: mixedTemplates)

            Divider().overlay(NotatorTokens.borderSubtle)
            quickAdd
        }
        .padding(NotatorTokens.Layout.popoverPadding)
        .onChange(of: store.activePage?.id) { scope = .page }
    }

    private func templateOptions(mixedTemplates: Bool) -> some View {
        // 6 Paper Templates (shared visual MiniTemplatePreview tiles)
        VStack(alignment: .leading, spacing: 8) {
            Text(mixedTemplates ? "Template · Mixed" : "Template")
                .font(NotatorTokens.Typography.sectionLabel)
                .foregroundStyle(NotatorTokens.inkSecondary)

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                ForEach(NotatorTokens.PaperTemplate.allCases) { template in
                    let selected = template == currentTemplate && !mixedTemplates
                    Button {
                        store.updateActivePageAppearance(template: template, allPages: allPages)
                    } label: {
                        VStack(spacing: 5) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(selected ? NotatorTokens.accentSubtle.opacity(0.6) : NotatorTokens.surfaceControl.opacity(0.6))
                                MiniTemplatePreview(
                                    surface: currentSurface,
                                    template: template,
                                    isLandscape: activeIsLandscape
                                )
                                .aspectRatio(
                                    activeIsLandscape ? (792.0 / 612.0) : (612.0 / 792.0),
                                    contentMode: .fit
                                )
                                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .strokeBorder(NotatorTokens.borderHairline, lineWidth: 0.75)
                                )
                                .padding(5)
                            }
                            .frame(height: 54)
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(selected ? NotatorTokens.accentPrimary : NotatorTokens.borderSubtle, lineWidth: selected ? 1.8 : 1)
                            )

                            Text(template.displayName)
                                .font(NotatorTokens.Typography.sectionLabel)
                                .foregroundStyle(selected ? NotatorTokens.accentText : NotatorTokens.inkPrimary)
                                .lineLimit(1)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(NotatorPressButtonStyle())
                    .accessibilityLabel(template.displayName)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
    }

    private var quickAdd: some View {
        // Compact 1-row Quick Add strip (inherits current surface & page dimensions)
        VStack(alignment: .leading, spacing: 6) {
            Text("Quick Add")
                .font(NotatorTokens.Typography.sectionLabel)
                .foregroundStyle(NotatorTokens.inkSecondary)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Self.quickAddTemplates, id: \.label) { item in
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.45)
                            store.addPageToActiveNotebook(template: item.template)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "plus")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(NotatorTokens.accentPrimary)
                                Text(item.label)
                                    .font(NotatorTokens.Typography.sectionLabel)
                                    .foregroundStyle(NotatorTokens.inkPrimary)
                            }
                            .padding(.horizontal, 10)
                            .frame(minHeight: 44)
                            .background(
                                Capsule()
                                    .fill(NotatorTokens.surfaceControl)
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(NotatorTokens.borderSubtle, lineWidth: 1)
                            )
                        }
                        .buttonStyle(NotatorPressButtonStyle())
                    }

                    if let onImportPDFPages {
                        Button {
                            withAnimation(NotatorTokens.Motion.popoverOut(reduceMotion: reduceMotion)) {
                                store.activePopover = .none
                            }
                            onImportPDFPages()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "doc.badge.plus")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(NotatorTokens.accentPrimary)
                                Text("PDF…")
                                    .font(NotatorTokens.Typography.sectionLabel)
                                    .foregroundStyle(NotatorTokens.inkPrimary)
                            }
                            .padding(.horizontal, 10)
                            .frame(minHeight: 44)
                            .background(
                                Capsule()
                                    .fill(NotatorTokens.surfaceControl)
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(NotatorTokens.borderSubtle, lineWidth: 1)
                            )
                        }
                        .buttonStyle(NotatorPressButtonStyle())
                        .accessibilityLabel("Import PDF Pages")
                    }
                }
            }
            .contentMargins(.horizontal, NotatorTokens.Layout.popoverPadding, for: .scrollContent)
            .padding(.horizontal, -NotatorTokens.Layout.popoverPadding)
        }
    }
}

// MARK: - Custom Claude-Grade Anchored Overflow Menu Popover (344pt Card, 48pt Rows)

struct OverflowMenuPopover: View {
    @Bindable var store: NotatorStore
    let isCompactWidth: Bool
    var onExportPDF: () -> Void
    var onImportPDFPages: () -> Void = {}

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmClearArmed: Bool = false
    @State private var clearResetTask: Task<Void, Never>?

    var body: some View {
        ViewThatFits(in: .vertical) {
            menuContent
            ScrollView(.vertical, showsIndicators: false) {
                menuContent
            }
        }
        .onChange(of: store.toolSettings) { _, _ in
            store.syncBrush()
        }
        .onDisappear {
            clearResetTask?.cancel()
            confirmClearArmed = false
        }
    }

    private enum Panel: String {
        case actions = "More Options"
        case writing = "Writing & Pencil"
        case diagnostics = "Diagnostics"
    }

    @State private var panel = Panel.actions

    private func show(_ next: Panel) {
        clearResetTask?.cancel()
        confirmClearArmed = false
        withAnimation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion)) {
            panel = next
        }
    }

    private var menuContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            if panel != .actions {
                menuActionRow(title: panel.rawValue, symbol: "chevron.left") { show(.actions) }
                    .accessibilityLabel("Back to More Options")
                sectionDivider
            }
            switch panel {
            case .actions: actions
            case .writing: writing
            case .diagnostics: diagnostics
            }
        }
        .padding(10)
        .id(panel)
        .transition(.opacity)
    }

    @ViewBuilder
    private var actions: some View {
        let strokeCount = store.bridge.pageStrokeCount()
        if isCompactWidth {
            let count = max(store.activeNotebook?.pages.count ?? 1, 1)
            let current = min(store.activePageIndex + 1, count)

            menuActionRow(
                title: "Pages",
                symbol: "doc.on.doc",
                trailingText: "\(current) / \(count)",
                showChevron: true
            ) {
                withAnimation(NotatorTokens.Motion.popoverIn(reduceMotion: reduceMotion)) {
                    store.activePopover = .pageSettings
                }
            }

            if store.canRedo {
                menuActionRow(title: "Redo", symbol: "arrow.uturn.forward") {
                    store.performRedo()
                    dismiss()
                }
            }

            sectionDivider
        }

        // Document Actions
        menuActionRow(title: "Export PDF", symbol: "square.and.arrow.up") {
            dismiss()
            onExportPDF()
        }

        menuActionRow(
            title: store.agentShare == nil ? "Share with Agent…" : "Stop Sharing",
            symbol: store.agentShare == nil ? "person.crop.circle.badge.plus" : "stop.circle",
            isSelected: store.agentShare != nil
        ) {
            dismiss()
            if let share = store.agentShare {
                share.stop()
            } else {
                store.showingAgentSheet = true
            }
        }

        menuActionRow(title: "Import PDF Pages…", symbol: "doc.badge.plus") {
            dismiss()
            onImportPDFPages()
        }

        menuActionRow(
            title: "Scratch Paper",
            symbol: "rectangle.righthalf.inset.filled",
            isSelected: store.scratchPaper != nil
        ) {
            dismiss()
            if store.scratchPaper == nil {
                store.openScratchPaper()
            } else {
                store.closeScratchPaper()
            }
        }
        .accessibilityHint("Opens a separate writing space saved with this notebook and left out of PDF exports.")

        menuActionRow(title: "Extend Right Margin", symbol: "arrow.right.to.line") {
            dismiss()
            store.extendRightMargin()
        }
        .accessibilityHint("Adds more writing room to this page, included when you export it.")

        sectionDivider

        HStack(spacing: 4) {
            fitButton("Fit Page", symbol: "arrow.down.right.and.arrow.up.left", selected: store.preferredFitMode == .fitPage) {
                store.resetZoom(animated: !reduceMotion)
            }
            fitButton("Fit Width", symbol: "arrow.left.and.right", selected: store.preferredFitMode == .fitWidth) {
                store.fitPageWidth(animated: !reduceMotion)
            }
            Text("\(Int(round(store.currentRelativeZoom * 100)))%")
                .font(NotatorTokens.Typography.numericReadout)
                .foregroundStyle(NotatorTokens.inkSecondary)
                .padding(.horizontal, 6)
        }
        .padding(.horizontal, 8)
        .frame(height: NotatorTokens.Layout.menuRowHeight)

        menuToggleRow(
            title: "Straightedge",
            symbol: "ruler",
            isOn: Binding(
                get: { store.toolSettings.isRulerVisible },
                set: { _ in store.toggleRuler() }
            )
        )
        menuToggleRow(
            title: "Writing Strip",
            symbol: "text.magnifyingglass",
            isOn: Binding(
                get: { store.isWritingStripVisible },
                set: { store.setWritingStripVisible($0) }
            )
        )
        menuActionRow(title: Panel.writing.rawValue, symbol: "pencil.tip", showChevron: true) {
            show(.writing)
        }

        sectionDivider

        // Workspace & Diagnostics
        menuActionRow(title: "Focus Mode", symbol: "eye.slash") {
            withAnimation(NotatorTokens.Motion.standard(reduceMotion: reduceMotion)) {
                store.activePopover = .none
                store.focusMode = true
            }
        }

        menuActionRow(
            title: "Page Info",
            symbol: "info.circle",
            trailingText: "\(strokeCount) strokes",
            showChevron: true
        ) {
            withAnimation(NotatorTokens.Motion.popoverIn(reduceMotion: reduceMotion)) {
                store.activePopover = .pageInfo(fromOverflow: true)
            }
        }

        menuActionRow(title: Panel.diagnostics.rawValue, symbol: "waveform.path.ecg", showChevron: true) {
            show(.diagnostics)
        }

        sectionDivider

        // Two-Tap Inline Destructive Clear Page Confirmation
        Button {
            if confirmClearArmed {
                clearResetTask?.cancel()
                confirmClearArmed = false
                store.clearActivePage()
                dismiss()
            } else {
                withAnimation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion)) {
                    confirmClearArmed = true
                }
                clearResetTask?.cancel()
                clearResetTask = Task {
                    try? await Task.sleep(for: .milliseconds(2500))
                    guard !Task.isCancelled else { return }
                    withAnimation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion)) {
                        confirmClearArmed = false
                    }
                }
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: confirmClearArmed ? "exclamationmark.triangle.fill" : "trash")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(NotatorTokens.semanticDestructive)
                    .frame(width: 22)
                Text(confirmClearArmed ? "Tap again to clear" : "Clear Page")
                    .font(NotatorTokens.Typography.menuRow)
                    .foregroundStyle(NotatorTokens.semanticDestructive)
                Spacer()
            }
            .padding(.horizontal, 14)
            .frame(height: NotatorTokens.Layout.menuRowHeight)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(confirmClearArmed ? NotatorTokens.semanticDestructive.opacity(0.14) : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(NotatorRowPressStyle(isDestructive: true))
    }

    private func fitButton(_ title: String, symbol: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            action()
            dismiss()
        } label: {
            Label(title, systemImage: symbol)
                .font(NotatorTokens.Typography.menuRow)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .foregroundStyle(selected ? NotatorTokens.accentText : NotatorTokens.inkPrimary)
                .frame(maxWidth: .infinity, minHeight: 36)
                .background(selected ? NotatorTokens.accentSubtle : NotatorTokens.surfaceControl, in: Capsule())
                .frame(height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(NotatorPressButtonStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private var writing: some View {
        menuToggleRow(
            title: "Stroke Smoothing",
            symbol: "scribble.variable",
            isOn: $store.toolSettings.cleanInk
        )
        menuToggleRow(
            title: "Reduce Latency",
            symbol: "bolt",
            isOn: $store.toolSettings.reduceLatency
        )
        menuToggleRow(
            title: "Scribble to Erase",
            symbol: "eraser.line.dashed",
            isOn: $store.toolSettings.scribbleToEraseEnabled
        )
        menuToggleRow(
            title: "Hold to Snap Shapes",
            symbol: "pentagon",
            isOn: $store.toolSettings.holdToSnapEnabled
        )
        menuToggleRow(
            title: "Snap to Grid",
            symbol: "grid",
            isOn: $store.toolSettings.snapShapesToGrid
        )
        menuToggleRow(
            title: "Draw with Finger",
            symbol: "hand.draw",
            isOn: $store.toolSettings.drawWithFinger
        )
    }

    @ViewBuilder
    private var diagnostics: some View {
        if CanvasInputLoopMode.isUIUpdateLinkSupportedByOS {
            menuToggleRow(
                title: "Low-Latency Input (A/B)",
                symbol: "bolt",
                isOn: Binding(
                    get: { store.inputLoopMode == .uiUpdateLinkLowLatency },
                    set: { enabled in
                        store.setInputLoopMode(enabled ? .uiUpdateLinkLowLatency : .metalDisplayLink)
                    }
                )
            )
            .disabled(store.isPencilLatencyRecording || store.isPencilLatencyFinalizing || store.isBenchmarkRunning)
            .opacity((store.isPencilLatencyRecording || store.isPencilLatencyFinalizing || store.isBenchmarkRunning) ? 0.55 : 1.0)
        } else {
            menuActionRow(
                title: "Low-Latency Input (A/B)",
                symbol: "bolt",
                trailingText: "iOS 18+"
            ) {}
            .disabled(true)
            .opacity(0.55)
        }

        menuActionRow(
            title: store.isPencilLatencyRecording ? "Finish Pencil Latency" : "Record Pencil Latency",
            symbol: store.isPencilLatencyRecording ? "stop.circle" : "stopwatch",
            trailingText: CanvasInputLoopMode.isPhysicalHardware ? store.inputLoopMode.shortName : "Sim N/A",
            isSelected: store.isPencilLatencyRecording
        ) {
            dismiss()
            if store.isPencilLatencyRecording {
                store.stopPencilLatencyRecording()
            } else {
                store.startPencilLatencyRecording()
            }
        }

        menuActionRow(
            title: "Replay Handwriting",
            symbol: "hand.draw",
            trailingText: store.toolSettings.activeTool == .pencil ? "Pencil" : "Pen"
        ) {
            dismiss()
            store.startBenchmark(replayHandwriting: true)
        }

        menuActionRow(
            title: "Run 120Hz Benchmark",
            symbol: "gauge.with.dots.needle.67percent",
            trailingText: store.inputLoopMode == .uiUpdateLinkLowLatency ? store.inputLoopMode.shortName : nil
        ) {
            dismiss()
            store.startBenchmark(iterations: 5)
        }
    }

    private var sectionDivider: some View {
        Rectangle()
            .fill(NotatorTokens.borderSubtle)
            .frame(height: 1)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
    }

    private func menuActionRow(
        title: String,
        symbol: String,
        trailingText: String? = nil,
        isSelected: Bool = false,
        showChevron: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(isSelected ? NotatorTokens.accentPrimary : NotatorTokens.inkSecondary)
                    .frame(width: 22)
                Text(title)
                    .font(NotatorTokens.Typography.menuRow)
                    .foregroundStyle(NotatorTokens.inkPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)
                    .layoutPriority(1)
                Spacer(minLength: 8)
                if let trailingText {
                    Text(trailingText)
                        .font(NotatorTokens.Typography.numericReadout)
                        .foregroundStyle(NotatorTokens.inkSecondary)
                }
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(NotatorTokens.accentPrimary)
                }
                if showChevron {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(NotatorTokens.inkMuted)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: NotatorTokens.Layout.menuRowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(NotatorRowPressStyle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func menuToggleRow(
        title: String,
        symbol: String,
        isOn: Binding<Bool>
    ) -> some View {
        Toggle(isOn: isOn) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(NotatorTokens.inkSecondary)
                    .frame(width: 22)
                Text(title)
                    .font(NotatorTokens.Typography.menuRow)
                    .foregroundStyle(NotatorTokens.inkPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)
            }
        }
        .tint(NotatorTokens.accentPrimary)
        .padding(.horizontal, 14)
        .frame(height: NotatorTokens.Layout.menuRowHeight)
        .contentShape(Rectangle())
    }

    private func dismiss() {
        withAnimation(NotatorTokens.Motion.popoverOut(reduceMotion: reduceMotion)) {
            store.activePopover = .none
        }
    }
}

// MARK: - Page Info Popover

struct PageInfoPopover: View {
    @Bindable var store: NotatorStore
    let showBackButton: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let strokes = store.bridge.pageStrokeCount()
        let bytes = store.bridge.pageEncodedByteSize()
        let kbString = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if showBackButton {
                    Button {
                        withAnimation(NotatorTokens.Motion.popoverIn(reduceMotion: reduceMotion)) {
                            store.activePopover = .overflowMenu
                        }
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(NotatorTokens.accentText)
                            .frame(width: 32, height: 32)
                            .background(Circle().fill(NotatorTokens.surfaceControl))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(NotatorPressButtonStyle())
                    .accessibilityLabel("Back to More Options")
                }

                Text("Page Info")
                    .font(NotatorTokens.Typography.popoverHeader)
                    .foregroundStyle(NotatorTokens.inkPrimary)
                Spacer()
            }

            Divider().overlay(NotatorTokens.borderSubtle)

            infoRow(label: "Strokes", value: "\(strokes)")
            infoRow(label: "Vector Size", value: kbString)
            if let page = store.activePage {
                if page.hasPDFBackground {
                    infoRow(label: "Source", value: "PDF Page \((page.pdfPageIndex ?? 0) + 1)")
                } else {
                    infoRow(label: "Surface", value: page.paperSurface.displayName)
                    infoRow(label: "Template", value: page.template.displayName)
                }
                infoRow(label: "Zoom", value: "\(Int(round(store.currentRelativeZoom * 100)))%")
            }
        }
        .padding(NotatorTokens.Layout.popoverPadding)
    }

    private func infoRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(NotatorTokens.Typography.menuRow)
                .foregroundStyle(NotatorTokens.inkSecondary)
            Spacer()
            Text(value)
                .font(NotatorTokens.Typography.numericReadout)
                .foregroundStyle(NotatorTokens.inkPrimary)
        }
        .frame(height: 36)
    }
}

// MARK: - Pencil Pro squeeze palette

struct PencilSqueezePalette: View {
    @Bindable var store: NotatorStore

    private var currentSurface: NotatorTokens.PaperSurface {
        store.activePage?.paperSurface ?? .warmAlabaster
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 2) {
                instruments
                Divider().frame(height: 22).padding(.horizontal, 4)
                shortcuts
            }
            VStack(spacing: 2) {
                HStack(spacing: 2) { instruments }
                HStack(spacing: 2) { shortcuts }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .solidPopoverSurface(cornerRadius: 26)
    }

    private var instruments: some View {
        ForEach(ToolKind.allCases) { tool in
            let active = store.toolSettings.activeTool == tool
            Button {
                store.chooseSqueezeTool(tool)
            } label: {
                ToolGlyph(tool: tool, selected: active)
                    .frame(width: 44, height: 44)
                    .background(active ? NotatorTokens.accentSubtle : .clear, in: Circle())
                    .contentShape(Rectangle())
            }
            .buttonStyle(InstrumentPressStyle())
            .accessibilityLabel(tool.displayName)
            .accessibilityAddTraits(active ? .isSelected : [])
        }
    }

    @ViewBuilder private var shortcuts: some View {
        ForEach(0..<3, id: \.self) { slot in
            let settings = store.toolSettings
            let marker = settings.activeTool == .highlighter
            let colors = marker ? NotatorTokens.highlighterSwatches : NotatorTokens.inkSwatches
            let index = marker ? slot : settings.quickInkIndex(at: slot)
            let swatch = colors[min(max(index, 0), colors.count - 1)]
            let active = marker ? settings.selectedHighlighterIndex == slot
                : settings.selectedQuickColorSlot == slot && settings.customInkRGBA8 == nil
            Button {
                store.selectQuickColorSlot(slot, opensPalette: false)
                store.isSqueezePaletteVisible = false
            } label: {
                Circle()
                    .fill(swatch.color(for: currentSurface))
                    .frame(width: 22, height: 22)
                    .overlay(Circle().strokeBorder(NotatorTokens.borderHairline, lineWidth: 0.75))
                    .frame(width: 30, height: 30)
                    .overlay(Circle().strokeBorder(active ? NotatorTokens.accentPrimary : .clear, lineWidth: 2))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(NotatorPressButtonStyle())
            .accessibilityLabel(swatch.name)
            .accessibilityAddTraits(active ? .isSelected : [])
        }

        Button {
            store.performUndo()
            store.isSqueezePaletteVisible = false
        } label: {
            Image(systemName: "arrow.uturn.backward")
                .font(.body.weight(.medium))
                .foregroundStyle(store.canUndo ? NotatorTokens.inkPrimary : NotatorTokens.inkMuted)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .disabled(!store.canUndo)
        .buttonStyle(NotatorPressButtonStyle())
        .accessibilityLabel("Undo")
    }
}

/// Clamp the measured palette, including the second row in a narrow window.
struct SqueezePlacement: Layout {
    let anchor: CGPoint

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let palette = subviews.first else { return }
        let safe = bounds.insetBy(dx: NotatorTokens.Layout.chromeInset, dy: NotatorTokens.Layout.chromeInset)
        let fit = ProposedViewSize(width: safe.width, height: nil)
        let size = palette.sizeThatFits(fit)
        palette.place(at: origin(for: size, in: safe), proposal: fit)
    }

    func origin(for size: CGSize, in safe: CGRect) -> CGPoint {
        let x = min(max(anchor.x - size.width / 2, safe.minX), safe.maxX - size.width)
        let above = anchor.y - size.height - 22
        let y = above >= safe.minY ? above : anchor.y + 22
        return CGPoint(x: x, y: min(max(y, safe.minY), safe.maxY - size.height))
    }
}
