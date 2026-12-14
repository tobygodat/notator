import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct AnswerImage: Sendable {
    let page: PageSummary
    let ink: InkSnapshot
    let pdfURL: URL?

    @MainActor
    init?(page: PageSummary, bridge: NotatorBridge) {
        guard let ink = bridge.snapshot(pageID: page.id) else { return nil }
        self.page = page
        self.ink = ink
        pdfURL = page.pdfAssetId.map { PDFDocumentStore.shared.assetURL(for: $0) }
    }

    func png(region: CGRect? = nil) throws -> Data {
        let width = CGFloat(page.canvasWidthPoints)
        let height = CGFloat(page.heightPoints)
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        let crop = region ?? rect
        guard !crop.isEmpty, rect.contains(crop) else { throw CocoaError(.fileReadCorruptFile) }
        let scale = 1600 / max(crop.width, crop.height)
        let w = max(1, Int((crop.width * scale).rounded()))
        let h = max(1, Int((crop.height * scale).rounded()))
        guard let cg = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                 space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw CocoaError(.fileWriteUnknown) }
        cg.scaleBy(x: CGFloat(w) / crop.width, y: CGFloat(h) / crop.height)
        // PDF coordinates start at the bottom, while Pencil and the selection start at the top.
        cg.translateBy(x: -crop.minX, y: crop.maxY - height)
        if let pdfURL {
            guard let index = page.pdfPageIndex, let doc = CGPDFDocument(pdfURL as CFURL),
                  index >= 0, index < doc.numberOfPages, let source = doc.page(at: index + 1)
            else { throw CocoaError(.fileReadCorruptFile) }
            cg.setFillColor(gray: 1, alpha: 1)
            cg.fill(rect)
            let background = CGRect(x: 0, y: 0, width: CGFloat(page.widthPoints), height: height)
            cg.saveGState()
            cg.clip(to: background)
            PDFDocumentStore.drawPDFPageYUp(source, in: cg, targetYUpRect: background)
            cg.restoreGState()
        }
        cg.translateBy(x: 0, y: height)
        cg.scaleBy(x: 1, y: -1)
        if pdfURL == nil {
            VectorPDFExporter.drawPaper(in: cg, rect: rect, surface: page.paperSurface, template: page.template)
        }
        let bytes = NSMutableData()
        guard ink.draw(in: cg, dark: pdfURL == nil && page.paperSurface.isDark),
              let image = cg.makeImage(),
              let destination = CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination), bytes.length <= 6 * 1024 * 1024
        else { throw CocoaError(.fileWriteUnknown) }
        return bytes as Data
    }
}
