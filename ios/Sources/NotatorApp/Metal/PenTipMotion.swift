#if NOTATOR_PEN_PREVIEW
import CNotatorCore
#if canImport(simd)
import simd
#else
import Glibc
#endif

enum PenPreviewMiss { case busySlot, noDrawableOrCommand, outsideLayer, hidden }

// UIKit can schedule preparation more than 5 ms before Pencil dispatch.
// Empty work is normally released by afterEventDispatch. The timeout is
// insurance against interruption, never a delay added to a real contact.
struct PenPreviewWindow {
    let preparedAt: Double
    var expires: Double { preparedAt + 0.012 }

    func accepts(_ time: Double) -> Bool {
        time >= preparedAt && time < expires
    }
}

public struct PenPreviewArrivals: Codable, Sendable {
    public private(set) var before4Ms = 0
    public private(set) var from4To12Ms = 0
    public private(set) var expired = 0
    public private(set) var releasedFrom4To12Ms = 0

    mutating func observe(_ time: Double, window: PenPreviewWindow, released: Bool) {
        guard time.isFinite, time >= window.preparedAt else { return }
        if !window.accepts(time) {
            expired += 1
        } else if time < window.preparedAt + 0.004 {
            before4Ms += 1
        } else {
            from4To12Ms += 1
            if released { releasedFrom4To12Ms += 1 }
        }
    }
}

/// Resource misses count prepare attempts. Layer misses count confirmations.
/// Neither changes the physical frame denominator.
public struct PenPreviewDispatch: Codable, Sendable {
    public private(set) var busySlots = 0
    public private(set) var missingDrawableOrCommand = 0
    public private(set) var outsideLayer = 0
    public private(set) var hidden = 0
    public private(set) var presented = 0
    public private(set) var under16_67Ms = 0
    public private(set) var under8_33Ms = 0
    public private(set) var extended = 0
    public private(set) var maxLeadPoints: Float = 0

    mutating func miss(_ reason: PenPreviewMiss) {
        switch reason {
        case .busySlot: busySlots += 1
        case .noDrawableOrCommand: missingDrawableOrCommand += 1
        case .outsideLayer: outsideLayer += 1
        case .hidden: hidden += 1
        }
    }

    mutating func record(leadPoints: Float, latest: Double, presented: Double) {
        if leadPoints > 0 {
            extended += 1
            maxLeadPoints = max(maxLeadPoints, leadPoints)
        }
        guard presented.isFinite, presented >= latest, latest > 0 else { return }
        self.presented += 1
        if presented < latest + 0.01667 { under16_67Ms += 1 }
        if presented < latest + 0.00833 { under8_33Ms += 1 }
    }
}

/// All positions are in page points. Only the last six vertices can extend
/// past the real tip. They never enter the active mesh or the touch recorder.
struct PenTipMotion {
    struct Contact {
        var point: SIMD2<Float>
        var time: Double
        var force: Float
    }

    private var older: Contact?
    private var prior: Contact?
    private var last: Contact?
    private var lastReversal: Double?
    private var lastTurn: SIMD2<Float>?
    private var previousSpan: Float?

    mutating func observe(_ contact: Contact) {
        guard contact.time.isFinite, contact.time > 0, contact.point.x.isFinite, contact.point.y.isFinite,
              contact.force.isFinite else {
            self = Self()
            return
        }
        if let last, contact.time <= last.time { return }
        if let prior, let last {
            let u = last.point - prior.point, v = contact.point - last.point
            if simd_dot(u, v) < 0.45 * simd_length(u) * simd_length(v) {
                if let lastTurn, let lastReversal, contact.time - lastReversal < 0.25 {
                    let span = simd_distance(lastTurn, last.point)
                    previousSpan = span
                } else {
                    previousSpan = nil
                }
                lastTurn = last.point
                lastReversal = contact.time
            }
        }
        older = prior
        prior = last
        last = contact
    }

