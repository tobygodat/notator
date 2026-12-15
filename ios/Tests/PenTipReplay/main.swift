import CNotatorCore
import Foundation
#if canImport(simd)
import simd
#else
func simd_dot(_ a: Point, _ b: Point) -> Float { (a * b).sum() }
func simd_length(_ a: Point) -> Float { simd_dot(a, a).squareRoot() }
func simd_distance(_ a: Point, _ b: Point) -> Float { simd_length(a - b) }
func simd_normalize(_ a: Point) -> Point { a / simd_length(a) }
#endif

typealias Point = SIMD2<Float>
typealias Contact = PenTipMotion.Contact

func verifySafety() {
    let window = PenPreviewWindow(preparedAt: 1)
    var arrivals = PenPreviewArrivals()
    for t in [0.99, 1.0, 1.0039, 1 + 0.004, 1.005643, 1.009292, window.expires, 1.03, .nan] {
        arrivals.observe(t, window: window, released: window.accepts(t))
    }
    arrivals.observe(1.006, window: window, released: false)
    precondition(arrivals.before4Ms == 2 && arrivals.from4To12Ms == 4)
    precondition(arrivals.releasedFrom4To12Ms == 3 && arrivals.expired == 2)
    precondition(!window.accepts(0.99) && !window.accepts(window.expires))

    var path = TipPath(capacity: 4)
    path.add(stroke: 1, time: 1, point: .zero)
    path.add(stroke: 1, time: 1.008, point: [4, 0])
    path.add(stroke: 1, time: 1.008, point: [9, 0])
    path.add(stroke: 2, time: 1.010, point: [7, 0])
    path.add(stroke: 2, time: 1.030, point: [8, 0])
    path.add(stroke: 2, time: 1.032, point: [9, 0])
    precondition(path.position(stroke: 1, at: 1.004) == [2, 0])
    precondition(path.position(stroke: 1, at: 1.008) == [4, 0])
    precondition(path.position(stroke: 1, at: 1.009) == nil)
    precondition(path.position(stroke: 2, at: 1.009) == nil)
    precondition(path.position(stroke: 2, at: 1.020) == nil)
    precondition(path.position(stroke: 2, at: 1.032) == nil)

    var stats = PenPreviewDispatch()
    stats.miss(.busySlot)
    stats.miss(.noDrawableOrCommand)
    stats.miss(.hidden)
    stats.miss(.outsideLayer)
    precondition(stats.busySlots == 1 && stats.missingDrawableOrCommand == 1)
    precondition(stats.hidden == 1 && stats.outsideLayer == 1 && stats.presented == 0)
    for value in [1.008, 1 + 0.00833, 1.016, 0, -2, .nan] {
        stats.record(
            leadPoints: 3.5, latest: 1, presented: value
        )
    }
    stats.record(
        leadPoints: 0, latest: 2, presented: 2.001
    )
    precondition(stats.presented == 4 && stats.under8_33Ms == 2 && stats.under16_67Ms == 4)
    stats.record(leadPoints: 0, latest: 1, presented: 1 + 0.01667)
    precondition(stats.presented == 5 && stats.under16_67Ms == 4)
    precondition(stats.extended == 6 && stats.maxLeadPoints == 3.5)

    var motion = PenTipMotion()
    func lead(_ p: Point, force: Float = 0.5, time: Double = 1.008,
              age: Double = 0.007, zoom: Float = 1) -> Point {
        motion.extensionVector(to: Contact(point: p, time: time, force: force), arrival: time + age, zoom: zoom)
    }
    motion.observe(Contact(point: .zero, time: 1, force: 0.5))
    precondition(lead([4, 0]) == .zero)
    motion.observe(Contact(point: [2, 0], time: 1.004, force: 0.5))
    precondition(lead([4, 0]) == [4.5, 0])
    precondition(lead([4, 0], zoom: 4) == [1.125, 0])
    for p: Point in [[2, 0], [0, 0], [2, 2], [2.5, 0], [18, 0], [.nan, 0]] {
        precondition(lead(p) == .zero)
    }
    precondition(lead([4, 0], force: 0.15) == .zero)
    precondition(lead([4, 0], time: 1.004) == .zero)
    precondition(lead([4, 0], time: 1.05) == .zero)
    precondition(lead([4, 0], age: -0.001) == .zero)
    precondition(lead([4, 0], age: 0.030) == .zero)
    precondition(lead([4, 0], zoom: 0) == .zero)

    motion.observe(Contact(point: .zero, time: 1.008, force: 0.5))
    motion.observe(Contact(point: [-2, 0], time: 1.012, force: 0.5))
    let recovering = lead([-4, 0], time: 1.016)
    precondition(recovering.x < 0 && recovering.x > -1.5)
    motion = PenTipMotion()
    precondition(lead([4, 0]) == .zero)

    // Repeated, evenly spaced changes in direction should brake *before*
    // the next turn, even at constant speed.
    for (tick, x) in [0, 2, 4, 6, 8, 10, 8, 6, 4, 2, 0, 2, 4, 6].enumerated() {
        motion.observe(Contact(point: [Float(x), 0], time: 1 + Double(tick) / 240, force: 0.5))
    }
    precondition(lead([8, 0], time: 1 + 14.0 / 240) == .zero)
    motion = PenTipMotion()
    func arc(_ tick: Float) -> Point { [cos(tick * 0.08) * 12, sin(tick * 0.08) * 12] }
    for tick in 0...2 {
        motion.observe(Contact(point: arc(Float(tick)), time: 1 + Double(tick) / 240, force: 0.5))
    }
    let curved = lead(arc(3), time: 1 + 3.0 / 240)
    let linear = simd_normalize(arc(3) - arc(2)) * simd_length(curved)
    precondition(simd_distance(arc(3) + curved, arc(7)) < simd_distance(arc(3) + linear, arc(7)))

    var style = NotatorInkVertex()
    style.a = 0.9
    style.edge_dist = 1.25
    style.r = 0.37
    for delta: Point in [.zero, [6, 0]] {
        var vertices = Array(repeating: NotatorInkVertex(), count: PenTipMotion.vertexCount)
        vertices.withUnsafeMutableBufferPointer {
            PenTipMotion.writeRibbon(from: [2, 0], to: [4, 0], lead: delta, style: style, output: $0.baseAddress!)
        }
        precondition(vertices[2].x == 4 && vertices[5].x == 4 && vertices[5].y == 2)
        precondition(vertices[0..<6].allSatisfy { $0.a == style.a && $0.edge_dist == style.edge_dist && $0.r == style.r })
        if delta == .zero {
            precondition(vertices[6...].allSatisfy { $0.a == 0 })
        } else {
            precondition(vertices[6].x == 4 && vertices[8].x == 10 && vertices[11].a < style.a)
        }
    }
    print("PASS scheduling, strict threshold, motion gates, zoom cap, measured and speculative vertices")
}

