import CNotatorCore
import CoreGraphics
import Foundation
import SwiftUI
import simd

// MARK: - Writing Tools & Settings

public enum ToolKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case pen
    case pencil
    case highlighter
    case eraser
    case lasso

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .pen: "Pen"
        case .pencil: "Pencil"
        case .highlighter: "Highlighter"
        case .eraser: "Eraser"
        case .lasso: "Lasso"
        }
    }
}

public enum PenTip: UInt8, CaseIterable, Identifiable, Codable, Sendable {
    static let writingTips: [Self] = [.ballpoint, .fountain]

    case ballpoint = 0
    case fountain = 1
    case brush = 3
    case fineliner = 2

    public var id: UInt8 { rawValue }

    public var displayName: String {
        switch self {
        case .ballpoint: "Ballpoint"
        case .fountain: "Fountain"
        case .brush: "Brush"
        case .fineliner: "Fineliner"
        }
    }
}

public typealias PenTipStyle = PenTip

public enum PreferredFitMode: String, CaseIterable, Codable, Sendable {
    case fitPage
    case fitWidth
}

struct NotebookPosition: Codable {
    let pageID: String
    let pageCenter: CGPoint
    let relativeZoom: CGFloat
    var fitsPage: Bool? = nil
}

public struct PenQuickPreset: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public var name: String
    public var penTip: PenTipStyle
    public var widthMm: Float
    public var inkSwatchIndex: Int
    public var smoothing: Float
    public var pressureSensitivity: Float
    public var customInkRGBA8: UInt32?
    public var cleanInk: Bool?
    public var tipSharpness: Float?
    var onToolbar: Bool?

    public init(
        id: String,
        name: String,
        penTip: PenTipStyle,
        widthMm: Float,
        inkSwatchIndex: Int,
        smoothing: Float,
        pressureSensitivity: Float
    ) {
        self.id = id
        self.name = name
        self.penTip = penTip
        self.widthMm = widthMm
        self.inkSwatchIndex = inkSwatchIndex
        self.smoothing = smoothing
        self.pressureSensitivity = pressureSensitivity
    }

    public static let defaults: [PenQuickPreset] = [
        PenQuickPreset(
            id: "fine",
            name: "Fine",
            penTip: .ballpoint,
            widthMm: 0.4,
            inkSwatchIndex: 0,
            smoothing: 0.20,
            pressureSensitivity: 0.60
        ),
        PenQuickPreset(
            id: "daily",
            name: "Daily",
            penTip: .ballpoint,
            widthMm: 0.8,
            inkSwatchIndex: 0,
            smoothing: 0.20,
            pressureSensitivity: 0.72
        ),
        PenQuickPreset(
            id: "fountain",
            name: "Fountain",
            penTip: .fountain,
            widthMm: 1.0,
            inkSwatchIndex: 1,
            smoothing: 0.25,
            pressureSensitivity: 0.85
        ),
    ]
}

public enum EraserMode: UInt8, CaseIterable, Identifiable, Codable, Sendable {
    case standard = 3
    case precision = 1
    case stroke = 0
    case layer = 2

    public var id: UInt8 { rawValue }

    public var displayName: String {
        switch self {
        case .standard: "Standard"
        case .precision: "Precision"
        case .stroke: "Stroke"
        case .layer: "Layer"
        }
    }
}

public enum LibraryFilter: Hashable, Sendable {
    case allNotes
    case pinned
    case recent
    case folder(String)
    case tag(String)
}

public enum LibraryLayoutMode: String, CaseIterable, Sendable {
    case grid
    case list
}

public enum PageSizePreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case letter
    case a4

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .letter: "Letter"
        case .a4: "A4"
        }
    }

    public var portraitSizePoints: (width: Float, height: Float) {
        switch self {
        case .letter: (612.0, 792.0)
        case .a4: (595.28, 841.89)
        }
    }
}

public enum PageOrientation: String, CaseIterable, Identifiable, Codable, Sendable {
    case portrait
    case landscape

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .portrait: "Portrait"
        case .landscape: "Landscape"
        }
    }

    public var symbolName: String {
        switch self {
        case .portrait: "rectangle.portrait"
        case .landscape: "rectangle"
        }
    }
}

public struct NewNotePreset: Hashable, Codable, Sendable {
    public var surface: NotatorTokens.PaperSurface
    public var template: NotatorTokens.PaperTemplate
    public var sizePreset: PageSizePreset
    public var orientation: PageOrientation

    public init(
        surface: NotatorTokens.PaperSurface = .warmAlabaster,
        template: NotatorTokens.PaperTemplate = .dotted,
        sizePreset: PageSizePreset = .letter,
        orientation: PageOrientation = .portrait
    ) {
        self.surface = surface
        self.template = template
        self.sizePreset = sizePreset
        self.orientation = orientation
    }

