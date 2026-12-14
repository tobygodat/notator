import CNotatorCore
import CoreGraphics
import Foundation
import UIKit

/// Crisp vector PDF exporter driven directly by Rust `notator_page_export_strokes_json`,
/// imported vector PDF backgrounds via `PDFDocumentStore`, and procedural paper templates
/// via `UIGraphicsPDFRenderer`.
public enum VectorPDFExporter {
    /// Exports a multi-page notebook to a temporary PDF file ready for `ShareLink` / `UIActivityViewController`.
    @MainActor
    public static func exportNotebook(
        title: String,
        pages: [ExportPageData]
    ) throws -> URL {
        let safeName = title
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
        let fileName = (safeName.isEmpty ? "Notator Note" : safeName) + ".pdf"
        let outURL = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)

        let meta: [String: Any] = [
            kCGPDFContextCreator as String: "Notator",
            kCGPDFContextTitle as String: title,
        ]
        let format = UIGraphicsPDFRendererFormat()
        format.documentInfo = meta

        let defaultRect = CGRect(x: 0, y: 0, width: 612, height: 792)
        let renderer = UIGraphicsPDFRenderer(bounds: defaultRect, format: format)

        try renderer.writePDF(to: outURL) { context in
            let exportPages: [ExportPageData] = pages.isEmpty
                ? [ExportPageData(pageId: "empty", widthPt: 612, heightPt: 792, surfaceRaw: 0, templateRaw: 1, strokes: [])]
                : pages

            for page in exportPages {
                let pageRect = CGRect(
                    x: 0,
                    y: 0,
                    width: CGFloat(page.widthPt + page.rightMarginPoints),
                    height: CGFloat(page.heightPt)
                )
                context.beginPage(withBounds: pageRect, pageInfo: [:])
                let cg = context.cgContext

                drawBackground(
                    in: cg, rect: pageRect, sourceWidth: CGFloat(page.widthPt),
                    assetId: page.pdfAssetId, pageIndex: page.pdfPageIndex,
                    surface: page.paperSurface, template: page.template
                ) {
                    drawPaper(in: cg, rect: pageRect, surface: page.paperSurface, template: page.template)
                }

                // 2. Highlighters first (behind ink)
                let effectivePaperIsDark = page.paperSurface.isDark
                cg.saveGState()
                cg.setBlendMode(effectivePaperIsDark ? .screen : .multiply)
                for stroke in page.strokes where stroke.isHighlighter {
                    drawExportStroke(stroke, in: cg, paperIsDark: effectivePaperIsDark)
                }
                cg.restoreGState()

                // 3. Pen & pencil strokes on top (adapting neutral Obsidian <-> Warm Ivory to paper surface)
                for stroke in page.strokes where !stroke.isHighlighter {
                    drawExportStroke(stroke, in: cg, paperIsDark: effectivePaperIsDark)
                }
            }
        }

