import CNotatorCore
import SwiftUI

struct PenStrokeSample: View {
    let settings: ToolSettings
    let surface: NotatorTokens.PaperSurface

    // Preview samples stay off the document engine and never commit to a page.
    private static let previewBridge = NotatorBridge.makeInMemory()

    var body: some View {
        let brush = settings.toCBrushConfig(for: surface)
        let ink = NotatorTokens.adaptInkRGB(
            r: brush.color_r, g: brush.color_g, b: brush.color_b, paperIsDark: surface.isDark
        )
        let color = Color(.sRGB, red: Double(ink.r), green: Double(ink.g), blue: Double(ink.b), opacity: Double(brush.color_a))

        Canvas { context, size in
            context.fill(Self.samplePath(brush: brush, size: size), with: .color(color))
        }
        .background(surface.fillColor, in: RoundedRectangle(cornerRadius: 5))
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .accessibilityHidden(true)
    }

    private static func samplePath(brush: NotatorBrushConfig, size: CGSize) -> Path {
        let inset = max(5, CGFloat(brush.width_pt) * 0.75)
        let length = size.width - 2 * inset
        guard length > 0 else { return Path() }

        let samples = (0...32).map { step in
            let t = Double(step) / 32
            return NotatorInputSample(
                x: Float(inset + length * t),
                y: Float(size.height * 0.5 - 4.5 * sin(t * 2 * .pi)),
                timestamp: Double(step) / 240,
                force: Float(0.05 + 0.85 * pow(sin(t * .pi), 2)),
                altitude: 1.05,
                azimuth_x: 0.7071,
                azimuth_y: 0.7071,
                roll_angle: 0,
                estimation_id: 0,
                is_predicted: 0,
                _pad: (0, 0, 0, 0, 0, 0, 0)
            )
        }

        previewBridge.setBrush(brush)
        _ = previewBridge.strokeBegin(samples[0])
        _ = previewBridge.strokeAppend(Array(samples.dropFirst()))
        defer { _ = previewBridge.strokeCancel() }

        var path = Path()
        previewBridge.withActiveVertices { vertices in
            for index in stride(from: 0, to: vertices.count, by: 3) {
                let a = vertices[index]
                let b = vertices[index + 1]
                let c = vertices[index + 2]
                path.move(to: CGPoint(x: CGFloat(a.x), y: CGFloat(a.y)))
                path.addLine(to: CGPoint(x: CGFloat(b.x), y: CGFloat(b.y)))
                path.addLine(to: CGPoint(x: CGFloat(c.x), y: CGFloat(c.y)))
                path.closeSubpath()
            }
        }
        return path
    }
}