    public var isLandscape: Bool { orientation == .landscape }

    public var widthPoints: Float {
        let p = sizePreset.portraitSizePoints
        return isLandscape ? p.height : p.width
    }

    public var heightPoints: Float {
        let p = sizePreset.portraitSizePoints
        return isLandscape ? p.width : p.height
    }
}

/// Active stroke tool configuration mirrored 1:1 to Rust `NotatorBrushConfig`.
public struct ToolSettings: Equatable, Codable, Sendable {
    public var activeTool: ToolKind = .pen
    public var previousDrawingTool: ToolKind = .pen

    // Pen settings
    public var penTip: PenTip = .fountain
    public var smoothing: Float = 0.30          // 0.0 ... 1.0 (default 30%)
    public var pressureDynamics: Float = 0.72   // 0.0 ... 1.0
    public var tipSharpness: Float = 0.55       // 0.0 ... 1.0 (taper & nib contrast)
    public var cleanInk: Bool = true
    public var reduceLatency: Bool = true       // Low-latency predicted ink (GoodNotes-style)

    // Pencil settings
    public var pencilTiltToShade: Bool = true
    public var pencilSoftness: Float = 0.55     // 0.0 ... 1.0

    // Highlighter settings
    public var highlighterStraightLineSnap: Bool = true
    public var highlighterOpacity: Float = 0.32 // 0.15 ... 0.60

    // Eraser settings
    public var eraserMode: EraserMode = .standard
    public var eraserAutoDeselect: Bool = false
    public var eraserHighlighterOnly: Bool = false

    // Gesture & geometry toggles
    public var scribbleToEraseEnabled: Bool = true
    public var holdToSnapEnabled: Bool = true
    public var snapShapesToGrid: Bool = true
    public var isRulerVisible: Bool = false
    public var drawWithFinger: Bool = false

    // Pen quick presets
    public var penPresets: [PenQuickPreset] = PenQuickPreset.defaults
    public var activePenPresetIndex: Int? = 1
    var personalPen: PersonalPen?

    // Quick color slots on the floating pen dock (remembered independently per tool)
    public var quickInkIndices: [Int] = [0, 1, 2]
    public var penQuickColorSlot: Int = 0
    public var pencilQuickColorSlot: Int = 0
    public var penInkSwatchIndex: Int = 0
    public var pencilInkSwatchIndex: Int = 0
    public var penCustomInkRGBA8: UInt32? = nil
    public var pencilCustomInkRGBA8: UInt32? = nil

    public var selectedHighlighterIndex: Int = 0

    /// Per-tool stroke sizes in mm; 1 mm ≈ 2.83465 pt on paper.
    public var penSizePresetsMm: [Float] = [0.4, 0.8, 1.5]
    public var pencilSizePresetsMm: [Float] = [0.6, 1.2, 2.2]
    public var highlighterSizePresetsMm: [Float] = [2.8, 4.5, 7.0]
    private static let defaultEraserSizes: [Float] = [2.0, 4.5, 9.0]
    private static let defaultPrecisionSizes: [Float] = [0.2, 1.0, 4.5]
    public var eraserSizePresetsMm: [Float] = Self.defaultEraserSizes
    private var standardEraserSizesMm: [Float]?
    private var precisionEraserSizesMm: [Float]?
    private var layerEraserSizesMm: [Float]?

    // Old preferences shared custom widths. Keep those until the first independent edit.
    private var precisionSizes: [Float] {
        precisionEraserSizesMm ?? (eraserSizePresetsMm == Self.defaultEraserSizes
            ? Self.defaultPrecisionSizes : eraserSizePresetsMm)
    }

    /// Per-tool remembered quick size slot (`0...2`).
    public var penQuickSizeSlot: Int = 1
    public var pencilQuickSizeSlot: Int = 1
    public var highlighterQuickSizeSlot: Int = 1
    public var eraserQuickSizeSlot: Int = 1
    private var standardEraserQuickSizeSlot: Int?
    private var precisionEraserQuickSizeSlot: Int?
    private var layerEraserQuickSizeSlot: Int?

    public init() {}

    func quickInkIndex(at slot: Int) -> Int {
        quickInkIndices.indices.contains(slot) ? quickInkIndices[slot] : selectedInkSwatchIndex
    }

    func quickColor(slot: Int, on surface: NotatorTokens.PaperSurface, currentOnly: Bool = false)
        -> (color: Color, name: String)
    {
        if activeTool == .highlighter {
            let index = currentOnly ? selectedHighlighterIndex : slot
            let swatches = NotatorTokens.highlighterSwatches
            let swatch = swatches[min(max(index, 0), swatches.count - 1)]
            return (swatch.color(for: surface), swatch.name)
        }
        if let rgba = customInkRGBA8, currentOnly || selectedQuickColorSlot == slot {
            return (.fromPackedRGBA8(rgba), "Custom Ink")
        }
        let index = currentOnly ? selectedInkSwatchIndex : quickInkIndex(at: slot)
        let swatches = NotatorTokens.inkSwatches
        let swatch = swatches[min(max(index, 0), swatches.count - 1)]
        return (swatch.color(for: surface), swatch.name)
    }

