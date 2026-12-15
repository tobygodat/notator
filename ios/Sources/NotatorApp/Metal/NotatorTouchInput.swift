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

/// Keeps predicted ink ephemeral. Both canvases use the last real samples,
/// including coalesced ones, so changing display rate cannot change the reach.
struct PencilPrediction {
    private var previous: NotatorInputSample?
    private var latest: NotatorInputSample?
    private var canBridge = true

    mutating func begin(_ sample: NotatorInputSample) {
        previous = nil
        latest = sample
        canBridge = true
    }

    mutating func record(_ sample: NotatorInputSample) {
        previous = latest
        latest = sample
    }

    /// One missing UIKit prediction may be bridged on a steady, brisk run.
    /// Never extend a dot, a decelerating stroke, a reversal, or an old packet.
    mutating func bridgeGap(
        after samples: [NotatorInputSample], zoom: CGFloat, hasPrediction: Bool
    ) -> NotatorInputSample? {
        var first = previous
        for sample in samples {
            first = previous
            record(sample)
        }
        defer { canBridge = hasPrediction }
        guard !hasPrediction, canBridge, !samples.isEmpty,
              let a = first, let b = previous, var c = latest else { return nil }
        let dt = Float(c.timestamp - b.timestamp)
        let prior = Float(b.timestamp - a.timestamp)
        guard (0.001...0.012).contains(dt), (0.001...0.012).contains(prior) else { return nil }
        let scale = Float(zoom)
        let dx = c.x - b.x, dy = c.y - b.y
        let px = b.x - a.x, py = b.y - a.y
        let step = hypot(dx, dy), last = hypot(px, py)
        guard step * scale > 1.0, last * scale > 0.6,
              step * prior >= last * dt * 0.72,
              dx * px + dy * py > 0.92 * step * last else { return nil }
        let reach = min(0.48, 2.2 / (scale * step))
        c.x += dx * reach
        c.y += dy * reach
        c.timestamp += Double(dt * reach)
        c.estimation_id = 0
        c.is_predicted = 1
        return c
    }
}

enum PalmRejection {
    static func allowsGesture(
        radius: CGFloat, pencilDown: Bool, pinching: Bool, protectWriting: Bool,
        hovering: Bool, sinceLift: TimeInterval
    ) -> Bool {
        guard !pencilDown, radius <= 58 else { return false }
        if pinching { return true }
        let recent = hovering || sinceLift < 0.16
        return radius <= (protectWriting && recent ? 26 : 38)
    }

    static func restoresPan(panning: Bool, pinching: Bool, elapsed: TimeInterval, distance: CGFloat) -> Bool {
        panning && !pinching && elapsed < 0.18 && distance < 44
    }
}

@MainActor
final class HoldToSnapTimer {
    private let timer = DispatchSource.makeTimerSource(queue: .main)
    private var deadline: DispatchTime?
    var onHold: (() -> Void)?

    init() {
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.checkDeadline() }
        }
        timer.activate()
    }

    // Moves only advance the deadline. Keep one wakeup pending for the entire stroke.
    func restart() {
        let next = DispatchTime.now() + .milliseconds(350)
        if deadline == nil { timer.schedule(deadline: next) }
        deadline = next
    }

    func cancel() {
        guard deadline != nil else { return }
        deadline = nil
        timer.schedule(deadline: .distantFuture)
    }

    private func checkDeadline() {
        guard let deadline else { return }
        guard DispatchTime.now() >= deadline else {
            timer.schedule(deadline: deadline)
            return
        }
        self.deadline = nil
        onHold?()
    }
}