    func extensionVector(to tip: Contact, arrival: Double, zoom: Float) -> SIMD2<Float> {
        guard let a = prior, let b = last, zoom.isFinite, zoom > 0,
              tip.force.isFinite, tip.force > 0.06, tip.force >= b.force * 0.65,
              (0...0.013).contains(arrival - tip.time) else { return .zero }
        let dt = Float(tip.time - b.time)
        let previousDT = Float(b.time - a.time)
        guard (0.001...0.011).contains(dt), (0.001...0.011).contains(previousDT) else { return .zero }
        let v = (tip.point - b.point) / dt
        let u = (b.point - a.point) / previousDT
        let speed = simd_length(v), priorSpeed = simd_length(u)
        guard speed.isFinite, priorSpeed.isFinite, speed * zoom >= 85,
              speed > priorSpeed * 0.72, speed < priorSpeed * 1.55 else { return .zero }
        let cosine = simd_dot(u, v) / (speed * priorSpeed)
        guard cosine > 0.94 else { return .zero }
        // Only rotate the forecast if two successive turns agree. An isolated
        // bend is more likely to be a corner than a continuing arc.
        var rate: Float = 0
        if let older, (0.001...0.011).contains(a.time - older.time) {
            let z = a.point - older.point
            let current = atan2(v.y * u.x - v.x * u.y, simd_dot(u, v))
            let previous = atan2(u.y * z.x - u.x * z.y, simd_dot(z, u))
            if current * previous > 0, abs(current - previous) < 0.1 {
                rate = 0.72 * (0.6 * current / dt + 0.4 * previous / previousDT)
            }
        }
        guard cosine > 0.975 || rate != 0 else { return .zero }
        let alignment: Float = rate == 0 ? min(1, (cosine - 0.975) / 0.023) : 1
        let braking = min(1, (speed / priorSpeed - 0.72) / 0.23)
        // The measured delivery age affects only the speculative distance.
        let horizon = min(0.016, Float(arrival - tip.time) + 1 / 120)
        // Repeated sharp reversals (e.g. hatching) can follow a perfectly
        // straight run. Temporarily lower confidence after seeing one.
        let recovery = lastReversal.map { min(1, max(0, Float(tip.time - $0) / 0.16)) } ?? 1
        var cap = 0.75 + 3.75 * recovery * recovery
        // For repeated hatching, taper as the nib approaches the distance
        // covered on the last pass, even if velocity is still high.
        if let previousSpan, let lastTurn, let lastReversal, tip.time - lastReversal < 0.24 {
            let travelled = simd_distance(tip.point, lastTurn)
            let untilTurn = abs(travelled - previousSpan) / speed
            cap *= min(1, max(0, (untilTurn - 0.016) / 0.008))
        }
        let distance = min(cap / zoom, speed * horizon, speed * dt * 3.4) * alignment * braking
        let tangent = v * (distance / speed)
        guard rate != 0 else { return tangent }
        let halfAngle = min(0.24, max(-0.24, rate * distance / speed * 0.5))
        return tangent * cos(halfAngle) + SIMD2(-tangent.y, tangent.x) * sin(halfAngle)
    }

    static let vertexCount = 12

    /// The entire shared buffer is cleared before the command is enqueued.
    /// When there is no extension, the second quad stays degenerate.
    static func writeRibbon(
        from start: SIMD2<Float>, to tip: SIMD2<Float>, lead: SIMD2<Float>,
        style: NotatorInkVertex, output: UnsafeMutablePointer<NotatorInkVertex>
    ) {
        let delta = tip - start
        let side = SIMD2(-delta.y, delta.x) * ((style.edge_dist + 0.75) / simd_length(delta))
        func vertex(_ position: SIMD2<Float>, _ across: Float, opacity: Float = 1) -> NotatorInkVertex {
            var vertex = style
            vertex.x = position.x
            vertex.y = position.y
            vertex.u = 0
            vertex.v = across
            vertex.a *= opacity
            return vertex
        }
        output[0] = vertex(start - side, -1)
        output[1] = vertex(start + side, 1)
        output[2] = vertex(tip - side, -1)
        output[3] = output[2]
        output[4] = output[1]
        output[5] = vertex(tip + side, 1)
        guard lead != .zero else { return }
        output[6] = output[2]
        output[7] = output[5]
        output[8] = vertex(tip + lead - side, -1, opacity: 0.55)
        output[9] = output[8]
        output[10] = output[7]
        output[11] = vertex(tip + lead + side, 1, opacity: 0.55)
    }
}

/// Temporary page-space observations. Only aggregate distances leave the recorder.
struct TipPath {
    struct Sample {
        var stroke: UInt64 = 0
        var time: Double = 0
        var point: SIMD2<Float> = .zero
    }
    private var samples: [Sample]
    private(set) var count = 0

    init(capacity: Int) {
        samples = Array(repeating: Sample(), count: capacity)
    }

    mutating func add(stroke: UInt64, time: Double, point: SIMD2<Float>) {
        guard count < samples.count, stroke != 0, time > 0, time.isFinite,
              point.x.isFinite, point.y.isFinite,
              count == 0 || time > samples[count - 1].time else { return }
        samples[count] = Sample(stroke: stroke, time: time, point: point)
        count += 1
    }

    // Bracket the drawable's actual presentation with real contacts from the same
    // stroke. No extrapolation past lift, across a dropout, or into the next stroke.
    func position(stroke: UInt64, at time: Double) -> SIMD2<Float>? {
        guard time.isFinite, time > 0 else { return nil }
        var low = 0
        var high = count
        while low < high {
            let mid = low + (high - low) / 2
            if samples[mid].time < time { low = mid + 1 } else { high = mid }
        }
        guard low < count, samples[low].stroke == stroke else { return nil }
        let b = samples[low]
        if b.time == time { return b.point }
        guard low > 0, samples[low - 1].stroke == stroke else { return nil }
        let a = samples[low - 1]
        guard b.time - a.time <= 0.010 else { return nil }
        let fraction = Float((time - a.time) / (b.time - a.time))
        return a.point + (b.point - a.point) * fraction
    }
}
#endif
