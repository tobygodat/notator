import CNotatorCore
import Foundation

/// The five controls that affect the feel of a pen, independent of ink and width.
struct PenResponse: Equatable, Codable, Sendable {
    var tip: PenTip
    var stabilization: Float
    var pressure: Float
    var sharpness: Float
    var cleanInk = true

    func apply(to settings: inout ToolSettings) {
        settings.penTip = tip
        settings.smoothing = stabilization
        settings.pressureDynamics = pressure
        settings.tipSharpness = sharpness
        settings.cleanInk = cleanInk
        settings.activePenPresetIndex = nil
    }
}

struct PersonalPen: Equatable, Codable, Sendable {
    var response: PenResponse
    var previous: PenResponse
    var previousPreset: Int?
}

extension ToolSettings {
    var penResponse: PenResponse {
        PenResponse(tip: penTip, stabilization: smoothing, pressure: pressureDynamics,
                    sharpness: tipSharpness, cleanInk: cleanInk)
    }

    mutating func usePersonalPen(_ response: PenResponse) {
        guard personalPen?.response != response || penResponse != response else { return }
        personalPen = PersonalPen(response: response, previous: penResponse, previousPreset: activePenPresetIndex)
        response.apply(to: &self)
    }

    mutating func revertPersonalPen() {
        guard let profile = personalPen else { return }
        profile.previous.apply(to: &self)
        activePenPresetIndex = profile.previousPreset
        personalPen = nil
    }
}

enum InkStyle: String, CaseIterable, Identifiable {
    case everyday = "Everyday"
    case fountain = "Fountain"
    case technical = "Technical"
    case gel = "Gel"
    case graphite = "Graphite"
    case highlighter = "Highlighter"

    var id: Self { self }

    private var response: PenResponse? {
        switch self {
        case .everyday: PenResponse(tip: .ballpoint, stabilization: 0.22, pressure: 0.48, sharpness: 0.32)
        case .fountain: PenResponse(tip: .fountain, stabilization: 0.28, pressure: 0.83, sharpness: 0.76)
        case .technical: PenResponse(tip: .fineliner, stabilization: 0.14, pressure: 0, sharpness: 0)
        case .gel: PenResponse(tip: .brush, stabilization: 0.34, pressure: 0.23, sharpness: 0.08)
        case .graphite, .highlighter: nil
        }
    }

    /// Select existing width slots. A style never overwrites a saved width, color or quick preset.
    func applying(to settings: ToolSettings) -> ToolSettings {
        var result = settings
        if let response {
            result.activeTool = .pen
            response.apply(to: &result)
            result.penQuickSizeSlot = self == .technical ? 0 : 1
        } else if self == .graphite {
            result.activeTool = .pencil
            result.pencilTiltToShade = true
            result.pencilSoftness = 0.68
            result.pencilQuickSizeSlot = 1
        } else {
            result.activeTool = .highlighter
            result.highlighterOpacity = 0.30
            result.highlighterStraightLineSnap = true
            result.highlighterQuickSizeSlot = 1
        }
        result.previousDrawingTool = result.activeTool
        return result
    }
}

/// Private to an open setup sheet. Only PenResponse is copied to preferences.
struct InkTrial {
    var samples: [NotatorInputSample]
    let pencil: Bool
}

struct HandwritingAnalysis {
    let speed: Float
    let jitter: Float
    let pressureRange: ClosedRange<Float>?
    let suggestion: PenResponse

    init?(_ trials: [InkTrial], current: PenResponse) {
        var forces: [Float] = []
        var velocities: [Float] = []
        var deviations: [Float] = []
        var length: Float = 0
        for trial in trials {
            let points = trial.samples
            guard points.count >= 3 else { continue }
            for i in 1..<points.count {
                let a = points[i - 1], b = points[i]
                let dt = Float(b.timestamp - a.timestamp)
                let dx = b.x - a.x, dy = b.y - a.y
                let distance = hypot(dx, dy)
                guard dt > 0, dt < 0.1, distance > 0.02, distance < 40 else { continue }
                velocities.append(min(2_000, distance / dt))
                length += distance
                if trial.pencil && b.force > 0 && b.force <= 2 { forces.append(b.force) }

                // Local cross-track error ignores pen lifts and deliberate sharp corners.
                guard i + 1 < points.count else { continue }
                let c = points[i + 1]
                let ux = c.x - b.x, uy = c.y - b.y
                guard dx * ux + dy * uy > 0, c.timestamp > b.timestamp, c.timestamp - b.timestamp < 0.1 else { continue }
                let chord = hypot(dx + ux, dy + uy)
                if chord > 0.2 { deviations.append(abs(dx * uy - dy * ux) / chord) }
            }
        }
        guard velocities.count >= 16, length >= 48 else { return nil }

        velocities.sort()
        deviations.sort()
        forces.sort()
        speed = velocities[velocities.count / 2]
        jitter = deviations.isEmpty ? 0 : deviations[deviations.count * 3 / 4]
        let briskness = min(speed / 700, 1)
        let noise = min(jitter / 0.55, 1)
        let smoothing = 0.15 + 0.45 * noise + 0.10 * briskness

        // The engine has a fixed perceptual pressure curve. Adjust its gain for the
        // writer's central 80% range, excluding outliers and pressureless input.
        let low = forces.isEmpty ? 0 : forces[forces.count / 10]
        let high = forces.isEmpty ? 0 : forces[forces.count * 9 / 10]
        if forces.count >= 12, high - low >= 0.035 {
            pressureRange = low...high
        } else {
            pressureRange = nil
        }
        let sensitivity: Float
        if let range = pressureRange {
            func response(_ force: Float) -> Float {
                let power = pow(min(force, 1.5), 0.82)
                let knee = pow(Float(0.3), 0.82)
                return min(1.12, power * (1 + knee) / (power + knee))
            }
            let span = response(range.upperBound) - response(range.lowerBound)
            sensitivity = min(0.92, max(0.32, 0.23 / max(0.01, span)))
        } else {
            sensitivity = current.pressure
        }
        let expressive = pressureRange != nil && high - low > 0.25 && speed < 540
        suggestion = PenResponse(
            tip: expressive ? .fountain : .ballpoint,
            stabilization: smoothing, pressure: sensitivity,
            sharpness: (expressive ? 0.68 : 0.43) - 0.18 * noise - 0.10 * briskness
        )
    }
}