    /// Active tool's remembered quick color slot.
    public var selectedQuickColorSlot: Int {
        get {
            switch activeTool {
            case .pencil: pencilQuickColorSlot
            case .highlighter: selectedHighlighterIndex
            case .pen, .eraser, .lasso: penQuickColorSlot
            }
        }
        set {
            switch activeTool {
            case .pencil: pencilQuickColorSlot = newValue
            case .highlighter: selectedHighlighterIndex = min(max(newValue, 0), NotatorTokens.highlighterSwatches.count - 1)
            case .pen, .eraser, .lasso: penQuickColorSlot = newValue
            }
        }
    }

    /// Active tool's remembered ink swatch index.
    public var selectedInkSwatchIndex: Int {
        get {
            switch activeTool {
            case .pencil: pencilInkSwatchIndex
            case .pen, .highlighter, .eraser, .lasso: penInkSwatchIndex
            }
        }
        set {
            switch activeTool {
            case .pencil: pencilInkSwatchIndex = newValue
            case .pen, .highlighter, .eraser, .lasso: penInkSwatchIndex = newValue
            }
        }
    }

    /// Active tool's optional custom ink color override.
    public var customInkRGBA8: UInt32? {
        get {
            switch activeTool {
            case .pencil: pencilCustomInkRGBA8
            case .highlighter: nil
            case .pen, .eraser, .lasso: penCustomInkRGBA8
            }
        }
        set {
            switch activeTool {
            case .pencil: pencilCustomInkRGBA8 = newValue
            case .highlighter: break
            case .pen, .eraser, .lasso: penCustomInkRGBA8 = newValue
            }
        }
    }

    /// Active tool's quick size presets in millimeters.
    public var quickSizePresetsMM: [Float] {
        get {
            switch activeTool {
            case .pen, .lasso: penSizePresetsMm
            case .pencil: pencilSizePresetsMm
            case .highlighter: highlighterSizePresetsMm
            case .eraser where eraserMode == .standard: standardEraserSizesMm ?? Self.defaultEraserSizes
            case .eraser where eraserMode == .precision: precisionSizes
            case .eraser where eraserMode == .layer: layerEraserSizesMm ?? Self.defaultEraserSizes
            case .eraser: eraserSizePresetsMm
            }
        }
        set {
            switch activeTool {
            case .pen, .lasso: penSizePresetsMm = newValue
            case .pencil: pencilSizePresetsMm = newValue
            case .highlighter: highlighterSizePresetsMm = newValue
            case .eraser where eraserMode == .standard: standardEraserSizesMm = newValue
            case .eraser where eraserMode == .precision: precisionEraserSizesMm = newValue
            case .eraser where eraserMode == .layer: layerEraserSizesMm = newValue
            case .eraser:
                if precisionEraserSizesMm == nil { precisionEraserSizesMm = precisionSizes }
                eraserSizePresetsMm = newValue
            }
        }
    }

    /// Active tool's selected quick size slot (`0...2`).
    public var selectedQuickSizeSlot: Int {
        get {
            switch activeTool {
            case .pen, .lasso: penQuickSizeSlot
            case .pencil: pencilQuickSizeSlot
            case .highlighter: highlighterQuickSizeSlot
            case .eraser where eraserMode == .standard: standardEraserQuickSizeSlot ?? 1
            case .eraser where eraserMode == .precision: precisionEraserQuickSizeSlot ?? eraserQuickSizeSlot
            case .eraser where eraserMode == .layer: layerEraserQuickSizeSlot ?? 1
            case .eraser: eraserQuickSizeSlot
            }
        }
        set {
            let clamped = min(max(newValue, 0), 2)
            switch activeTool {
            case .pen, .lasso: penQuickSizeSlot = clamped
            case .pencil: pencilQuickSizeSlot = clamped
            case .highlighter: highlighterQuickSizeSlot = clamped
            case .eraser where eraserMode == .standard: standardEraserQuickSizeSlot = clamped
            case .eraser where eraserMode == .precision: precisionEraserQuickSizeSlot = clamped
            case .eraser where eraserMode == .layer: layerEraserQuickSizeSlot = clamped
            case .eraser:
                if precisionEraserQuickSizeSlot == nil { precisionEraserQuickSizeSlot = eraserQuickSizeSlot }
                eraserQuickSizeSlot = clamped
            }
        }
    }

    public var activeStrokeWidthRangeMM: ClosedRange<Float> {
        switch activeTool {
        case .pen, .pencil, .lasso: 0.2...6.0
        case .highlighter: 1.0...12.0
        case .eraser: eraserMode == .precision ? 0.2...16.0 : 1.0...16.0
        }
    }

