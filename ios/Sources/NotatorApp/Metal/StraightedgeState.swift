import CoreGraphics
import Foundation

/// Active edge lock when an Apple Pencil stroke snaps along the Metal straightedge.
public enum RulerSnapEdge: Equatable, Sendable {
    case none
    case top
    case bottom
}

/// Pure Swift 6 value-type geometry and state for Notator's 120Hz translucent Metal straightedge.
/// All hit-testing and edge-projection helpers are allocation-free for the 240Hz touch path.
public struct StraightedgeState: Equatable, Sendable {
    public var isVisible: Bool = false
    /// Center of the ruler in screen/view points.
    public var center: CGPoint = .zero
    /// Angle in radians (`0` = horizontal).
    public var angle: CGFloat = 0
    /// Visual length along the ruler axis in screen points.
    public var length: CGFloat = 680
    /// Visual thickness perpendicular to the ruler axis in screen points.
    public var thickness: CGFloat = 64
    /// Whether the current angle is magnetically snapped to a 45° detent.
    public var isSnappedToDetent: Bool = false

    public init(
        isVisible: Bool = false,
        center: CGPoint = .zero,
        angle: CGFloat = 0,
        length: CGFloat = 680,
        thickness: CGFloat = 64,
        isSnappedToDetent: Bool = false
    ) {
        self.isVisible = isVisible
        self.center = center
        self.angle = angle
        self.length = length
        self.thickness = thickness
        self.isSnappedToDetent = isSnappedToDetent
    }

    /// Unit vector pointing along the ruler's primary axis.
    public var unitAxis: CGVector {
        CGVector(dx: cos(angle), dy: sin(angle))
    }

    /// Unit vector perpendicular to the ruler axis (pointing toward the bottom edge in view coordinates).
    public var unitNormal: CGVector {
        CGVector(dx: -sin(angle), dy: cos(angle))
    }

    /// Normalized angle in `0...90` degrees relative to horizontal for the quiet ruler readout.
    public var displayAngleDegrees: Int {
        var degrees = (angle * 180.0 / .pi).truncatingRemainder(dividingBy: 180.0)
        if degrees < 0 { degrees += 180.0 }
        if degrees > 90.0 { degrees = 180.0 - degrees }
        return Int(degrees.rounded())
    }

    /// Transforms a point in view coordinates into ruler-local `(u, v)` coordinates.
    @inline(__always)
    public func localCoordinates(for viewPoint: CGPoint) -> (u: CGFloat, v: CGFloat) {
        let dx = viewPoint.x - center.x
        let dy = viewPoint.y - center.y
        let c = cos(angle)
        let s = sin(angle)
        return (
            u: dx * c + dy * s,
            v: -dx * s + dy * c
        )
    }

    /// Returns `true` when the ruler is visible and `viewPoint` falls within its padded bounds.
    public func contains(viewPoint: CGPoint, padding: CGFloat = 10) -> Bool {
        guard isVisible else { return false }
        let local = localCoordinates(for: viewPoint)
        return abs(local.u) <= length * 0.5 + padding
            && abs(local.v) <= thickness * 0.5 + padding
    }

    /// Applies magnetic detents within `±3.5°` of every `45°` multiple (`0°, 45°, 90°, 135°, ...`).
    /// Returns `true` on the transition into a detent so callers can trigger a soft haptic tick.
    public mutating func applyMagneticAngleSnap(rawAngle: CGFloat) -> Bool {
        let previousAngle = angle
        let wasSnapped = isSnappedToDetent
        let detentStep = CGFloat.pi / 4.0
        let snapThreshold: CGFloat = 3.5 * .pi / 180.0
        let nearestDetent = (rawAngle / detentStep).rounded() * detentStep

        if abs(rawAngle - nearestDetent) <= snapThreshold {
            angle = nearestDetent
            isSnappedToDetent = true
            let movedToDifferentDetent = wasSnapped
                && abs((nearestDetent - previousAngle).remainder(dividingBy: .pi)) > 1e-3
            return !wasSnapped || movedToDifferentDetent
        } else {
            angle = rawAngle
            isSnappedToDetent = false
            return false
        }
    }

    /// Detects whether `viewPoint` lies along the ruler span and within `threshold` points of its top or bottom edge.
    public func detectSnapEdge(viewPoint: CGPoint, threshold: CGFloat = 20) -> RulerSnapEdge {
        guard isVisible else { return .none }
        let local = localCoordinates(for: viewPoint)
        guard abs(local.u) <= length * 0.5 + 16 else { return .none }

        let halfThickness = thickness * 0.5
        let distTop = abs(local.v + halfThickness)
        let distBottom = abs(local.v - halfThickness)

        if distTop <= threshold && distTop <= distBottom {
            return .top
        }
        if distBottom <= threshold {
            return .bottom
        }
        return .none
    }

    /// Projects `viewPoint` onto the locked ruler edge with an outward offset, allowing free extension along the line.
    @inline(__always)
    public func project(
        viewPoint: CGPoint,
        onto edge: RulerSnapEdge,
        offsetOutward: CGFloat = 1.5
    ) -> CGPoint {
        let targetV: CGFloat
        switch edge {
        case .none:
            return viewPoint
        case .top:
            targetV = -(thickness * 0.5 + offsetOutward)
        case .bottom:
            targetV = thickness * 0.5 + offsetOutward
        }

        let dx = viewPoint.x - center.x
        let dy = viewPoint.y - center.y
        let c = cos(angle)
        let s = sin(angle)
        let u = dx * c + dy * s

        return CGPoint(
            x: center.x + u * c - targetV * s,
            y: center.y + u * s + targetV * c
        )
    }
}
