import SwiftUI
import UIKit

// MARK: - Tactile Pointer-Down Button Styles

/// Immediate pointer-down compression (`scale(0.96)` in 110ms ease-out) with snappy spring release.
public struct NotatorPressButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var scale: CGFloat

    public init(scale: CGFloat = 0.96) {
        self.scale = scale
    }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(reduceMotion ? 1.0 : (configuration.isPressed ? scale : 1.0))
            .opacity(configuration.isPressed ? 0.86 : 1.0)
            .animation(
                configuration.isPressed
                    ? NotatorTokens.Motion.pressDown(reduceMotion: reduceMotion)
                    : NotatorTokens.Motion.pressUp(reduceMotion: reduceMotion),
                value: configuration.isPressed
            )
    }
}

/// Full-width row press highlight wash with subtle `scale(0.985)` compression.
public struct NotatorRowPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var isDestructive: Bool
    var cornerRadius: CGFloat

    public init(isDestructive: Bool = false, cornerRadius: CGFloat = 12) {
        self.isDestructive = isDestructive
        self.cornerRadius = cornerRadius
    }

    public func makeBody(configuration: Configuration) -> some View {
        let washColor: Color = if configuration.isPressed {
            isDestructive
                ? NotatorTokens.semanticDestructive.opacity(0.12)
                : NotatorTokens.surfaceControl
        } else {
            .clear
        }

        configuration.label
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(washColor)
            )
            .scaleEffect(reduceMotion ? 1.0 : (configuration.isPressed ? 0.985 : 1.0))
            .animation(
                configuration.isPressed
                    ? NotatorTokens.Motion.pressDown(reduceMotion: reduceMotion)
                    : NotatorTokens.Motion.pressUp(reduceMotion: reduceMotion),
                value: configuration.isPressed
            )
    }
}

struct ToolSelectionOutline<Outline: InsettableShape>: View {
    let shape: Outline