    public var activeStrokeWidthMM: Float {
        get {
            let presets = quickSizePresetsMM
            guard !presets.isEmpty else { return 0.8 }
            let idx = min(max(selectedQuickSizeSlot, 0), presets.count - 1)
            return presets[idx]
        }
        set {
            let range = activeStrokeWidthRangeMM
            let clamped = min(max(newValue, range.lowerBound), range.upperBound)
            var presets = quickSizePresetsMM
            guard !presets.isEmpty else { return }
            let idx = min(max(selectedQuickSizeSlot, 0), presets.count - 1)
            presets[idx] = clamped
            quickSizePresetsMM = presets
        }
    }

    public var activeStrokeWidthPoints: Float {
        activeStrokeWidthMM * 2.83465
    }

    // Mirrors the sweep in NotatorEngine::apply_eraser_at. Rust adds each stroke's half-width.
    var eraserRadiusPoints: Float {
        max(activeStrokeWidthPoints * 0.5, eraserMode == .stroke ? 4 : 0.1)
    }

    func isUsingPen(at index: Int) -> Bool {
        guard activeTool == .pen, activePenPresetIndex == index, penPresets.indices.contains(index) else { return false }
        let pen = penPresets[index]
        return penTip == pen.penTip && activeStrokeWidthMM == pen.widthMm &&
            penInkSwatchIndex == pen.inkSwatchIndex && penCustomInkRGBA8 == pen.customInkRGBA8 &&
            smoothing == pen.smoothing && pressureDynamics == pen.pressureSensitivity &&
            cleanInk == (pen.cleanInk ?? true) && tipSharpness == (pen.tipSharpness ?? tipSharpness)
    }

    mutating func addPen(named name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        penPresets.append(PenQuickPreset(
            id: UUID().uuidString, name: name, penTip: penTip, widthMm: activeStrokeWidthMM,
            inkSwatchIndex: penInkSwatchIndex, smoothing: smoothing, pressureSensitivity: pressureDynamics
        ))
        saveCurrentAsPenPreset(at: penPresets.count - 1)
    }

    mutating func removePen(at index: Int) {
        guard penPresets.indices.contains(index) else { return }
        penPresets.remove(at: index)
        func remaining(_ old: Int?) -> Int? {
            guard let old, old != index else { return nil }
            return old < index ? old : old - 1
        }
        activePenPresetIndex = remaining(activePenPresetIndex)
        let previous = remaining(personalPen?.previousPreset)
        personalPen?.previousPreset = previous
    }

    public mutating func applyPenPreset(at index: Int) {
        guard penPresets.indices.contains(index) else { return }
        let preset = penPresets[index]
        activeTool = .pen
        previousDrawingTool = .pen
        penTip = preset.penTip
        smoothing = min(max(preset.smoothing, 0.0), 1.0)
        pressureDynamics = min(max(preset.pressureSensitivity, 0.0), 1.0)
        cleanInk = preset.cleanInk ?? true
        if let sharpness = preset.tipSharpness { tipSharpness = min(max(sharpness, 0), 1) }

        let clampedSwatch = min(max(preset.inkSwatchIndex, 0), NotatorTokens.inkSwatches.count - 1)
        penInkSwatchIndex = clampedSwatch
        penCustomInkRGBA8 = preset.customInkRGBA8
        if let matchingColorSlot = quickInkIndices.firstIndex(of: clampedSwatch) {
            penQuickColorSlot = matchingColorSlot
        } else if quickInkIndices.indices.contains(penQuickColorSlot), penCustomInkRGBA8 == nil {
            quickInkIndices[penQuickColorSlot] = clampedSwatch
        }

        let clampedWidth = min(max(preset.widthMm, 0.2), 6.0)
        if !penSizePresetsMm.isEmpty {
            if let exactSlot = penSizePresetsMm.firstIndex(where: { abs($0 - clampedWidth) < 0.0001 }) {
                penQuickSizeSlot = exactSlot
            } else {
                var closestSlot = min(max(penQuickSizeSlot, 0), penSizePresetsMm.count - 1)
                var bestDelta = Float.greatestFiniteMagnitude
                for (slot, existing) in penSizePresetsMm.enumerated() {
                    let delta = abs(existing - clampedWidth)
                    if delta < bestDelta {
                        bestDelta = delta
                        closestSlot = slot
                    }
                }
                penQuickSizeSlot = closestSlot
                penSizePresetsMm[closestSlot] = clampedWidth
            }
        }
        activePenPresetIndex = index
    }

