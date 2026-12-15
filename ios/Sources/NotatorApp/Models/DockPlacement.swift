import Foundation

public enum DockEdge: String, CaseIterable, Codable, Sendable {
    case bottom, left, right, top, floating

    public var isHorizontal: Bool { self != .left && self != .right }
}

/// Coordinates are local to the editor's safe area, above the Writing Strip.
struct DockPlacement {
    let container: CGSize
    let strip: CGFloat
    let edge: DockEdge
    private let room: CGFloat
    private let shortcuts: Int
    let center: CGPoint
    let size: CGSize
    let showsPresets: Bool
    let shortcutSlots: Int
    let showsDividers: Bool
    let spacing: CGFloat
    let endPadding: CGFloat
    let top: CGFloat
    let bottom: CGFloat

    static let sharedRowWidth: CGFloat = 1140

    static func topInset(width: CGFloat) -> CGFloat {
        let inset = NotatorTokens.Layout.chromeInset
        let title = NotatorTokens.Layout.topPillHeight
        if width >= sharedRowWidth {
            return inset + (title - NotatorTokens.Layout.penDockHeight) / 2
        }
        return inset + title + 6
    }

    init(container: CGSize, strip: CGFloat, preferred: DockEdge, fraction: CGPoint, shortcuts: Int) {
        self.container = container
        self.strip = strip
        self.shortcuts = shortcuts
        let inset = NotatorTokens.Layout.chromeInset
        let bar = NotatorTokens.Layout.penDockHeight
        let target = NotatorTokens.Layout.minTouchTarget
        let controls = ToolKind.allCases.count + 2
        let upper = NotatorTokens.Layout.topPillHeight + inset * 2
        bottom = strip + inset
        room = container.height - upper - bottom
        edge = !preferred.isHorizontal && room < CGFloat(controls) * target + 12 ? .bottom : preferred
        top = edge == .top ? Self.topInset(width: container.width) : upper
        // Leave the title and page controls at least 255 points each on a shared top row.
        let shared = edge == .top && container.width >= Self.sharedRowWidth
        let axis = edge.isHorizontal ? container.width - (shared ? 540 : 0) : room
        let capacity = max(0, Int((axis - 12) / target) - controls)
        shortcutSlots = min(shortcuts, capacity)
        showsPresets = capacity >= shortcutSlots + 4
        let count = controls + shortcutSlots + (showsPresets ? 4 : 0)
        let extra = max(0, axis - CGFloat(count) * target)
        let margin = edge.isHorizontal ? min(inset, floor(extra / 4)) : 0
        let spare = extra - 2 * margin
        endPadding = min(10, spare / 2)
        showsDividers = spare >= 50
        let gaps = CGFloat(count - 1 + (showsDividers ? 2 : 0))
        let dividers: CGFloat = showsDividers ? 18 : 0
        spacing = min(4, (spare - 2 * endPadding - dividers) / gaps)
        let length = CGFloat(count) * target + spacing * gaps + dividers + 2 * endPadding
        size = edge.isHorizontal ? CGSize(width: length, height: bar) : CGSize(width: bar, height: length)
        let midX = container.width / 2
        let midY = upper + room / 2
        switch edge {
        case .top: center = CGPoint(x: midX, y: top + bar / 2)
        case .bottom: center = CGPoint(x: midX, y: container.height - bottom - bar / 2)
        case .left: center = CGPoint(x: inset + bar / 2, y: midY)
        case .right: center = CGPoint(x: container.width - inset - bar / 2, y: midY)
        case .floating:
            center = CGPoint(
                x: midX + (fraction.x - 0.5) * max(0, container.width - length - 2 * inset),
                y: midY + (fraction.y - 0.5) * max(0, room - bar)
            )
        }
    }

    var frame: CGRect {
        CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height)
    }

    // Keep the same part of the toolbar under the finger when changing orientation.
    func drag(from start: CGPoint, to finger: CGPoint) -> (landing: DockPlacement, center: CGPoint) {
        let next = destination(at: finger)
        let layout = DockPlacement(container: container, strip: strip, preferred: next,
                                   fraction: .zero, shortcuts: shortcuts)
        let grab = edge.isHorizontal
            ? (start.x - center.x) / size.width
            : (start.y - center.y) / size.height
        let across = edge.isHorizontal ? start.y - center.y : start.x - center.x
        let raw = CGPoint(x: finger.x - (next.isHorizontal ? grab * layout.size.width : across),
                          y: finger.y - (next.isHorizontal ? across : grab * layout.size.height))
        if next == .floating {
            let landing = DockPlacement(container: container, strip: strip, preferred: next,
                                        fraction: layout.fraction(for: raw), shortcuts: shortcuts)
            return (landing, landing.center)
        }
        let halfW = layout.size.width / 2
        let halfH = layout.size.height / 2
        let clamped = CGPoint(x: max(halfW, min(container.width - halfW, raw.x)),
                              y: max(halfH, min(container.height - strip - halfH, raw.y)))
        return (layout, clamped)
    }

    var popoverEdge: DockEdge {
        guard edge == .floating else { return edge }
        return center.y < container.height / 2 ? .top : .bottom
    }

    func destination(at finger: CGPoint) -> DockEdge {
        let distances: [(DockEdge, CGFloat)] = [
            (.top, finger.y - Self.topInset(width: container.width)),
            (.bottom, container.height - bottom - finger.y),
            (.left, finger.x - NotatorTokens.Layout.chromeInset),
            (.right, container.width - NotatorTokens.Layout.chromeInset - finger.x)
        ]
        let canFitSide = room >= CGFloat(ToolKind.allCases.count + 2) * NotatorTokens.Layout.minTouchTarget + 12
        let nearest = distances.filter { canFitSide || $0.0.isHorizontal }.min { $0.1 < $1.1 }
        guard let nearest, nearest.1 <= NotatorTokens.Layout.penDockHeight else { return .floating }
        return nearest.0
    }

    func fraction(for point: CGPoint) -> CGPoint {
        let inset = NotatorTokens.Layout.chromeInset
        let horizontalSpace = max(0, container.width - size.width)
        let margin = min(inset, horizontalSpace / 2)
        func normalized(_ offset: CGFloat, span: CGFloat) -> CGFloat {
            span > 0 ? min(1, max(0, offset / span)) : 0.5
        }
        return CGPoint(
            x: normalized(point.x - size.width / 2 - margin, span: horizontalSpace - margin * 2),
            y: normalized(point.y - top - size.height / 2, span: room - size.height)
        )
    }
}
