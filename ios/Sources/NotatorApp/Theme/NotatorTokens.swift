import SwiftUI
import UIKit
import simd

/// Claude mobile/iPad-inspired warm minimal design system for Notator.
/// Every neutral carries warm yellow-brown undertones (never pure #000000 or cool gray).
public enum NotatorTokens {
    // MARK: - Adaptive Chrome Colors

    public static let surfaceDesk = adaptiveColor(light: 0xF2F0E8, dark: 0x141413)
    public static let surfaceSidebar = adaptiveColor(light: 0xFAF9F5, dark: 0x1F1E1B)
    public static let surfacePill = adaptiveColor(light: 0xFFFFFF, lightAlpha: 0.96, dark: 0x2B2A27, darkAlpha: 0.96)
    public static let surfacePillTint = surfacePill
    public static let surfacePopover = adaptiveColor(light: 0xFFFFFF, dark: 0x2B2A27)
    public static let surfaceControl = adaptiveColor(light: 0xEFECE4, dark: 0x353430)

    public static let borderHairline = adaptiveColor(light: 0xDEDCD1, dark: 0x3D3C38)
    public static let borderHairlineHighContrast = adaptiveColor(light: 0xB8B5A7, dark: 0x62605A)
    public static let borderSubtle = adaptiveColor(light: 0xE8E6DC, dark: 0x2E2D29)

    public static let inkPrimary = adaptiveColor(light: 0x141413, dark: 0xF5F4EE)
    public static let inkSecondary = adaptiveColor(light: 0x5E5D59, dark: 0xA8A69E)
    public static let inkMuted = adaptiveColor(light: 0x87867F, dark: 0x73716A)

    public static let accentPrimary = Color(hex: 0xD97757)
    public static let accentPressed = adaptiveColor(light: 0xC15F3C, dark: 0xE2886A)
    public static let accentText = adaptiveColor(light: 0xB85A3A, dark: 0xE48B6D)
    public static let accentSubtle = adaptiveColor(light: 0xF6E7DF, dark: 0x3B2922)

    public static let semanticDestructive = adaptiveColor(light: 0xC2413B, dark: 0xE56B64)
    public static let semanticSuccess = adaptiveColor(light: 0x5B7344, dark: 0x8FA874)
    public static let scrimModal = adaptiveColor(light: 0x141413, lightAlpha: 0.22, dark: 0x000000, darkAlpha: 0.48)

    public static let scribbleWashRGBA = SIMD4<Float>(0xD9 / 255.0, 0x77 / 255.0, 0x57 / 255.0, 0.35)

    // MARK: - Layout Metrics (Calibrated for 12.9-inch iPad Pro & Dynamic Layouts)

    public enum Layout {
        public static let sidebarWidth: CGFloat = 300
        public static let topPillHeight: CGFloat = 48
        public static let topPillRadius: CGFloat = 24
        public static let penDockHeight: CGFloat = 58
        public static let penDockRadius: CGFloat = 29
        public static let chromeInset: CGFloat = 16
        public static let minTouchTarget: CGFloat = 44
        public static let cardRadius: CGFloat = 12
        public static let popoverRadius: CGFloat = 20
        public static let popoverPadding: CGFloat = 20
        public static let menuRowHeight: CGFloat = 48
        public static let gridGutter: CGFloat = 16
        public static let hairlineWidth: CGFloat = 1.0
        public static let quickColorDotSize: CGFloat = 24
        public static let quickSizeDots: [CGFloat] = [5, 8.5, 13]
    }

    // MARK: - Typography (Native Dynamic Type — New York Serif + SF Pro)

    public enum Typography {
        public static let wordmark = Font.system(.title3, design: .serif).weight(.semibold)
        public static let libraryHeader = Font.system(.title2, design: .serif).weight(.semibold)
        public static let noteTitlePill = Font.system(.body, design: .serif).weight(.medium)
        public static let popoverHeader = Font.system(.callout, design: .default).weight(.semibold)
        public static let cardTitle = Font.system(.subheadline, design: .serif).weight(.medium)
        public static let sidebarSection = Font.system(.callout, design: .default).weight(.medium)
        public static let menuRow = Font.system(.subheadline, design: .default).weight(.medium)
        public static let controlLabel = Font.system(.subheadline, design: .default).weight(.medium)
        public static let numericReadout = Font.system(.subheadline, design: .default).weight(.medium).monospacedDigit()
        public static let sectionLabel = Font.system(.footnote, design: .default).weight(.medium)
        public static let metadata = Font.system(.footnote, design: .default).monospacedDigit()
        public static let tagPill = Font.system(.footnote, design: .default)
    }