    public mutating func saveCurrentAsPenPreset(at index: Int) {
        guard penPresets.indices.contains(index) else { return }
        let currentWidth: Float = if penSizePresetsMm.isEmpty {
            0.8
        } else {
            penSizePresetsMm[min(max(penQuickSizeSlot, 0), penSizePresetsMm.count - 1)]
        }
        penPresets[index].penTip = penTip
        penPresets[index].widthMm = currentWidth
        penPresets[index].inkSwatchIndex = penInkSwatchIndex
        penPresets[index].smoothing = smoothing
        penPresets[index].pressureSensitivity = pressureDynamics
        penPresets[index].customInkRGBA8 = penCustomInkRGBA8
        penPresets[index].cleanInk = cleanInk
        penPresets[index].tipSharpness = tipSharpness
        activePenPresetIndex = index
    }

    public func resolvedStrokeRGBA8(for surface: NotatorTokens.PaperSurface) -> UInt32 {
        switch activeTool {
        case .highlighter:
            let swatch = NotatorTokens.highlighterSwatches[
                min(max(selectedHighlighterIndex, 0), NotatorTokens.highlighterSwatches.count - 1)
            ]
            let alpha = UInt8(min(max(Int(round(highlighterOpacity * 255.0)), 25), 200))
            return swatch.packedRGBA8(for: surface, alpha: alpha)
        default:
            if let custom = customInkRGBA8 {
                return custom
            }
            let swatch = NotatorTokens.inkSwatches[
                min(max(selectedInkSwatchIndex, 0), NotatorTokens.inkSwatches.count - 1)
            ]
            return swatch.packedRGBA8(for: surface, alpha: 0xFF)
        }
    }

    public func resolvedStrokeSIMD(for surface: NotatorTokens.PaperSurface) -> SIMD4<Float> {
        let packed = resolvedStrokeRGBA8(for: surface)
        return SIMD4<Float>(
            Float((packed >> 24) & 0xFF) / 255.0,
            Float((packed >> 16) & 0xFF) / 255.0,
            Float((packed >> 8) & 0xFF) / 255.0,
            Float(packed & 0xFF) / 255.0
        )
    }

    var canHoldToSnap: Bool {
        switch activeTool {
        case .highlighter: highlighterStraightLineSnap && holdToSnapEnabled
        case .pen, .pencil: holdToSnapEnabled
        case .eraser, .lasso: false
        }
    }

    public func toCBrushConfig(for surface: NotatorTokens.PaperSurface) -> NotatorBrushConfig {
        let toolKind: NotatorToolKind = switch activeTool {
        case .pen:
            switch penTip {
            case .fountain: NOTATOR_TOOL_FOUNTAIN_PEN
            case .ballpoint: NOTATOR_TOOL_BALLPOINT
            case .brush: NOTATOR_TOOL_BRUSH_PEN
            case .fineliner: NOTATOR_TOOL_MONOLINE
            }
        case .pencil:
            NOTATOR_TOOL_PENCIL
        case .highlighter:
            NOTATOR_TOOL_HIGHLIGHTER
        case .eraser:
            eraserMode.coreTool
        case .lasso:
            NOTATOR_TOOL_LASSO
        }

        let rgba = resolvedStrokeSIMD(for: surface)
        let tiltSensitivity: Float = switch activeTool {
        case .pencil: pencilTiltToShade ? 1.0 : 0.0
        case .pen where penTip == .fountain || penTip == .brush || penTip == .ballpoint: tipSharpness
        default: 0.0
        }

        return NotatorBrushConfig(
            tool: toolKind,
            width_pt: activeStrokeWidthPoints,
            color_r: rgba.x,
            color_g: rgba.y,
            color_b: rgba.z,
            color_a: rgba.w,
            smoothing: cleanInk ? (activeTool == .pencil ? 0.16 : smoothing) : 0,
            pressure_sensitivity: activeTool == .pencil ? pencilSoftness : pressureDynamics,
            tilt_sensitivity: tiltSensitivity,
            scribble_to_erase_enabled: scribbleToEraseEnabled ? 1 : 0,
            hold_to_snap_enabled: canHoldToSnap ? 1 : 0,
            eraser_highlighter_only: eraserHighlighterOnly ? 1 : 0,
            _pad: 0
        )
    }
}

// MARK: - Domain Models (Matched 1:1 to notator_core.h JSON Schemas)

public struct FolderItem: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public var name: String
    public var createdAt: Int64
    public var updatedAt: Int64
    public var notebookCount: Int

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case notebookCount = "notebook_count"
    }

    public init(id: String, name: String, createdAt: Int64 = 0, updatedAt: Int64 = 0, notebookCount: Int = 0) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.notebookCount = notebookCount
    }
}

public struct TagItem: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public var name: String
    public var notebookCount: Int?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case notebookCount = "notebook_count"
    }

    public init(id: String, name: String, notebookCount: Int? = nil) {
        self.id = id
        self.name = name
        self.notebookCount = notebookCount
    }
}

