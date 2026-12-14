import CNotatorCore
import SwiftUI
import XCTest
@testable import NotatorApp

final class HandwritingTests: XCTestCase {
    func testGraphiteSoftnessIsIndependentOfTiltAndPenPresets() {
        var settings = ToolSettings()
        settings.activeTool = .pencil
        settings.pencilTiltToShade = false
        settings.pencilSoftness = 0.83
        let first = settings.toCBrushConfig(for: .purePaper)
        XCTAssertEqual(first.pressure_sensitivity, 0.83)
        XCTAssertEqual(first.tilt_sensitivity, 0)
        settings.pressureDynamics = 0
        settings.smoothing = 0.99
        settings.pencilTiltToShade = true
        let second = settings.toCBrushConfig(for: .purePaper)
        XCTAssertEqual(second.pressure_sensitivity, first.pressure_sensitivity)
        XCTAssertEqual(second.smoothing, first.smoothing)
        XCTAssertEqual(second.tilt_sensitivity, 1)
        settings.cleanInk = false
        XCTAssertEqual(settings.toCBrushConfig(for: .purePaper).smoothing, 0)
    }

    func testSavedPenRecallsNibSharpness() {
        var settings = ToolSettings()
        settings.tipSharpness = 0.81
        settings.saveCurrentAsPenPreset(at: 0)
        settings.tipSharpness = 0.22
        settings.applyPenPreset(at: 0)
        XCTAssertEqual(settings.tipSharpness, 0.81)
    }

    private func trial(pencil: Bool = true, amplitude: Float = 0, rate: Double = 120,
                       range: ClosedRange<Float> = 0.08...0.87) -> InkTrial {
        let samples: [NotatorInputSample] = (0...80).map { index in
            var sample = NotatorInputSample()
            sample.x = 10 + Float(index) * 1.5
            sample.y = 40 + (index.isMultiple(of: 2) ? -amplitude : amplitude)
            sample.timestamp = Double(index) / rate
            sample.altitude = .pi / 3
            sample.azimuth_x = 1
            sample.force = range.lowerBound + Float(index) / 80 * (range.upperBound - range.lowerBound)
            return sample
        }
        return InkTrial(samples: samples, pencil: pencil)
    }

    @MainActor
    func testStylesSelectDistinctBrushesAndLeaveSavedPresetsIntact() throws {
        var saved = ToolSettings()
        saved.penCustomInkRGBA8 = 0x894015FF
        saved.selectedHighlighterIndex = 4
        saved.penSizePresetsMm = [0.3, 0.62, 1.22]
        saved.saveCurrentAsPenPreset(at: 1)
        var tools = Set<UInt32>()
        for style in InkStyle.allCases {
            let result = style.applying(to: saved)
            let config = result.toCBrushConfig(for: .warmAlabaster)
            XCTAssertTrue(tools.insert(UInt32(config.tool.rawValue)).inserted)
            XCTAssertEqual(result, style.applying(to: result))
            XCTAssertEqual(result.previousDrawingTool, result.activeTool)
            XCTAssertEqual(result.penPresets, saved.penPresets)
            XCTAssertEqual(result.penSizePresetsMm, saved.penSizePresetsMm)
            XCTAssertEqual(result.penCustomInkRGBA8, saved.penCustomInkRGBA8)
            XCTAssertEqual(result.selectedHighlighterIndex, 4)
            XCTAssertFalse(try XCTUnwrap(InkStyle.previews[style]).isEmpty)
        }
        XCTAssertEqual(tools.count, 6)
        XCTAssertEqual(InkStyle.technical.applying(to: saved).activeStrokeWidthMM, 0.3)
        XCTAssertEqual(InkStyle.technical.applying(to: saved).pressureDynamics, 0)
        XCTAssertLessThan(InkStyle.gel.applying(to: saved).pressureDynamics, InkStyle.fountain.applying(to: saved).pressureDynamics)
    }

    func testFitRespondsToRangeJitterSpeedAndMissingPressure() throws {
        let current = ToolSettings().penResponse
        let steady = try XCTUnwrap(HandwritingAnalysis([trial()], current: current))
        let light = try XCTUnwrap(HandwritingAnalysis([trial(range: 0.18...0.28)], current: current))
        let shaky = try XCTUnwrap(HandwritingAnalysis([trial(amplitude: 0.25)], current: current))
        let quick = try XCTUnwrap(HandwritingAnalysis([trial(rate: 240)], current: current))
        XCTAssertEqual(steady.suggestion.tip, .fountain)
        XCTAssertEqual(light.suggestion.tip, .ballpoint)
        XCTAssertGreaterThan(light.suggestion.pressure, steady.suggestion.pressure)
        XCTAssertGreaterThan(shaky.jitter, steady.jitter)
        XCTAssertGreaterThan(shaky.suggestion.stabilization, steady.suggestion.stabilization)
        XCTAssertGreaterThan(quick.speed, steady.speed)
        XCTAssertLessThan(quick.suggestion.sharpness, steady.suggestion.sharpness)
        for sample in [trial(pencil: false), trial(range: 0.50...0.50)] {
            let analysis = try XCTUnwrap(HandwritingAnalysis([sample], current: current))
            XCTAssertNil(analysis.pressureRange)
            XCTAssertEqual(analysis.suggestion.pressure, current.pressure)
        }
        let dot = InkTrial(samples: [NotatorInputSample()], pencil: false)
        XCTAssertNil(HandwritingAnalysis(Array(repeating: dot, count: 80), current: current))
    }