        return outURL
    }

    @MainActor
    static func drawBackground(
        in cg: CGContext, rect: CGRect, sourceWidth: CGFloat, assetId: String?, pageIndex: Int?,
        surface: NotatorTokens.PaperSurface, template: NotatorTokens.PaperTemplate,
        drawPaper: () -> Void
    ) {
        guard let assetId, let pageIndex else {
            drawPaper()
            return
        }
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.setFillColor(UIColor.white.cgColor)
        cg.fill(rect)
        PDFDocumentStore.shared.drawPDFPage(
            assetId: assetId, pageIndex: pageIndex, in: cg,
            targetRect: CGRect(origin: rect.origin, size: CGSize(width: sourceWidth, height: rect.height))
        )
        guard surface != .purePaper || template != .blank else { return }

        // Match pdf_paper_frag, including opaque white scans. Blend the complete
        // paper once so the rules don't get tinted a second time by the fill.
        if surface.isDark {
            cg.setBlendMode(.difference)
            cg.setFillColor(UIColor.white.cgColor)
            cg.fill(rect)
        }
        cg.setBlendMode(surface.isDark ? .screen : .multiply)
        cg.beginTransparencyLayer(auxiliaryInfo: nil)
        drawPaper()
        cg.endTransparencyLayer()
    }

    /// Shared CoreGraphics vector paper renderer (PDF export & library card previews).
    public static func drawPaper(
        in cg: CGContext,
        rect: CGRect,
        surface: NotatorTokens.PaperSurface,
        template: NotatorTokens.PaperTemplate
    ) {
        cg.saveGState()
        cg.setFillColor(surface.fillUIColor.cgColor)
        cg.fill(rect)

        let sp = CGFloat(template.spacingPoints)
        guard template != .blank, sp > 0.5 else {
            cg.restoreGState()
            return
        }

        let ruleCG = surface.ruleUIColor.cgColor
        let marginCG = surface.marginUIColor.cgColor
        cg.setLineWidth(0.55)

        switch template {
        case .blank:
            break

        case .dotted:
            cg.setFillColor(ruleCG)
            var y = (ceil(32 / sp - 0.5) + 0.5) * sp
            while y <= rect.height - 28 {
                var x = (ceil(24 / sp - 0.5) + 0.5) * sp
                while x <= rect.width - 24 {
                    cg.fillEllipse(in: CGRect(x: x - 0.85, y: y - 0.85, width: 1.7, height: 1.7))
                    x += sp
                }
                y += sp
            }

        case .ruledNarrow, .ruledStandard:
            cg.setStrokeColor(ruleCG)
            var y: CGFloat = 64
            while y <= rect.height - 28 {
                cg.move(to: CGPoint(x: 0, y: y))
                cg.addLine(to: CGPoint(x: rect.width, y: y))
                y += sp
            }
            cg.strokePath()

            cg.setStrokeColor(marginCG)
            cg.setLineWidth(0.75)
            cg.move(to: CGPoint(x: 68, y: 0))
            cg.addLine(to: CGPoint(x: 68, y: rect.height))
            cg.strokePath()

        case .grid:
            cg.setStrokeColor(ruleCG)
            var x: CGFloat = sp
            while x < rect.width {
                cg.move(to: CGPoint(x: x, y: 0))
                cg.addLine(to: CGPoint(x: x, y: rect.height))
                x += sp
            }
            var y: CGFloat = sp
            while y < rect.height {
                cg.move(to: CGPoint(x: 0, y: y))
                cg.addLine(to: CGPoint(x: rect.width, y: y))
                y += sp
            }
            cg.strokePath()

        case .cornell:
            let headerY: CGFloat = 76
            let summaryY: CGFloat = rect.height - 126
            let cueX: CGFloat = min(176, rect.width * 0.29)

            cg.setStrokeColor(ruleCG)
            var y = headerY + sp
            while y <= rect.height - 24 {
                let startX = y >= summaryY ? 0 : cueX
                cg.move(to: CGPoint(x: startX, y: y))
                cg.addLine(to: CGPoint(x: rect.width, y: y))
                y += sp
            }
            cg.strokePath()

            cg.setStrokeColor(marginCG)
            cg.setLineWidth(0.85)
            cg.move(to: CGPoint(x: 0, y: headerY))
            cg.addLine(to: CGPoint(x: rect.width, y: headerY))
            cg.move(to: CGPoint(x: 0, y: summaryY))
            cg.addLine(to: CGPoint(x: rect.width, y: summaryY))
            cg.move(to: CGPoint(x: cueX, y: headerY))
            cg.addLine(to: CGPoint(x: cueX, y: summaryY))
            cg.strokePath()
        }

        cg.restoreGState()
    }

    /// Renders a smooth variable-width vector stroke from Rust's resampled centerline points.
    public static func drawExportStroke(_ stroke: ExportStroke, in cg: CGContext, paperIsDark: Bool = false) {
        let rgb: (r: Float, g: Float, b: Float) = stroke.isHighlighter
            ? (stroke.r, stroke.g, stroke.b)
            : NotatorTokens.adaptInkRGB(r: stroke.r, g: stroke.g, b: stroke.b, paperIsDark: paperIsDark)
        let graphite = stroke.tool == NOTATOR_TOOL_PENCIL.rawValue
        let color = UIColor(
            red: CGFloat(rgb.r),
            green: CGFloat(rgb.g),
            blue: CGFloat(rgb.b),
            alpha: graphite ? 1 : CGFloat(stroke.a)
        )
        cg.saveGState()
        if graphite {
            cg.setAlpha(CGFloat(stroke.a))
            cg.beginTransparencyLayer(auxiliaryInfo: nil)
        }
        cg.setLineCap(.round)
        cg.setLineJoin(.round)
        cg.setStrokeColor(color.cgColor)
        cg.setFillColor(color.cgColor)

        if stroke.isHighlighter, stroke.points.count >= 2, let first = stroke.points.first {
            // Composite the whole marker path once, including retraces and corner joins.
            cg.setLineCap(.butt)
            cg.setLineWidth(CGFloat(first.w))
            cg.move(to: CGPoint(x: CGFloat(first.x), y: CGFloat(first.y)))
            for point in stroke.points.dropFirst() {
                cg.addLine(to: CGPoint(x: CGFloat(point.x), y: CGFloat(point.y)))
            }
            cg.strokePath()
        } else if stroke.points.count >= 2 {
            for i in 0..<(stroke.points.count - 1) {
                let a = stroke.points[i]
                let b = stroke.points[i + 1]
                let width = CGFloat((a.w + b.w) * 0.5)
                cg.setLineWidth(max(width, 0.35))
                cg.move(to: CGPoint(x: CGFloat(a.x), y: CGFloat(a.y)))
                cg.addLine(to: CGPoint(x: CGFloat(b.x), y: CGFloat(b.y)))
                cg.strokePath()
            }
        } else if let p = stroke.points.first {
            let r = CGFloat(max(p.w * 0.5, 0.5))
            cg.fillEllipse(in: CGRect(x: CGFloat(p.x) - r, y: CGFloat(p.y) - r, width: r * 2, height: r * 2))
        }

        if graphite { cg.endTransparencyLayer() }
        cg.restoreGState()
    }
}