public struct PageSummary: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public var notebookId: String
    public var pageIndex: Int
    public var surfaceRaw: UInt8
    public var templateRaw: UInt8
    public var widthPoints: Float
    public var heightPoints: Float
    public var updatedAt: Int64
    public var pdfAssetId: String? = nil
    public var pdfPageIndex: Int? = nil
    public var rightMarginPoints: Float = 0

    var canvasWidthPoints: Float { widthPoints + rightMarginPoints }

    enum CodingKeys: String, CodingKey {
        case id
        case notebookId = "notebook_id"
        case pageIndex = "page_index"
        case surfaceRaw = "surface"
        case templateRaw = "template"
        case widthPoints = "width_pt"
        case heightPoints = "height_pt"
        case updatedAt = "updated_at"
        case pdfAssetId = "pdf_asset_id"
        case pdfPageIndex = "pdf_page_index"
        case rightMarginPoints = "right_margin_pt"
    }

    public var paperSurface: NotatorTokens.PaperSurface {
        get { NotatorTokens.PaperSurface(rawValue: surfaceRaw) ?? .warmAlabaster }
        set { surfaceRaw = newValue.rawValue }
    }

    public var template: NotatorTokens.PaperTemplate {
        get { NotatorTokens.PaperTemplate(rawValue: templateRaw) ?? .dotted }
        set { templateRaw = newValue.rawValue }
    }

    var isOriginalPDF: Bool {
        hasPDFBackground && paperSurface == .purePaper && template == .blank
    }

    public var hasPDFBackground: Bool {
        pdfAssetId != nil && pdfPageIndex != nil
    }

    public init(
        id: String,
        notebookId: String = "",
        pageIndex: Int = 0,
        paperSurface: NotatorTokens.PaperSurface = .warmAlabaster,
        template: NotatorTokens.PaperTemplate = .dotted,
        widthPoints: Float = 612,
        heightPoints: Float = 792,
        updatedAt: Int64 = 0,
        pdfAssetId: String? = nil,
        pdfPageIndex: Int? = nil
    ) {
        self.id = id
        self.notebookId = notebookId
        self.pageIndex = pageIndex
        self.surfaceRaw = paperSurface.rawValue
        self.templateRaw = template.rawValue
        self.widthPoints = widthPoints
        self.heightPoints = heightPoints
        self.updatedAt = updatedAt
        self.pdfAssetId = pdfAssetId
        self.pdfPageIndex = pdfPageIndex
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.notebookId = try c.decode(String.self, forKey: .notebookId)
        self.pageIndex = try c.decode(Int.self, forKey: .pageIndex)
        self.surfaceRaw = try c.decode(UInt8.self, forKey: .surfaceRaw)
        self.templateRaw = try c.decode(UInt8.self, forKey: .templateRaw)
        self.widthPoints = try c.decode(Float.self, forKey: .widthPoints)
        self.heightPoints = try c.decode(Float.self, forKey: .heightPoints)
        self.updatedAt = try c.decode(Int64.self, forKey: .updatedAt)
        self.pdfAssetId = try c.decodeIfPresent(String.self, forKey: .pdfAssetId)
        self.pdfPageIndex = try c.decodeIfPresent(Int.self, forKey: .pdfPageIndex)
        rightMarginPoints = try c.decodeIfPresent(Float.self, forKey: .rightMarginPoints) ?? 0
    }
}

public struct NotebookItem: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public var title: String
    public var folderId: String?
    public var isPinned: Bool
    public var createdAt: Int64
    public var updatedAt: Int64
    public var pageCount: Int
    public var firstPageId: String?
    public var firstPageSurfaceRaw: UInt8
    public var firstPageTemplateRaw: UInt8
    public var firstPageWidthPt: Float
    public var firstPageHeightPt: Float
    public var tags: [TagItem]

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case folderId = "folder_id"
        case isPinned = "is_pinned"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case pageCount = "page_count"
        case firstPageId = "first_page_id"
        case firstPageSurfaceRaw = "first_page_surface"
        case firstPageTemplateRaw = "first_page_template"
        case firstPageWidthPt = "first_page_width_pt"
        case firstPageHeightPt = "first_page_height_pt"
        case tags
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.title = try c.decode(String.self, forKey: .title)
        self.folderId = try c.decodeIfPresent(String.self, forKey: .folderId)
        self.isPinned = try c.decode(Bool.self, forKey: .isPinned)
        self.createdAt = try c.decode(Int64.self, forKey: .createdAt)
        self.updatedAt = try c.decode(Int64.self, forKey: .updatedAt)
        self.pageCount = try c.decode(Int.self, forKey: .pageCount)
        self.firstPageId = try c.decodeIfPresent(String.self, forKey: .firstPageId)
        self.firstPageSurfaceRaw = try c.decode(UInt8.self, forKey: .firstPageSurfaceRaw)
        self.firstPageTemplateRaw = try c.decode(UInt8.self, forKey: .firstPageTemplateRaw)
        self.firstPageWidthPt = try c.decodeIfPresent(Float.self, forKey: .firstPageWidthPt) ?? 612.0
        self.firstPageHeightPt = try c.decodeIfPresent(Float.self, forKey: .firstPageHeightPt) ?? 792.0
        self.tags = try c.decode([TagItem].self, forKey: .tags)
    }

    public var isFirstPageLandscape: Bool {
        firstPageWidthPt > firstPageHeightPt
    }

    public var coverSurface: NotatorTokens.PaperSurface {
        NotatorTokens.PaperSurface(rawValue: firstPageSurfaceRaw) ?? .warmAlabaster
    }

    public var coverTemplate: NotatorTokens.PaperTemplate {
        NotatorTokens.PaperTemplate(rawValue: firstPageTemplateRaw) ?? .dotted
    }

    public var updatedDate: Date {
        Date(timeIntervalSince1970: TimeInterval(updatedAt))
    }

    public var metadataSummary: String {
        let pageLabel = pageCount == 1 ? "1 page" : "\(pageCount) pages"
        let rel = updatedDate.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))
        return "\(pageLabel) · \(rel)"
    }
}

