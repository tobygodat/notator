import SwiftUI

/// The silhouettes share a 24-point drawing space. Only the artwork moves inside the hit target.
struct ToolGlyph: View {
    let tool: ToolKind
    let selected: Bool
    var eraserContact = false
    @Environment(\.instrumentPressed) private var buttonPressed
    private var pressed: Bool { buttonPressed || eraserContact }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var tilt: Double {
        switch tool {
        case .pen, .pencil: 3
        case .highlighter: 5
        case .eraser: 0
        case .lasso: -6
        }
    }

    var body: some View {
        let down = pressed && !reduceMotion
        let ink = selected ? NotatorTokens.accentText : NotatorTokens.inkSecondary
        Canvas { context, _ in
            func line(_ points: [CGPoint], fill: Double = 0, closed: Bool = false) {
                var path = Path()
                path.addLines(points)
                if closed { path.closeSubpath() }
                if fill > 0 { context.fill(path, with: .color(ink.opacity(fill))) }
                context.stroke(path, with: .color(ink), style: StrokeStyle(lineWidth: 1.65, lineCap: .round, lineJoin: .round))
            }
            func dot(_ x: CGFloat, _ y: CGFloat, radius: CGFloat) {
                context.fill(Path(ellipseIn: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)),
                             with: .color(ink))
            }
            func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }

            let tint = selected ? 0.25 : 0.10
            switch tool {
            case .pen:
                line([p(3, 21), p(6, 10), p(13, 6), p(18, 11), p(14, 18)], fill: tint, closed: true)
                line([p(13, 6), p(16.5, 2.5), p(21.5, 7.5), p(18, 11)], fill: 0.36)
                line([p(3, 21), p(10.5, 13.5)])
                dot(10.5, 13.5, radius: 1.9)
            case .pencil:
                line([p(3, 21), p(5, 14), p(16.5, 2.5), p(21.5, 7.5), p(10, 19)], fill: tint, closed: true)
                line([p(5, 14), p(10, 19)])
                line([p(13.5, 5.5), p(18.5, 10.5)])
                line([p(8, 16), p(16, 8)])
                line([p(3, 21), p(4, 18), p(6, 20)], fill: 1, closed: true)
            case .highlighter:
                line([p(5, 13), p(15.5, 2.5), p(22, 9), p(11.5, 19.5)], fill: tint, closed: true)
                line([p(8, 10), p(14.5, 16.5)])
                line([p(6, 14), p(3, 17), p(3, 20), p(7, 20), p(9, 17)], fill: 0.65)
                line([p(13, 21), p(21, 21)])
            case .eraser:
                line([p(2, 14.5), p(13.5, 3), p(21.5, 11), p(12.5, 20), p(7.5, 20)], fill: tint, closed: true)
                line([p(7, 9.5), p(15, 17.5)])
                dot(17.5, 20, radius: 1.1)
                dot(21, 18.5, radius: 0.85)
            case .lasso:
                var loop = Path()
                loop.move(to: p(16, 22))
                loop.addCurve(to: p(11, 17), control1: p(22, 17), control2: p(12, 11))
                loop.addCurve(to: p(21.5, 10), control1: p(10, 22), control2: p(22, 17))
                loop.addCurve(to: p(2.5, 11), control1: p(21, 0), control2: p(3, 1))
                loop.addCurve(to: p(11, 18), control1: p(2, 15.5), control2: p(6, 18))
                context.stroke(loop, with: .color(ink), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
            }
        }
        .frame(width: 24, height: 24)
        .rotationEffect(.degrees(down ? tilt : 0), anchor: tool == .lasso ? .center : .bottomLeading)
        .offset(x: down ? (tool == .eraser ? -2 : -1) : 0, y: down && tool != .eraser ? 1 : 0)
        .opacity(pressed ? 0.72 : 1)
        .animation(pressed ? NotatorTokens.Motion.pressDown(reduceMotion: reduceMotion)
                          : NotatorTokens.Motion.pressUp(reduceMotion: reduceMotion), value: pressed)
        .accessibilityHidden(true)
    }
}

struct HistoryGlyph: View {
    let redo: Bool
    let available: Bool
    @Environment(\.instrumentPressed) private var pressed
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: redo ? "arrow.uturn.forward" : "arrow.uturn.backward")
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(available ? NotatorTokens.inkPrimary : NotatorTokens.inkMuted.opacity(0.35))
            .rotationEffect(.degrees(pressed && !reduceMotion ? (redo ? 8 : -8) : 0))
            .opacity(pressed ? 0.72 : 1)
            .animation(pressed ? NotatorTokens.Motion.pressDown(reduceMotion: reduceMotion)
                              : NotatorTokens.Motion.pressUp(reduceMotion: reduceMotion), value: pressed)
            .frame(width: NotatorTokens.Layout.minTouchTarget, height: NotatorTokens.Layout.topPillHeight)
            .contentShape(Rectangle())
    }
}

private extension EnvironmentValues {
    @Entry var instrumentPressed = false
}

struct InstrumentPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.environment(\.instrumentPressed, configuration.isPressed)
    }
}