    var body: some View {
        shape.strokeBorder(NotatorTokens.toolSelectionEdge, lineWidth: 4)
            .overlay {
                shape.inset(by: 1).strokeBorder(.white, lineWidth: 2)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

// MARK: - Claude-Style Liquid Segmented Control

/// Custom 42pt warm pill segmented control with `@Namespace` `matchedGeometryEffect` sliding thumb.
public struct NotatorSegmentedControl<Option: Hashable & Identifiable>: View {
    let options: [Option]
    @Binding var selection: Option
    let title: (Option) -> String
    let showsToolSelectionOutline: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var segmentNamespace

    public init(
        options: [Option],
        selection: Binding<Option>,
        title: @escaping (Option) -> String,
        showsToolSelectionOutline: Bool = false
    ) {
        self.options = options
        self._selection = selection
        self.title = title
        self.showsToolSelectionOutline = showsToolSelectionOutline
    }

    public var body: some View {
        HStack(spacing: 3) {
            ForEach(options) { option in
                let isSelected = option == selection
                Button {
                    withAnimation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion)) {
                        selection = option
                    }
                } label: {
                    Text(title(option))
                        .font(options.count >= 4 ? NotatorTokens.Typography.sectionLabel : NotatorTokens.Typography.menuRow)
                        .foregroundStyle(isSelected ? NotatorTokens.inkPrimary : NotatorTokens.inkSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                        .padding(.horizontal, 4)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: showsToolSelectionOutline ? 44 : 36)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(NotatorTokens.surfacePopover)
                                    .overlay {
                                        if showsToolSelectionOutline {
                                            ToolSelectionOutline(shape: RoundedRectangle(cornerRadius: 9))
                                        } else {
                                            RoundedRectangle(cornerRadius: 9)
                                                .strokeBorder(NotatorTokens.borderHairline.opacity(0.6), lineWidth: 1)
                                        }
                                    }
                                    .shadow(color: Color.black.opacity(0.06), radius: 4, x: 0, y: 1)
                                    .modifier(OptionalMatchedGeometry(
                                        id: "segmentThumb",
                                        namespace: segmentNamespace,
                                        enabled: !reduceMotion
                                    ))
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(NotatorPressButtonStyle(scale: 0.98))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(3)
        .frame(height: showsToolSelectionOutline ? nil : 42)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(NotatorTokens.surfaceControl)
        )
    }
}

// MARK: - Direct-Manipulation Fluid Slider (1:1 Touch Scrubbing)

/// Generous 40pt touch-target slider with 8pt warm rail, terracotta fill, 22pt thumb that
/// scales `1.08×` while scrubbing, 1:1 `DragGesture(minimumDistance: 0)` tracking, and bound detents.
public struct NotatorFluidSlider: View {
    @Binding var value: Float
    let range: ClosedRange<Float>
    var onEditingEnded: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDragging: Bool = false
    @State private var hitBoundary: Int = 0 // -1 min, +1 max, 0 middle

    private let thumbDiameter: CGFloat = 22
    private let trackHeight: CGFloat = 8

    public init(
        value: Binding<Float>,
        in range: ClosedRange<Float>,
        onEditingEnded: (() -> Void)? = nil
    ) {
        self._value = value
        self.range = range
        self.onEditingEnded = onEditingEnded
    }

    private var fraction: CGFloat {
        let span = max(range.upperBound - range.lowerBound, 0.0001)
        return CGFloat(min(max((value - range.lowerBound) / span, 0), 1))
    }

    public var body: some View {
        GeometryReader { geo in
            let usableWidth = max(geo.size.width - thumbDiameter, 1)
            let thumbCenterX = thumbDiameter * 0.5 + fraction * usableWidth
            let fillWidth = max(trackHeight, thumbCenterX)

            ZStack(alignment: .leading) {
                // Rail
                Capsule()
                    .fill(NotatorTokens.surfaceControl)
                    .frame(height: trackHeight)

                // Filled Terracotta Bar
                Capsule()
                    .fill(NotatorTokens.accentPrimary)
                    .frame(width: min(fillWidth, geo.size.width), height: trackHeight)

                // Tactile Thumb
                Circle()
                    .fill(NotatorTokens.surfacePopover)
                    .frame(width: thumbDiameter, height: thumbDiameter)
                    .overlay(
                        Circle()
                            .strokeBorder(
                                isDragging ? NotatorTokens.accentPrimary : NotatorTokens.borderHairline,
                                lineWidth: isDragging ? 2 : 1.25
                            )
                    )
                    .shadow(color: Color.black.opacity(isDragging ? 0.16 : 0.10), radius: isDragging ? 6 : 3, x: 0, y: 2)
                    .scaleEffect(reduceMotion ? 1.0 : (isDragging ? 1.08 : 1.0))
                    .position(x: thumbCenterX, y: geo.size.height * 0.5)
                    .animation(NotatorTokens.Motion.pressDown(reduceMotion: reduceMotion), value: isDragging)
            }
            .frame(height: 40)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        if !isDragging {
                            isDragging = true
                        }
                        let rawFrac = (gesture.location.x - thumbDiameter * 0.5) / usableWidth
                        let clamped = min(max(rawFrac, 0), 1)
                        let nextVal = range.lowerBound + Float(clamped) * (range.upperBound - range.lowerBound)
                        value = nextVal

                        let nextBound: Int = clamped <= 0.001 ? -1 : (clamped >= 0.999 ? 1 : 0)
                        if nextBound != 0 && nextBound != hitBoundary {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.45)
                        }
                        hitBoundary = nextBound
                    }
                    .onEnded { _ in
                        isDragging = false
                        hitBoundary = 0
                        onEditingEnded?()
                    }
            )
        }
        .frame(height: 40)
        .accessibilityElement()
        .accessibilityValue(String(format: "%.0f%%", Double(fraction * 100)))
        .accessibilityAdjustableAction { direction in
            let step = (range.upperBound - range.lowerBound) * 0.05
            switch direction {
            case .increment:
                value = min(range.upperBound, value + step)
            case .decrement:
                value = max(range.lowerBound, value - step)
            @unknown default:
                break
            }
            onEditingEnded?()
        }
    }
}

// MARK: - Optional Matched Geometry Helper (Respects Reduce Motion)

struct OptionalMatchedGeometry<ID: Hashable>: ViewModifier {
    let id: ID
    let namespace: Namespace.ID
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.matchedGeometryEffect(id: id, in: namespace)
        } else {
            content
        }
    }
}