public struct NotebookDetail: Codable, Sendable {
    public let id: String
    public var title: String
    public var folderId: String?
    public var isPinned: Bool
    public var createdAt: Int64
    public var updatedAt: Int64
    public var pageCount: Int
    public var firstPageId: String?
    public var firstPageSurfaceRaw: UInt8
    public var firstPageTemplateRaw: UInt8
    public var firstPageWidthPt: Float
    public var firstPageHeightPt: Float
    public var tags: [TagItem]
    public var pages: [PageSummary]

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case folderId = "folder_id"
        case isPinned = "is_pinned"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case pageCount = "page_count"
        case firstPageId = "first_page_id"
        case firstPageSurfaceRaw = "first_page_surface"
        case firstPageTemplateRaw = "first_page_template"
        case firstPageWidthPt = "first_page_width_pt"
        case firstPageHeightPt = "first_page_height_pt"
        case tags
        case pages
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.title = try c.decode(String.self, forKey: .title)
        self.folderId = try c.decodeIfPresent(String.self, forKey: .folderId)
        self.isPinned = try c.decode(Bool.self, forKey: .isPinned)
        self.createdAt = try c.decode(Int64.self, forKey: .createdAt)
        self.updatedAt = try c.decode(Int64.self, forKey: .updatedAt)
        self.pageCount = try c.decode(Int.self, forKey: .pageCount)
        self.firstPageId = try c.decodeIfPresent(String.self, forKey: .firstPageId)
        self.firstPageSurfaceRaw = try c.decode(UInt8.self, forKey: .firstPageSurfaceRaw)
        self.firstPageTemplateRaw = try c.decode(UInt8.self, forKey: .firstPageTemplateRaw)
        self.firstPageWidthPt = try c.decodeIfPresent(Float.self, forKey: .firstPageWidthPt) ?? 612.0
        self.firstPageHeightPt = try c.decodeIfPresent(Float.self, forKey: .firstPageHeightPt) ?? 792.0
        self.tags = try c.decode([TagItem].self, forKey: .tags)
        self.pages = try c.decode([PageSummary].self, forKey: .pages)
    }
}

// MARK: - Vector PDF Export Payload (Matched to notator_page_export_strokes_json)

public struct ExportStrokePoint: Codable, Sendable {
    public let x: Float
    public let y: Float
    public let w: Float
}

public struct ExportStroke: Codable, Sendable {
    public let tool: UInt32
    public let r: Float
    public let g: Float
    public let b: Float
    public let a: Float
    public let widthPt: Float
    public let isHighlighter: Bool
    public let points: [ExportStrokePoint]

    enum CodingKeys: String, CodingKey {
        case tool, r, g, b, a
        case widthPt = "width_pt"
        case isHighlighter = "is_highlighter"
        case points
    }
}

public struct ExportPageData: Codable, Sendable {
    public let pageId: String
    public let widthPt: Float
    public let heightPt: Float
    public let surfaceRaw: UInt8
    public let templateRaw: UInt8
    public let strokes: [ExportStroke]
    public var pdfAssetId: String? = nil
    public var pdfPageIndex: Int? = nil
    public var rightMarginPoints: Float = 0

    enum CodingKeys: String, CodingKey {
        case pageId = "page_id"
        case widthPt = "width_pt"
        case heightPt = "height_pt"
        case surfaceRaw = "surface"
        case templateRaw = "template"
        case strokes
        case pdfAssetId = "pdf_asset_id"
        case pdfPageIndex = "pdf_page_index"
        case rightMarginPoints = "right_margin_pt"
    }

