import CNotatorCore
import CoreGraphics
import UIKit

/// Shared zero-alloc UIKit `UITouch -> NotatorInputSample` conversion and Apple Pencil pressure
/// calibration callable from both the main canvas (`MetalInkCanvasUIView`) and magnified writing
/// strip (`WritingStripCanvasUIView`).
public enum NotatorTouchInput {
    /// Nominal midpoint force expected by `notator-core` brush physics (matches finger touches
    /// without force hardware and Apple Pencil's calibrated average touch `1.0`).
    public static let nominalForce: Float = 0.5

    /// Normalizes a UIKit `UITouch` force value into `notator-core`'s `[0.0, 2.0]` force domain
    /// centered at `0.5` for an average writing touch.
    ///
    /// On hardware Apple Pencil (`maximumPossibleForce ≈ 4.167`) and Force Touch displays
    /// (`maximumPossibleForce > 1.05`), UIKit defines `force == 1.0` as an average touch, so
    /// dividing by `maximumPossibleForce` compresses typical writing to `~0.24`. Scaling by `0.5`
    /// aligns average touch `1.0 -> 0.5`, firm `2.0 -> 1.0`, and heavy `3.0 -> 1.5` while keeping
    /// lift-off drops near `0.0` intact for anti-hook detection.
    @inline(__always)
    public static func normalizeForce(
        force: CGFloat,
        maximumPossibleForce: CGFloat
    ) -> Float {
        guard maximumPossibleForce > 0.001, maximumPossibleForce.isFinite else {
            return nominalForce
        }
        guard force.isFinite else {
            return nominalForce
        }
        let calibrated: CGFloat = if maximumPossibleForce > 1.05 {
            force * 0.5
        } else {
            force / maximumPossibleForce
        }
        return Float(min(max(calibrated, 0.0), 2.0))
    }

    /// Converts a `UITouch` and page-space coordinate into a `NotatorInputSample` without heap
    /// allocations, preserving calibrated force, altitude, azimuth, barrel roll, and
    /// `estimationUpdateIndex`.
    @MainActor
    @inline(__always)
    public static func makeSample(
        from touch: UITouch,
        in view: UIView,
        pagePoint: CGPoint,
        isPredicted: Bool
    ) -> NotatorInputSample {
        let normalizedForce = normalizeForce(
            force: touch.force,
            maximumPossibleForce: touch.maximumPossibleForce
        )
        let azimuthVec = touch.azimuthUnitVector(in: view)
        let roll: Float
        if #available(iOS 17.5, *) {
            roll = Float(touch.rollAngle)
        } else {
            roll = 0
        }
        let estId: UInt64 = touch.estimationUpdateIndex?.uint64Value ?? 0

        return NotatorInputSample(
            x: Float(pagePoint.x),
            y: Float(pagePoint.y),
            timestamp: touch.timestamp,
            force: normalizedForce,
            altitude: Float(touch.altitudeAngle),
            azimuth_x: Float(azimuthVec.dx),
            azimuth_y: Float(azimuthVec.dy),
            roll_angle: roll,
            estimation_id: estId,
            is_predicted: isPredicted ? 1 : 0,
            _pad: (0, 0, 0, 0, 0, 0, 0)
        )
    }
}
