import CNotatorCore
import Foundation

/// Synthetic contacts in page points, sampled on a 240 Hz clock before playback.
/// Handedness changes reach, slant and barrel direction without mirroring the text.
struct HandwritingReplay {
    struct Stroke {
        let leftHand: Bool
        let start: Int
        let samples: [NotatorInputSample]
        var end: Int { start + samples.count - 1 }
    }

    struct Contact {
        let tick: Int
        let radius: CGFloat
        let hovering: Bool
        var panDistance: CGFloat? = nil
        var pinch = false
        let expected: Outcome
        enum Outcome { case reject, restore, allow }
    }

    let strokes: [Stroke]
    let contacts: [Contact]
    let seed: UInt64
    var duration: Int { (strokes.last?.end ?? 0) + 120 }

    init(seed: UInt64 = 618_619) {
        self.seed = seed
        var rng = SplitMix64(seed: seed)
        var plan: [Stroke] = []
        var palms: [Contact] = []
        var clock = 55
        var id: UInt64 = 1
        typealias Point = SIMD2<Float>
        // A connected "hello", a small equation, and side-of-lead hatching.
        let hello: [Point] = [
            .init(0, 0), .init(12, -15), .init(24, -38), .init(20, -48), .init(12, -36), .init(9, -2),
            .init(18, -20), .init(26, -17), .init(27, -2), .init(34, -1), .init(49, -15), .init(46, -22),
            .init(36, -16), .init(37, -4), .init(47, 0), .init(61, -12), .init(77, -40), .init(73, -49),
            .init(64, -32), .init(64, -6), .init(72, 0), .init(86, -14), .init(99, -42), .init(95, -48),
            .init(86, -32), .init(87, -6), .init(96, 0), .init(114, -19), .init(107, -21), .init(101, -13),
            .init(104, -2), .init(115, -2), .init(119, -14), .init(114, -20), .init(123, -11), .init(136, -15),
        ]
        let equation: [[Point]] = [
            [.init(0, -22), .init(6, -20), .init(17, 0), .init(22, -2)],
            [.init(22, -23), .init(12, -13), .init(0, 0)],
            [.init(24, -32), .init(30, -37), .init(35, -33), .init(25, -21), .init(37, -22)],
            [.init(50, -11), .init(76, -12)], [.init(63, -24), .init(63, 1)],
            [.init(90, -16), .init(99, -22), .init(103, -19), .init(101, 0)],
            [.init(124, -17), .init(150, -18)], [.init(124, -7), .init(150, -8)],
            [
                .init(166, -21), .init(169, -3), .init(181, -16), .init(182, -21), .init(174, 9), .init(164, 16),
                .init(166, 9), .init(191, -5),
            ],
        ]
        for left in [false, true] {
            let side: Float = left ? -1 : 1
            let baseline: Float = left ? 488 : 215
            let phase = rng.nextFloat(in: 0...6.28)
            let size: Float = left ? 0.86 : 1.04
            func write(_ knots: [Point], _ origin: Point, speed: Float, shading: Bool = false) {
                // Densify the path, then build a travel-time table. Short, tight
                // turns take longer than a straight run of the same length.
                var path = [knots[0]]
                var times: [Float] = [0]
                for i in 1..<knots.count {
                    let a = knots[max(0, i - 2)]
                    let b = knots[i - 1]
                    let c = knots[i]
                    let d = knots[min(i + 1, knots.count - 1)]
                    let m = (c - a) * 0.38
                    let n = (d - b) * 0.38
                    let bend = min(
                        1,
                        abs(
                            atan2(
                                (c.x - b.x) * (d.y - a.y) - (c.y - b.y) * (d.x - a.x),
                                (c.x - b.x) * (d.x - a.x) + (c.y - b.y) * (d.y - a.y))))
                    let pace = speed * rng.nextFloat(in: 0.87...1.13) / (1 + bend * 0.8)
                    for k in 1...12 {
                        let u = Float(k) / 12
                        let v = 1 - u
                        let p = b + (c - b) * (u * u * (3 - 2 * u)) + (m * v - n * u) * (u * v)
                        let delta = p - path.last!
                        times.append(times.last! + max(0.00001, hypot(delta.x, delta.y) * size / pace))
                        path.append(p)
                    }
                }
                let length = times.last!
                let count = max(7, Int((length * 240).rounded()) + 1)
                var samples: [NotatorInputSample] = []
                var j = 1
                var drift = Point.zero
                var load: Float = 0.08
                for i in 0..<count {
                    let u = Float(i) / Float(count - 1)
                    let time = length * (u - 0.65 * sin(2 * .pi * u) / (2 * .pi))
                    while j < times.count - 1 && times[j] < time { j += 1 }
                    let fraction = (time - times[j - 1]) / (times[j] - times[j - 1])
                    let delta = path[j] - path[j - 1]
                    let p = (path[j - 1] + delta * fraction) * size
                    let t = Float(clock + i) / 240
                    let wrist = sin(p.x / 84 + phase)
                    drift = drift * 0.965 + Point(rng.nextFloat(in: -0.045...0.045), rng.nextFloat(in: -0.045...0.045))
                    let tremor = Point(0.16 * sin(t * 56 + phase) + 0.06 * cos(t * 78), 0.19 * cos(t * 60 + phase))
                    var tip = origin + p + drift + tremor
                    tip.x -= side * p.y * 0.14
                    tip.y += 1.35 * wrist + side * p.x * 0.016
                    let down = delta.y / max(0.001, hypot(delta.x, delta.y))
                    let envelope = min(1, min(Float(i) / 8, Float(count - 1 - i) / 6))
                    let target = shading ? 0.16 + 0.79 * u : 0.52 + 0.20 * down + 0.10 * sin(t * 12)
                    load += (target - load) * 0.26
                    let pressure = 0.035 + envelope * (load + rng.nextFloat(in: -0.012...0.012))
                    let altitude = (shading ? 0.76 - 0.42 * u : 1.03 + 0.10 * wrist) + 0.04 * sin(t * 6)
                    let angle = (left ? Float.pi - 0.84 : 0.84) + side * (0.21 * wrist + 0.04 * sin(t * 7))
                    samples.append(
                        NotatorInputSample(
                            x: tip.x, y: tip.y, timestamp: Double(clock + i) / 240, force: pressure,
                            altitude: altitude, azimuth_x: cos(angle), azimuth_y: sin(angle),
                            roll_angle: 1.5 + side * (0.32 * sin(t * 3) + 0.12 * wrist), estimation_id: id,
                            is_predicted: 0, _pad: (0, 0, 0, 0, 0, 0, 0)
                        ))
                    id += 1
                }
                plan.append(Stroke(leftHand: left, start: clock, samples: samples))
                clock += count + Int(rng.nextFloat(in: 13...31))
            }
            let start = clock
            write(hello, .init(114, baseline), speed: left ? 250 : 315)
            let lift = plan.last!.end
            // A sliding heel before contact, a broad palm, contact during ink,
            // a recent lift and a real fingertip after the hand moves away.
            palms += [
                Contact(tick: start - 23, radius: 22, hovering: false, panDistance: 18, expected: .restore),
                Contact(tick: start - 8, radius: 64, hovering: true, expected: .reject),
                Contact(tick: start + 34, radius: 21, hovering: false, expected: .reject),
                Contact(tick: lift + 9, radius: 32, hovering: false, expected: .reject),
                Contact(tick: lift + 42, radius: 48, hovering: false, pinch: true, expected: .allow),
                Contact(tick: lift + 54, radius: 14, hovering: false, expected: .allow),
            ]
            clock += 64
            for part in equation { write(part, .init(302, baseline), speed: 244) }
            clock += 36
            var hatch: [Point] = []
            var reach: Float = 0
            for i in 0..<28 {
                let upper = i.isMultiple(of: 2)
                let y: Float = (upper ? -39 : 0) + 4 * sin(Float(i) * 0.45)
                let x = reach + (upper ? side * 13 : 0)
                hatch.append(Point(x, y + rng.nextFloat(in: -3.5...3.5)))
                reach += rng.nextFloat(in: 4...10)
            }
            write(hatch, .init(140, baseline + 102), speed: 525, shading: true)
            clock += 96
        }
        strokes = plan
        contacts = palms
    }
}