    // MARK: - Perceptual Springs & Accessibility Motion (<260ms Snappy UI)

    public enum Motion {
        static let notebookOpen = 0.24
        static let notebookClose = 0.20
        static let notebookCurve = (CGPoint(x: 0.32, y: 0.72), CGPoint(x: 0, y: 1))

        /// Popover emergence & cross-morph glide (critically damped, zero overshoot).
        public static func popoverIn(reduceMotion: Bool) -> Animation {
            reduceMotion
                ? .easeOut(duration: 0.14)
                : .spring(duration: 0.20, bounce: 0.0)
        }

        /// Popover dismissal — snappier than entry.
        public static func popoverOut(reduceMotion: Bool) -> Animation {
            reduceMotion
                ? .easeOut(duration: 0.11)
                : .easeOut(duration: 0.14)
        }

        /// General chrome transitions (focus mode, sidebar split toggle).
        public static func standard(reduceMotion: Bool) -> Animation {
            reduceMotion
                ? .easeOut(duration: 0.16)
                : .spring(duration: 0.24, bounce: 0.0)
        }

        /// Active tool/swatch/segment liquid sliding indicator.
        public static func micro(reduceMotion: Bool) -> Animation {
            reduceMotion
                ? .easeOut(duration: 0.12)
                : .spring(duration: 0.18, bounce: 0.0)
        }

        /// Immediate pointer-down compression.
        public static func pressDown(reduceMotion: Bool) -> Animation {
            .easeOut(duration: 0.11)
        }

        /// Pointer-up release spring.
        public static func pressUp(reduceMotion: Bool) -> Animation {
            reduceMotion
                ? .easeOut(duration: 0.14)
                : .spring(duration: 0.20, bounce: 0.0)
        }

        /// Portrait interactive drawer settle.
        public static func drawer(reduceMotion: Bool) -> Animation {
            reduceMotion
                ? .easeOut(duration: 0.16)
                : .spring(duration: 0.28, bounce: 0.0)
        }

        /// Dock flick/reposition with velocity handoff.
        public static func dockSnap(reduceMotion: Bool) -> Animation {
            reduceMotion
                ? .easeOut(duration: 0.16)
                : .spring(duration: 0.30, bounce: 0.18)
        }

        /// Pencil Pro squeeze mini-palette emergence.
        public static func squeezePalette(reduceMotion: Bool) -> Animation {
            reduceMotion
                ? .easeOut(duration: 0.13)
                : .spring(duration: 0.20, bounce: 0.06)
        }

        /// Hold-to-snap shape morph.
        public static func shapeSnap(reduceMotion: Bool) -> Animation {
            reduceMotion
                ? .easeOut(duration: 0.14)
                : .spring(duration: 0.20, bounce: 0.0)
        }

        /// Apple exponential momentum projection from WWDC Designing Fluid Interfaces.
        public static func project(velocity: CGFloat, decelerationRate: CGFloat = 0.998) -> CGFloat {
            (velocity / 1000.0) * decelerationRate / (1.0 - decelerationRate)
        }

        /// Apple UIScrollView rubber-band resistance past drag boundaries.
        public static func rubberband(offset: CGFloat, dimension: CGFloat, c: CGFloat = 0.55) -> CGFloat {
            guard dimension > 0 else { return 0 }
            return (offset * dimension * c) / (dimension + c * abs(offset))
        }
    }

    // MARK: - Paper Surfaces

    public enum PaperSurface: UInt8, CaseIterable, Identifiable, Codable, Sendable {
        case warmAlabaster = 0
        case purePaper = 1
        case sepia = 2
        case warmCharcoalDark = 3

        public var id: UInt8 { rawValue }

        public var displayName: String {
            switch self {
            case .warmAlabaster: "Warm Alabaster"
            case .purePaper: "Pure Paper"
            case .sepia: "Sepia"
            case .warmCharcoalDark: "Warm Charcoal"
            }
        }

        public var shortName: String {
            switch self {
            case .warmAlabaster: "Alabaster"
            case .purePaper: "Pure"
            case .sepia: "Sepia"
            case .warmCharcoalDark: "Charcoal"
            }
        }