struct Errors {
    var real = [Float]()
    var predicted = [Float]()
    var extensions = 0
    var worse = 0
    mutating func add(_ movement: Point, _ lead: Point) {
        let a = simd_length(movement), b = simd_length(movement - lead)
        real.append(a)
        predicted.append(b)
        if lead != .zero { extensions += 1 }
        if b > a + 0.01 { worse += 1 }
    }
    func printResult(_ name: String) {
        func describe(_ values: [Float]) -> String {
            let sorted = values.sorted()
            func percentile(_ q: Double) -> Float { sorted[Int(ceil(Double(sorted.count) * q)) - 1] }
            return String(format: "%.3f/%.3f/%.3f", percentile(0.5), percentile(0.95), sorted.last!)
        }
        print("\(name) n=\(real.count) extended=\(extensions) worse=\(worse) real=\(describe(real)) lead=\(describe(predicted))")
    }
}

// Predict from current/past samples only, then interpolate held-out ground
// truth at the chosen display horizon. Clamp the target at lift.
func measure(_ replay: HandwritingReplay, horizon: Double, zoom: Float) {
    var all = Errors(), turns = Errors(), stops = Errors()
    func point(_ s: NotatorInputSample) -> Point { [s.x, s.y] }
    for stroke in replay.strokes {
        let samples = stroke.samples
        var motion = PenTipMotion()
        for (i, s) in samples.enumerated() {
            let tip = Contact(point: point(s), time: s.timestamp, force: s.force)
            guard i > 0, i.isMultiple(of: 2) else { continue }
            // Both contacts enter history after the early tip is released.
            defer {
                let prior = samples[i - 1]
                motion.observe(Contact(point: point(prior), time: prior.timestamp, force: prior.force))
                motion.observe(tip)
            }
            guard i >= 4, i < samples.count - 1 else { continue }
            let lead = motion.extensionVector(to: tip, arrival: s.timestamp + 0.007184, zoom: zoom) * zoom
            precondition(simd_length(lead) <= 4.5001 && s.is_predicted == 0)
            let j = min(Double(samples.count - 1), Double(i) + horizon * 240)
            let lo = point(samples[Int(j)]), hi = point(samples[Int(ceil(j))])
            let movement = (lo + (hi - lo) * Float(j - floor(j)) - tip.point) * zoom
            all.add(movement, lead)
            if j == Double(samples.count - 1) {
                stops.add(movement, lead)
            } else {
                let incoming = tip.point - point(samples[i - 1])
                if simd_dot(incoming, movement) < 0.8 * simd_length(incoming) * simd_length(movement) {
                    turns.add(movement, lead)
                }
            }
        }
    }
    print("Synthetic horizon \(horizon * 1000) ms, zoom \(zoom), screen pt p50/p95/max")
    all.printResult("all")
    turns.printResult("turns")
    stops.printResult("lifts")
    if horizon == 0.016385 && zoom == 1 {
        precondition(all.real.count > 1000 && all.extensions > 0)
        precondition(all.predicted.reduce(0, +) < all.real.reduce(0, +))
        precondition(turns.predicted.max()! - turns.real.max()! < 2)
        precondition(stops.worse == 0)
    }
}