    @MainActor
    func testPreviewUsesHandwritingAndClearDropsTheTrial() throws {
        let session = HandwritingSession()
        let settings = ToolSettings()
        let size = CGSize(width: 256, height: 120)
        session.add(trial(amplitude: 0.26), size: size, current: settings)
        let initial = try XCTUnwrap(session.original)
        let fitted = try XCTUnwrap(session.suggested)
        XCTAssertGreaterThan(initial.boundingBoxOfPath.width, 115)
        XCTAssertLessThan(initial.boundingBoxOfPath.width, 130)
        XCTAssertFalse(fitted.isEmpty)
        XCTAssertNotEqual(initial.boundingBoxOfPath, fitted.boundingBoxOfPath)
        XCTAssertEqual(settings, ToolSettings())
        session.clear()
        XCTAssertEqual(session.count, 0)
        XCTAssertNil(session.original)
        XCTAssertNil(session.suggested)
        XCTAssertNil(session.analysis)
        XCTAssertEqual(session.sourceSize, .zero)
    }

    @MainActor
    func testOptInPersistsOnlyResponseAndRevertRecoversLegacyPen() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let bridge = NotatorBridge(databaseURL: folder.appendingPathComponent("workspace.sqlite3"))
        defer { bridge.close() }
        let store = NotatorStore(bridge: bridge, defaults: defaults)
        var legacy = ToolSettings()
        legacy.penCustomInkRGBA8 = 0x551333FF
        legacy.cleanInk = false
        legacy.penPresets[0].name = "Lecture"
        let data = try PropertyListEncoder().encode(legacy)
        let encoded = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertNil(encoded["personalPen"])
        store.toolSettings = try PropertyListDecoder().decode(ToolSettings.self, from: data)
        let analysis = try XCTUnwrap(HandwritingAnalysis([trial()], current: legacy.penResponse))
        store.toolSettings.usePersonalPen(analysis.suggestion)
        store.saveWorkspacePreferences()
        let reopened = NotatorStore(bridge: bridge, defaults: defaults)
        XCTAssertEqual(reopened.toolSettings.penResponse, analysis.suggestion)
        let profile = try XCTUnwrap(reopened.toolSettings.personalPen)
        let profileData = try PropertyListEncoder().encode(profile)
        let dict = try XCTUnwrap(PropertyListSerialization.propertyList(from: profileData, format: nil) as? [String: Any])
        XCTAssertEqual(Set(dict.keys), ["response", "previous", "previousPreset"])
        reopened.toolSettings.revertPersonalPen()
        XCTAssertEqual(reopened.toolSettings, legacy)
    }

    @MainActor
    func testLatePencilPressureAndBoundedTrialLifetime() throws {
        let session = HandwritingSession()
        let size = CGSize(width: 240, height: 128)
        let current = ToolSettings()
        var stroke = trial(range: 0.5...0.5)
        for index in stroke.samples.indices { stroke.samples[index].estimation_id = UInt64(index + 1) }
        session.add(stroke, size: size, current: current)
        XCTAssertNil(session.analysis?.pressureRange)
        for var sample in stroke.samples.suffix(20) {
            sample.force = 0.85
            XCTAssertTrue(session.updateLastEstimate(sample))
        }
        session.replay(current: current)
        XCTAssertEqual(session.analysis?.pressureRange, 0.5...0.85)
        for _ in 0..<80 {
            session.add(InkTrial(samples: [NotatorInputSample()], pencil: false), size: size, current: current)
        }
        XCTAssertTrue(session.full)
        let count = session.count
        session.add(stroke, size: size, current: current)
        XCTAssertEqual(session.count, count)
        session.clear()
        XCTAssertFalse(session.full)
        XCTAssertFalse(session.updateLastEstimate(stroke.samples[0]))
    }

    @MainActor
    func testPenControlsFitShortAndNarrowPopovers() throws {
        let id = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        defer {
            defaults.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: folder)
        }
        let bridge = NotatorBridge(databaseURL: folder.appendingPathComponent("workspace.sqlite3"))
        defer { bridge.close() }
        let store = NotatorStore(bridge: bridge, defaults: defaults)
        for size in [CGSize(width: 288, height: 284), CGSize(width: 332, height: 760)] {
            for tool in [ToolKind.pen, .pencil, .highlighter] {
                store.toolSettings.activeTool = tool
                let view = ToolSettingsPopover(store: store, tool: tool)
                let host = UIHostingController(rootView: view)
                let fitted = host.sizeThatFits(in: size)
                XCTAssertLessThanOrEqual(fitted.height, size.height)
                XCTAssertLessThanOrEqual(fitted.width, size.width)
                XCTAssertGreaterThanOrEqual(fitted.height, 2 * 44)
                if tool == .pen {
                    let window = UIWindow(frame: CGRect(origin: .zero, size: fitted))
                    window.rootViewController = host
                    window.isHidden = false
                    defer { window.isHidden = true }
                    host.view.frame = window.bounds
                    host.view.layoutIfNeeded()
                    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                    let image = UIGraphicsImageRenderer(size: fitted).image { context in
                        window.layer.render(in: context.cgContext)
                    }
                    let capture = XCTAttachment(image: image)
                    capture.name = "Writing tools at " + String(Int(size.width))
                    capture.lifetime = .keepAlways
                    add(capture)
                }
            }
        }
    }
}