        public var isDark: Bool {
            self == .warmCharcoalDark
        }

        public var fillHex: UInt32 {
            switch self {
            case .warmAlabaster: 0xFAF9F5
            case .purePaper: 0xFFFFFF
            case .sepia: 0xF2EAD9
            case .warmCharcoalDark: 0x1F1E1B
            }
        }

        public var ruleHex: UInt32 {
            switch self {
            case .warmAlabaster: 0xE5E3D8
            case .purePaper: 0xEBEBE8
            case .sepia: 0xDDD1BA
            case .warmCharcoalDark: 0x32312D
            }
        }

        public var marginHex: UInt32 {
            switch self {
            case .warmAlabaster: 0xE4C5BA
            case .purePaper: 0xECCBC0
            case .sepia: 0xD6B39F
            case .warmCharcoalDark: 0x5A3B31
            }
        }

        public var fillColor: Color { Color(hex: fillHex) }
        public var ruleColor: Color { Color(hex: ruleHex) }
        public var marginColor: Color { Color(hex: marginHex) }

        public var fillRGBA: SIMD4<Float> { Color.rgbaFloat(hex: fillHex) }
        public var ruleRGBA: SIMD4<Float> { Color.rgbaFloat(hex: ruleHex) }
        public var marginRGBA: SIMD4<Float> { Color.rgbaFloat(hex: marginHex) }

        public var fillUIColor: UIColor { UIColor(hex: fillHex) }
        public var ruleUIColor: UIColor { UIColor(hex: ruleHex) }
        public var marginUIColor: UIColor { UIColor(hex: marginHex) }
    }

    /// Symmetrically adapts neutral Obsidian Ink <-> Warm Ivory when paper surface polarity flips.
    /// Matches `ink_stroke_frag` in `InkShaders.swift` so Canvas, Thumbnails, and PDFs stay in lockstep.
    public static func adaptInkRGB(
        r: Float,
        g: Float,
        b: Float,
        paperIsDark: Bool
    ) -> (r: Float, g: Float, b: Float) {
        let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let chroma = max(r, max(g, b)) - min(r, min(g, b))
        if paperIsDark && luma < 0.25 && chroma < 0.08 {
            return (0.949, 0.941, 0.910) // Warm Ivory (#F2F0E8)
        }
        if !paperIsDark && luma > 0.85 && chroma < 0.08 {
            return (0.102, 0.098, 0.094) // Obsidian Ink (#1A1918)
        }
        return (r, g, b)
    }

    // MARK: - Paper Templates

    public enum PaperTemplate: UInt8, CaseIterable, Identifiable, Codable, Sendable {
        case blank = 0
        case dotted = 1
        case ruledNarrow = 2
        case ruledStandard = 3
        case grid = 4
        case cornell = 5

        public var id: UInt8 { rawValue }

        public var displayName: String {
            switch self {
            case .blank: "Blank"
            case .dotted: "Dotted"
            case .ruledNarrow: "Narrow"
            case .ruledStandard: "Ruled"
            case .grid: "Grid"
            case .cornell: "Cornell"
            }
        }

        public var symbolName: String {
            switch self {
            case .blank: "doc"
            case .dotted: "circle.grid.3x3"
            case .ruledNarrow: "line.3.horizontal"
            case .ruledStandard: "text.justify.left"
            case .grid: "grid"
            case .cornell: "rectangle.split.2x1"
            }
        }

        /// Spacing in PDF/canvas points (1 mm ≈ 2.83465 pt).
        public var spacingPoints: Float {
            switch self {
            case .blank: 0
            case .dotted: 14.173 // 5 mm
            case .ruledNarrow: 18.425 // 6.5 mm
            case .ruledStandard: 22.677 // 8 mm
            case .grid: 14.173 // 5 mm
            case .cornell: 22.677 // 8 mm body rules
            }
        }
    }

    // MARK: - Curated Ink Swatches (Auto-Adapting Light <-> Dark Paper)

    public struct InkSwatch: Identifiable, Hashable, Codable, Sendable {
        public let id: String
        public let name: String
        public let lightPaperHex: UInt32
        public let darkPaperHex: UInt32

        public init(id: String, name: String, lightPaperHex: UInt32, darkPaperHex: UInt32) {
            self.id = id
            self.name = name
            self.lightPaperHex = lightPaperHex
            self.darkPaperHex = darkPaperHex
        }