    public var paperSurface: NotatorTokens.PaperSurface {
        NotatorTokens.PaperSurface(rawValue: surfaceRaw) ?? .warmAlabaster
    }

    public var template: NotatorTokens.PaperTemplate {
        NotatorTokens.PaperTemplate(rawValue: templateRaw) ?? .dotted
    }

    public var hasPDFBackground: Bool {
        pdfAssetId != nil && pdfPageIndex != nil
    }

    public init(
        pageId: String,
        widthPt: Float,
        heightPt: Float,
        surfaceRaw: UInt8,
        templateRaw: UInt8,
        strokes: [ExportStroke],
        pdfAssetId: String? = nil,
        pdfPageIndex: Int? = nil
    ) {
        self.pageId = pageId
        self.widthPt = widthPt
        self.heightPt = heightPt
        self.surfaceRaw = surfaceRaw
        self.templateRaw = templateRaw
        self.strokes = strokes
        self.pdfAssetId = pdfAssetId
        self.pdfPageIndex = pdfPageIndex
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.pageId = try c.decode(String.self, forKey: .pageId)
        self.widthPt = try c.decode(Float.self, forKey: .widthPt)
        self.heightPt = try c.decode(Float.self, forKey: .heightPt)
        self.surfaceRaw = try c.decode(UInt8.self, forKey: .surfaceRaw)
        self.templateRaw = try c.decode(UInt8.self, forKey: .templateRaw)
        self.strokes = try c.decode([ExportStroke].self, forKey: .strokes)
        self.pdfAssetId = try c.decodeIfPresent(String.self, forKey: .pdfAssetId)
        self.pdfPageIndex = try c.decodeIfPresent(Int.self, forKey: .pdfPageIndex)
        rightMarginPoints = try c.decodeIfPresent(Float.self, forKey: .rightMarginPoints) ?? 0
    }
}

// MARK: - Viewport, Hover & Dissolve Animation State

/// 2D affine viewport camera mapping page points -> screen points.
public struct CanvasCamera: Equatable, Sendable {
    public var offset: CGPoint = .zero
    public var zoom: CGFloat = 1.0

    public static let minZoom: CGFloat = 0.5
    public static let maxZoom: CGFloat = 5.0

    public init(offset: CGPoint = .zero, zoom: CGFloat = 1.0) {
        self.offset = offset
        self.zoom = zoom
    }

    public func screenToPage(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: (point.x - offset.x) / zoom,
            y: (point.y - offset.y) / zoom
        )
    }

    public func pageToScreen(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: point.x * zoom + offset.x,
            y: point.y * zoom + offset.y
        )
    }

    public func visiblePageRect(viewSize: CGSize) -> CGRect {
        let topLeft = screenToPage(.zero)
        let bottomRight = screenToPage(CGPoint(x: viewSize.width, y: viewSize.height))
        return CGRect(
            x: topLeft.x,
            y: topLeft.y,
            width: bottomRight.x - topLeft.x,
            height: bottomRight.y - topLeft.y
        )
    }
}

/// Live 120Hz Apple Pencil hover state.
public struct PencilHoverState: Equatable, Sendable {
    public var isVisible: Bool = false
    public var viewPosition: CGPoint = .zero
    public var altitude: CGFloat = .pi / 2
    public var azimuth: CGFloat = 0
    public var rollAngle: CGFloat = 0
    public var zOffset: CGFloat = 0
    var isEraserContact = false

    public init() {}

    init(eraserContact: CGPoint) {
        isVisible = true
        viewPosition = eraserContact
        isEraserContact = true
    }
}

/// Snapshot of scribble-erased stroke vertices for the 140ms ease-out dissolve animation on lift.
public struct DissolvingVertices: Sendable {
    public let vertices: [NotatorInkVertex]
    public let startTime: CFTimeInterval
    public let duration: CFTimeInterval = 0.14

    public func progress(at now: CFTimeInterval) -> Float {
        let t = Float((now - startTime) / duration)
        return min(max(t, 0), 1)
    }
}

public extension NotatorRect {
    var isEmpty: Bool {
        max_x < min_x || max_y < min_y
    }

    var cgRect: CGRect {
        guard !isEmpty else { return .null }
        return CGRect(
            x: CGFloat(min_x),
            y: CGFloat(min_y),
            width: CGFloat(max_x - min_x),
            height: CGFloat(max_y - min_y)
        )
    }

    static func from(_ rect: CGRect) -> NotatorRect {
        guard !rect.isNull, !rect.isEmpty else {
            return NotatorRect(min_x: 0, min_y: 0, max_x: -1, max_y: -1)
        }
        return NotatorRect(
            min_x: Float(rect.minX),
            min_y: Float(rect.minY),
            max_x: Float(rect.maxX),
            max_y: Float(rect.maxY)
        )
    }
}
