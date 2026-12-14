import CNotatorCore
import SwiftUI
import UIKit

/// A disposable Rust engine with no open notebook. Active geometry gives the same
/// smoothing, width and nib angle as the canvas without committing a stroke.
private final class TrialEngine {
    private let engine: OpaquePointer

    init?() {
        guard let engine = notator_engine_new(":memory:") else { return nil }
        self.engine = engine
    }

    deinit { notator_engine_free(engine) }

    func render(_ trials: [InkTrial], settings: ToolSettings) -> CGPath {
        let path = CGMutablePath()
        var brush = settings.toCBrushConfig(for: .warmAlabaster)
        brush.scribble_to_erase_enabled = 0
        brush.hold_to_snap_enabled = 0
        notator_set_brush(engine, brush)
        for trial in trials {
            guard let first = trial.samples.first else { continue }
            _ = notator_stroke_begin(engine, first)
            defer { _ = notator_stroke_cancel(engine) }
            trial.samples.withUnsafeBufferPointer { samples in
                guard samples.count > 1, let start = samples.baseAddress else { return }
                // Stay inside the live smoothing window, even for a long connected word.
                for i in stride(from: 1, to: samples.count, by: 16) {
                    _ = notator_stroke_append(engine, start.advanced(by: i), min(16, samples.count - i))
                }
            }
            var count = 0
            guard let vertices = notator_active_vertices(engine, &count) else { continue }
            Self.append(vertices, count: count, to: path)
        }
        return path
    }

    // Remove the Metal shader's transparent antialias fringe before filling in Core Graphics.
    private static func append(_ vertices: UnsafePointer<NotatorInkVertex>, count: Int, to path: CGMutablePath) {
        func point(_ v: NotatorInkVertex) -> CGPoint { CGPoint(x: CGFloat(v.x), y: CGFloat(v.y)) }
        func edge(_ v: NotatorInkVertex, from center: CGPoint) -> CGPoint {
            let k = CGFloat(v.edge_dist / (v.edge_dist + 0.75))
            return CGPoint(x: center.x + (CGFloat(v.x) - center.x) * k,
                           y: center.y + (CGFloat(v.y) - center.y) * k)
        }
        func midpoint(_ a: NotatorInkVertex, _ b: NotatorInkVertex) -> CGPoint {
            CGPoint(x: CGFloat(a.x + b.x) / 2, y: CGFloat(a.y + b.y) / 2)
        }

        var i = 0
        while i + 2 < count {
            let a = vertices[i], b = vertices[i + 1], c = vertices[i + 2]
            if a.grain > 0 {
                a.appendGraphiteSweep(b, c, to: path)
                i += 6
                continue
            }
            if a.v == 1, b.v == -1, i + 5 < count {
                let d = vertices[i + 5]
                let start = midpoint(a, b), end = midpoint(c, d)
                path.move(to: edge(a, from: start))
                path.addLine(to: edge(b, from: start))
                path.addLine(to: edge(c, from: end))
                path.addLine(to: edge(d, from: end))
                i += 6
            } else {
                let center = point(a)
                path.move(to: center)
                path.addLine(to: edge(b, from: center))
                path.addLine(to: edge(c, from: center))
                i += 3
            }
            path.closeSubpath()
        }
    }
}

private extension Array where Element == NotatorInputSample {
    mutating func updateEstimate(_ point: NotatorInputSample) -> Bool {
        guard point.estimation_id != 0,
              let i = lastIndex(where: { $0.estimation_id == point.estimation_id }) else { return false }
        self[i].force = point.force
        self[i].altitude = point.altitude
        self[i].azimuth_x = point.azimuth_x
        self[i].azimuth_y = point.azimuth_y
        self[i].roll_angle = point.roll_angle
        return true
    }

    mutating func discardSamples() {
        withUnsafeMutableBytes { bytes in
            if let base = bytes.baseAddress { _ = memset_s(base, bytes.count, 0, bytes.count) }
        }
        removeAll(keepingCapacity: true)
    }
}

@MainActor @Observable
final class HandwritingSession {
    static let capacity = 4096
    private(set) var full = false
    @ObservationIgnored private var engine: TrialEngine?
    @ObservationIgnored private var trials: [InkTrial] = []
    private(set) var count = 0
    private(set) var analysis: HandwritingAnalysis?
    private(set) var original: CGPath?
    private(set) var suggested: CGPath?
    private(set) var sourceSize: CGSize = .zero
    private(set) var unavailable = false

    func add(_ trial: InkTrial, size: CGSize, current: ToolSettings) {
        guard !full, !trial.samples.isEmpty, trial.samples.count <= Self.capacity - count else { return }
        if trials.isEmpty { sourceSize = size }
        count += trial.samples.count
        trials.append(trial)
        full = count >= Self.capacity || trials.count >= 64
        replay(current: current)
    }

    func updateLastEstimate(_ point: NotatorInputSample) -> Bool {
        guard !trials.isEmpty else { return false }
        return trials[trials.count - 1].samples.updateEstimate(point)
    }

    func replay(current: ToolSettings) {
        if engine == nil { engine = TrialEngine() }
        guard let engine else { unavailable = true; return }
        analysis = HandwritingAnalysis(trials, current: current.penResponse)
        original = engine.render(trials, settings: current)
        if let analysis {
            var candidate = current
            analysis.suggestion.apply(to: &candidate)
            suggested = engine.render(trials, settings: candidate)
        }
    }

    func clear() {
        for index in trials.indices { trials[index].samples.discardSamples() }
        trials.removeAll()
        engine = nil
        original = nil
        suggested = nil
        analysis = nil
        count = 0
        full = false
        sourceSize = .zero
        unavailable = false
    }
}