        public func resolvedHex(for surface: PaperSurface) -> UInt32 {
            surface.isDark ? darkPaperHex : lightPaperHex
        }

        public func color(for surface: PaperSurface) -> Color {
            Color(hex: resolvedHex(for: surface))
        }

        public func rgbaFloat(for surface: PaperSurface, alpha: Float = 1.0) -> SIMD4<Float> {
            Color.rgbaFloat(hex: resolvedHex(for: surface), alpha: alpha)
        }

        public func packedRGBA8(for surface: PaperSurface, alpha: UInt8 = 0xFF) -> UInt32 {
            let hex = resolvedHex(for: surface)
            return (hex << 8) | UInt32(alpha)
        }
    }

    /// 8 Claude-harmonized ink swatches. #1-#3 are the default quick dots on the pen dock.
    public static let inkSwatches: [InkSwatch] = [
        InkSwatch(id: "obsidian", name: "Obsidian Ink", lightPaperHex: 0x1A1918, darkPaperHex: 0xF2F0E8),
        InkSwatch(id: "terracotta", name: "Terracotta", lightPaperHex: 0xC96442, darkPaperHex: 0xE38566),
        InkSwatch(id: "slate-blue", name: "Slate Blue", lightPaperHex: 0x3B6FA0, darkPaperHex: 0x79AAD8),
        InkSwatch(id: "moss-olive", name: "Moss Olive", lightPaperHex: 0x5B7344, darkPaperHex: 0x8FA874),
        InkSwatch(id: "plum-fig", name: "Plum Fig", lightPaperHex: 0x9E4A68, darkPaperHex: 0xD17A99),
        InkSwatch(id: "ochre-amber", name: "Ochre Amber", lightPaperHex: 0xB87A1E, darkPaperHex: 0xE0A84B),
        InkSwatch(id: "warm-graphite", name: "Warm Graphite", lightPaperHex: 0x63625C, darkPaperHex: 0xA6A49B),
        InkSwatch(id: "crimson-brick", name: "Crimson Brick", lightPaperHex: 0xB83B3B, darkPaperHex: 0xE36B6B),
    ]

    /// 5 Highlighter presets (multiply/behind-ink blend at 32% light / 26% dark).
    public static let highlighterSwatches: [InkSwatch] = [
        InkSwatch(id: "warm-sun", name: "Warm Sun", lightPaperHex: 0xF4D35E, darkPaperHex: 0xF4D35E),
        InkSwatch(id: "apricot-blush", name: "Apricot Blush", lightPaperHex: 0xF0A586, darkPaperHex: 0xF0A586),
        InkSwatch(id: "sage-mist", name: "Sage Mist", lightPaperHex: 0xA6C49F, darkPaperHex: 0xA6C49F),
        InkSwatch(id: "sky-wash", name: "Sky Wash", lightPaperHex: 0x8BBCE5, darkPaperHex: 0x8BBCE5),
        InkSwatch(id: "rose-fog", name: "Rose Fog", lightPaperHex: 0xDF9BB4, darkPaperHex: 0xDF9BB4),
    ]

    public static func highlighterAlpha(for surface: PaperSurface) -> Float {
        surface.isDark ? 0.26 : 0.32
    }

    // MARK: - Helpers

    private static func adaptiveColor(
        light: UInt32,
        lightAlpha: CGFloat = 1.0,
        dark: UInt32,
        darkAlpha: CGFloat = 1.0
    ) -> Color {
        Color(uiColor: UIColor { traits in
            if traits.userInterfaceStyle == .dark {
                return UIColor(hex: dark, alpha: darkAlpha)
            }
            return UIColor(hex: light, alpha: lightAlpha)
        })
    }
}

// MARK: - Color / UIColor Hex Extensions

public extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }

    static func rgbaFloat(hex: UInt32, alpha: Float = 1.0) -> SIMD4<Float> {
        let r = Float((hex >> 16) & 0xFF) / 255.0
        let g = Float((hex >> 8) & 0xFF) / 255.0
        let b = Float(hex & 0xFF) / 255.0
        return SIMD4<Float>(r, g, b, alpha)
    }

    static func fromPackedRGBA8(_ packed: UInt32) -> Color {
        let r = Double((packed >> 24) & 0xFF) / 255.0
        let g = Double((packed >> 16) & 0xFF) / 255.0
        let b = Double((packed >> 8) & 0xFF) / 255.0
        let a = Double(packed & 0xFF) / 255.0
        return Color(.sRGB, red: r, green: g, blue: b, opacity: a)
    }
}