extension HandwritingReplay {
    func evaluate(_ touch: Contact) -> Contact.Outcome {
        let down = strokes.contains { ($0.start...$0.end).contains(touch.tick) }
        let lift = strokes.last { $0.end < touch.tick }?.end ?? -240
        guard
            PalmRejection.allowsGesture(
                radius: touch.radius, pencilDown: down, pinching: touch.pinch, protectWriting: true,
                hovering: touch.hovering, sinceLift: Double(touch.tick - lift) / 240
            )
        else { return .reject }
        if let distance = touch.panDistance, let next = strokes.first(where: { $0.start >= touch.tick }),
            PalmRejection.restoresPan(
                panning: true, pinching: touch.pinch,
                elapsed: Double(next.start - touch.tick) / 240, distance: distance)
        {
            return .restore
        }
        return .allow
    }

    // A synthetic OS prediction must only know points already delivered to the app.
    static func predict(_ samples: [NotatorInputSample], through i: Int, into tail: inout [NotatorInputSample]) {
        guard i > 0, samples[i].estimation_id % 11 != 0 else { return }
        let tip = samples[i]
        let prior = samples[i - 1]
        let dx = tip.x - prior.x
        let dy = tip.y - prior.y
        for step in 1...2 {
            var p = tip
            let reach = min(step == 1 ? 0.85 : 1.45, 4 / max(0.001, hypot(dx, dy)))
            p.x += dx * reach
            p.y += dy * reach
            p.timestamp += Double(step) / 240
            p.is_predicted = 1
            p.estimation_id = 0
            tail.append(p)
        }
    }
}

public struct HandwritingSummary: Codable, Sendable {
    let seed: UInt64
    let tool: String
    let strokes: Int
    let samples: Int
    var contactsChecked = 0
    var palmsRejected = 0
    var pansRestored = 0
    var gesturesAllowed = 0
    var contactFailures = 0
    var predictions = 0
    var corrections = 0

    mutating func checkContacts(in replay: HandwritingReplay, through tick: Int) {
        while contactsChecked < replay.contacts.count, replay.contacts[contactsChecked].tick <= tick {
            let contact = replay.contacts[contactsChecked]
            let outcome = replay.evaluate(contact)
            contactsChecked += 1
            switch outcome {
            case .reject: palmsRejected += 1
            case .restore: pansRestored += 1
            case .allow: gesturesAllowed += 1
            }
            if outcome != contact.expected { contactFailures += 1 }
        }
    }
}