struct HandwritingPad: UIViewRepresentable {
    let session: HandwritingSession
    let settings: ToolSettings

    func makeUIView(context: Context) -> HandwritingInputView {
        HandwritingInputView(session: session, settings: settings)
    }

    func updateUIView(_ view: HandwritingInputView, context: Context) {}
}

// Claim touches on the pad before the sheet's vertical drag can cancel the drawing view.
// The view still receives the original coalesced touches and late pressure updates.
private final class WritingContactGesture: UIGestureRecognizer {
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if state == .possible { state = .began }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        if numberOfTouches <= touches.count { state = .ended }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        state = .cancelled
    }
}

final class HandwritingInputView: UIView {
    private var active: UITouch?
    private var samples: [NotatorInputSample] = []
    private let session: HandwritingSession
    private let settings: ToolSettings

    init(session: HandwritingSession, settings: ToolSettings) {
        self.session = session
        self.settings = settings
        super.init(frame: .zero)
        samples.reserveCapacity(HandwritingSession.capacity)
        isOpaque = false
        isMultipleTouchEnabled = true
        let writing = WritingContactGesture()
        writing.allowedTouchTypes = [UITouch.TouchType.direct, .pencil].map { NSNumber(value: $0.rawValue) }
        writing.cancelsTouchesInView = false
        writing.delaysTouchesEnded = false
        addGestureRecognizer(writing)
        isAccessibilityElement = true
        accessibilityLabel = "Handwriting sample"
        accessibilityHint = "Write a few words here with Apple Pencil or a finger."
        accessibilityTraits = .allowsDirectInteraction
    }

    required init?(coder: NSCoder) { nil }

    override func willMove(toWindow newWindow: UIWindow?) {
        if newWindow == nil { cancel() }
        super.willMove(toWindow: newWindow)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard !session.full else { return }
        if let pencil = touches.first(where: { $0.type == .pencil }) {
            cancel()
            active = pencil
        } else if active == nil {
            active = touches.first(where: { $0.type == .direct })
        } else {
            return
        }
        capture(touches, event: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        capture(touches, event: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let active, touches.contains(active) else { return }
        capture(touches, event: event)
        let size = session.sourceSize == .zero ? bounds.size : session.sourceSize
        let trial = InkTrial(samples: samples, pencil: active.type == .pencil)
        session.add(trial, size: size, current: settings)
        cancel()
    }

    override func touchesEstimatedPropertiesUpdated(_ touches: Set<UITouch>) {
        var replay = false
        for touch in touches where touch.estimationUpdateIndex != nil {
            let update = NotatorTouchInput.makeSample(from: touch, in: self, pagePoint: .zero, isPredicted: false)
            if !samples.updateEstimate(update), session.updateLastEstimate(update) { replay = true }
        }
        if replay { session.replay(current: settings) }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let active, touches.contains(active) { cancel() }
    }

    private func cancel() {
        active = nil
        samples.discardSamples()
        samples.reserveCapacity(HandwritingSession.capacity)
        setNeedsDisplay()
    }

    private func capture(_ touches: Set<UITouch>, event: UIEvent?) {
        guard let active, touches.contains(active), bounds.width > 0, bounds.height > 0 else { return }
        if let coalesced = event?.coalescedTouches(for: active), !coalesced.isEmpty {
            for touch in coalesced { append(touch) }
        } else {
            append(active)
        }
        setNeedsDisplay()
    }

    private func append(_ touch: UITouch) {
        guard samples.count < HandwritingSession.capacity - session.count,
              touch.timestamp > (samples.last?.timestamp ?? 0) else { return }
        let point = touch.preciseLocation(in: self)
        guard bounds.contains(point) else { return }
        let size = session.sourceSize == .zero ? bounds.size : session.sourceSize
        let mapped = CGPoint(x: point.x * size.width / bounds.width, y: point.y * size.height / bounds.height)
        samples.append(NotatorTouchInput.makeSample(from: touch, in: self, pagePoint: mapped, isPredicted: false))
    }

    override func draw(_ rect: CGRect) {
        guard let first = samples.first, let context = UIGraphicsGetCurrentContext() else { return }
        if session.sourceSize != .zero {
            context.scaleBy(x: bounds.width / session.sourceSize.width, y: bounds.height / session.sourceSize.height)
        }
        context.setStrokeColor(UIColor(NotatorTokens.inkPrimary).cgColor)
        context.setLineWidth(CGFloat(settings.activeStrokeWidthPoints))
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.move(to: CGPoint(x: CGFloat(first.x), y: CGFloat(first.y)))
        for point in samples { context.addLine(to: CGPoint(x: CGFloat(point.x), y: CGFloat(point.y))) }
        context.strokePath()
    }
}

extension PenTip {
    /// Render one shared penmanship sample through each real brush, once on first use.
    @MainActor static let previews: [PenTip: CGPath] = {
        guard let engine = TrialEngine() else { return [:] }
        let samples = (0..<61).map { index in
            var sample = NotatorInputSample()
            let t = Float(index) / 60
            sample.x = 4 + Float(index)
            sample.y = 10 - sin(t * .pi * 3) * 4.5
            sample.force = 0.045 + 0.85 * pow(sin(t * .pi), 2)
            sample.altitude = .pi / 4
            sample.azimuth_x = 1
            sample.timestamp = Double(index) / 240
            return sample
        }
        let trial = InkTrial(samples: samples, pencil: true)
        return Dictionary(uniqueKeysWithValues: writingTips.map { tip in
            var settings = ToolSettings()
            settings.selectPenTip(tip)
            settings.activeStrokeWidthMM = 1.2
            return (tip, engine.render([trial], settings: settings))
        })
    }()
}