public extension UIColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1.0) {
        let r = CGFloat((hex >> 16) & 0xFF) / 255.0
        let g = CGFloat((hex >> 8) & 0xFF) / 255.0
        let b = CGFloat(hex & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b, alpha: alpha)
    }

    convenience init(packedRGBA8: UInt32) {
        let r = CGFloat((packedRGBA8 >> 24) & 0xFF) / 255.0
        let g = CGFloat((packedRGBA8 >> 16) & 0xFF) / 255.0
        let b = CGFloat((packedRGBA8 >> 8) & 0xFF) / 255.0
        let a = CGFloat(packedRGBA8 & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b, alpha: a)
    }

    var packedRGBA8: UInt32 {
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        getRed(&r, green: &g, blue: &b, alpha: &a)
        let ri = UInt32(max(0, min(255, Int(round(r * 255)))))
        let gi = UInt32(max(0, min(255, Int(round(g * 255)))))
        let bi = UInt32(max(0, min(255, Int(round(b * 255)))))
        let ai = UInt32(max(0, min(255, Int(round(a * 255)))))
        return (ri << 24) | (gi << 16) | (bi << 8) | ai
    }
}

// MARK: - Origin-Anchored Popover Preference System

public enum PopoverAnchorID: Hashable, Sendable {
    case tool(ToolKind)
    case colorSlot(Int)
    case sizeSlot(Int)
    case pagePill
    case overflowMenu
    case newNoteButton
}

public struct PopoverAnchorPreferenceKey: PreferenceKey {
    public static let defaultValue: [PopoverAnchorID: Anchor<CGRect>] = [:]

    public static func reduce(
        value: inout [PopoverAnchorID: Anchor<CGRect>],
        nextValue: () -> [PopoverAnchorID: Anchor<CGRect>]
    ) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

// MARK: - Pill & Popover Surface Modifiers (Zero-Blur High-Opacity Claude Chrome for 120Hz Metal)

public struct FloatingPillModifier: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    var cornerRadius: CGFloat

    public init(cornerRadius: CGFloat = NotatorTokens.Layout.topPillRadius) {
        self.cornerRadius = cornerRadius
    }

    public func body(content: Content) -> some View {
        content
            .background {
                let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                // High-opacity warm Claude surface avoids live CABackdropLayer Gaussian blur passes
                // over the 120Hz CAMetalLayer while preserving refined depth and contrast.
                shape.fill(reduceTransparency ? NotatorTokens.surfaceSidebar : NotatorTokens.surfacePill)
            }
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        contrast == .increased
                            ? NotatorTokens.borderHairlineHighContrast
                            : NotatorTokens.borderHairline,
                        lineWidth: contrast == .increased ? 1.5 : NotatorTokens.Layout.hairlineWidth
                    )
            }
            .shadow(color: Color.black.opacity(0.08), radius: 10, x: 0, y: 3)
    }
}

public struct SolidPopoverSurfaceModifier: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast
    var cornerRadius: CGFloat

    public init(cornerRadius: CGFloat = NotatorTokens.Layout.popoverRadius) {
        self.cornerRadius = cornerRadius
    }

    public func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(NotatorTokens.surfacePopover)
            )
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        contrast == .increased
                            ? NotatorTokens.borderHairlineHighContrast
                            : NotatorTokens.borderHairline,
                        lineWidth: contrast == .increased ? 1.5 : NotatorTokens.Layout.hairlineWidth
                    )
            }
            .shadow(color: Color.black.opacity(0.14), radius: 18, x: 0, y: 8)
    }
}

public extension View {
    func floatingPillSurface(cornerRadius: CGFloat = NotatorTokens.Layout.topPillRadius) -> some View {
        modifier(FloatingPillModifier(cornerRadius: cornerRadius))
    }

    func solidPopoverSurface(cornerRadius: CGFloat = NotatorTokens.Layout.popoverRadius) -> some View {
        modifier(SolidPopoverSurfaceModifier(cornerRadius: cornerRadius))
    }

    func popoverAnchor(_ id: PopoverAnchorID) -> some View {
        anchorPreference(key: PopoverAnchorPreferenceKey.self, value: .bounds) { [id: $0] }
    }
}