verifySafety()
let replay = HandwritingReplay()
print("seed \(replay.seed), \(replay.strokes.count) strokes, \(replay.strokes.reduce(0) { $0 + $1.samples.count }) samples")
for horizon in [0.00833, 0.016385, 0.02514] {
    measure(replay, horizon: horizon, zoom: 1)
}
measure(replay, horizon: 0.016385, zoom: 3)
let second = HandwritingReplay(seed: 937_571)
print("second seed \(second.seed), \(second.strokes.count) strokes, \(second.strokes.reduce(0) { $0 + $1.samples.count }) samples")
measure(second, horizon: 0.016385, zoom: 1)

// Include every completed move, even without enough history to extend.
// The first sample represents touchesBegan, which seeds no preview geometry.
func checkHoldout() {
    var all = Errors(), reversals = Errors()
    var largeMisses = 0
    for seed: UInt64 in [973007, 3228355, 12989845, 851395, 517109, 812631] {
        for stroke in HandwritingReplay(seed: seed).strokes {
            let samples = stroke.samples
            func point(_ i: Int) -> Point { [samples[i].x, samples[i].y] }
            var motion = PenTipMotion()
            for i in 1..<samples.count {
                let sample = samples[i]
                let tip = Contact(point: point(i), time: sample.timestamp, force: sample.force)
                guard i.isMultiple(of: 2) else { continue }
                defer {
                    let prior = samples[i - 1]
                    motion.observe(Contact(point: point(i - 1), time: prior.timestamp, force: prior.force))
                    motion.observe(tip)
                }
                let lead = motion.extensionVector(to: tip, arrival: tip.time + 0.007184, zoom: 1)
                let movement = point(min(i + 4, samples.count - 1)) - point(i)
                all.add(movement, lead)
                if simd_length(movement - lead) > simd_length(movement) + 1 { largeMisses += 1 }
                if i + 4 < samples.count, simd_dot(point(i) - point(i - 2), movement) < 0 {
                    reversals.add(movement, lead)
                }
            }
        }
    }
    print("Six holdout seeds at 4/240 s, worse by over 1 pt: \(largeMisses)")
    all.printResult("all")
    reversals.printResult("reversals")
    precondition(all.real.count > 10_000 && largeMisses * 50 < all.real.count)
    precondition(all.predicted.sorted()[all.predicted.count / 2] < all.real.sorted()[all.real.count / 2] * 0.5)
}

checkHoldout()
