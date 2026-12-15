import SwiftUI
import UIKit

// MARK: - Tactile Pointer-Down Button Styles

public struct NotatorPressButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var scale: CGFloat

    public init(scale: CGFloat = 0.97) {
        self.scale = scale
    }

    public func makeBody(configuration: Configuration) -> some View {
        let feedback = configuration.isPressed
            ? NotatorTokens.Motion.pressDown(reduceMotion: reduceMotion)
            : NotatorTokens.Motion.pressUp(reduceMotion: reduceMotion)
        return configuration.label
            .animation(feedback) { label in
                label
                    .scaleEffect(configuration.isPressed && !reduceMotion ? scale : 1)
                    .opacity(configuration.isPressed ? (reduceMotion ? 0.76 : 0.88) : 1)
            }
    }
}

/// Keep the row label and trailing value stationary under the finger.
public struct NotatorRowPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var isDestructive: Bool
    var cornerRadius: CGFloat

    public init(isDestructive: Bool = false, cornerRadius: CGFloat = 12) {
        self.isDestructive = isDestructive
        self.cornerRadius = cornerRadius
    }

    public func makeBody(configuration: Configuration) -> some View {
        let tint = isDestructive ? NotatorTokens.semanticDestructive : NotatorTokens.inkPrimary
        return configuration.label
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(tint.opacity(isDestructive ? 0.12 : 0.075))
                    .opacity(configuration.isPressed ? 1 : 0)
                    .allowsHitTesting(false)
                    .animation(configuration.isPressed
                        ? NotatorTokens.Motion.pressDown(reduceMotion: reduceMotion)
                        : NotatorTokens.Motion.pressUp(reduceMotion: reduceMotion),
                        value: configuration.isPressed)
            }
    }
}

// MARK: - Claude-Style Liquid Segmented Control

/// Custom 44pt warm pill segmented control with `@Namespace` `matchedGeometryEffect` sliding thumb.
public struct NotatorSegmentedControl<Option: Hashable & Identifiable>: View {
    let options: [Option]
    @Binding var selection: Option
    let title: (Option) -> String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var segmentNamespace

    public init(
        options: [Option],
        selection: Binding<Option>,
        title: @escaping (Option) -> String
    ) {
        self.options = options
        self._selection = selection
        self.title = title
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
                        .frame(height: 44)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(NotatorTokens.surfacePopover)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .strokeBorder(NotatorTokens.borderHairline.opacity(0.6), lineWidth: 1)
                                    )
                                    .shadow(color: Color.black.opacity(0.06), radius: 4, x: 0, y: 1)
                                    .modifier(OptionalMatchedGeometry(
                                        id: "segmentThumb",
                                        namespace: segmentNamespace,
                                        enabled: !reduceMotion
                                    ))
                                    .padding(.vertical, 3)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(NotatorPressButtonStyle(scale: 0.98))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(.horizontal, 3)
        .frame(height: 44)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(NotatorTokens.surfaceControl)
        )
    }
}

// MARK: - Direct-Manipulation Fluid Slider (1:1 Touch Scrubbing)

/// Generous 44pt touch-target slider with 8pt warm rail, terracotta fill, 22pt thumb that
/// scales `1.08×` while scrubbing, 1:1 `DragGesture(minimumDistance: 0)` tracking, and bound detents.
public struct NotatorFluidSlider: View {
    @Binding var value: Float
    let range: ClosedRange<Float>
    var marker: Color?
    var paper: Color?
    var onEditingEnded: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Resets when the system cancels the touch, such as when a popover scrolls instead.
    @GestureState private var isDragging = false
    /// Distance from the thumb center to the finger. Nil between drags.
    @State private var grabOffset: CGFloat?
    @State private var hitBoundary: Int = 0 // -1 min, +1 max, 0 middle

    private let thumbDiameter: CGFloat = 22
    private let trackHeight: CGFloat = 8

    public init(
        value: Binding<Float>,
        in range: ClosedRange<Float>,
        marker: Color? = nil,
        paper: Color? = nil,
        onEditingEnded: (() -> Void)? = nil
    ) {
        self._value = value
        self.range = range
        self.marker = marker
        self.paper = paper
        self.onEditingEnded = onEditingEnded
    }

    private var fraction: CGFloat {
        let span = max(range.upperBound - range.lowerBound, 0.0001)
        return CGFloat(min(max((value - range.lowerBound) / span, 0), 1))
    }

    private func boundary(at fraction: CGFloat) -> Int {
        fraction <= 0.001 ? -1 : (fraction >= 0.999 ? 1 : 0)
    }

    /// Runs once per drag, whether the touch lifted or was cancelled.
    private func endDrag() {
        guard grabOffset != nil else { return }
        grabOffset = nil
        hitBoundary = 0
        onEditingEnded?()
    }

    public var body: some View {
        GeometryReader { geo in
            let usableWidth = max(geo.size.width - thumbDiameter, 1)
            let thumbCenterX = thumbDiameter * 0.5 + fraction * usableWidth
            let fillWidth = max(trackHeight, thumbCenterX)

            ZStack(alignment: .leading) {
                if let marker, let paper {
                    // Keep a ruled line under the ink to make small changes in opacity visible.
                    Capsule()
                        .fill(paper)
                        .frame(height: 26)
                        .overlay {
                            Rectangle().fill(Color.gray.opacity(0.6)).frame(height: 1)
                            Capsule().fill(marker.opacity(Double(value))).frame(height: 16)
                        }
                        .overlay(Capsule().strokeBorder(NotatorTokens.borderHairline))
                } else {
                    Capsule()
                        .fill(NotatorTokens.surfaceControl)
                        .frame(height: trackHeight)
                    Capsule()
                        .fill(NotatorTokens.accentPrimary)
                        .frame(width: min(fillWidth, geo.size.width), height: trackHeight)
                }

                // A pale thumb stays visible against the dark inactive track.
                Circle()
                    .fill(Color.white)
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
                    .animation(NotatorTokens.Motion.pressDown(reduceMotion: reduceMotion), value: isDragging)
                    // Animate the pressed look only, so the thumb's position stays with the finger.
                    .geometryGroup()
                    .position(x: thumbCenterX, y: geo.size.height * 0.5)
            }
            .frame(height: 44)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isDragging) { _, active, _ in active = true }
                    .onChanged { gesture in
                        let offset: CGFloat
                        if let grabOffset {
                            offset = grabOffset
                        } else {
                            // Grabbing the thumb keeps its value. Touching the rail jumps to the finger.
                            let distance = gesture.startLocation.x - thumbCenterX
                            offset = abs(distance) <= thumbDiameter ? distance : 0
                            grabOffset = offset
                            hitBoundary = boundary(at: fraction)
                        }
                        let rawFrac = (gesture.location.x - offset - thumbDiameter * 0.5) / usableWidth
                        let clamped = min(max(rawFrac, 0), 1)
                        let nextVal = range.lowerBound + Float(clamped) * (range.upperBound - range.lowerBound)
                        value = nextVal

                        let nextBound = boundary(at: clamped)
                        if nextBound != 0 && nextBound != hitBoundary {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.45)
                        }
                        hitBoundary = nextBound
                    }
                    .onEnded { _ in endDrag() }
            )
            .onChange(of: isDragging) { _, dragging in
                if !dragging { endDrag() }
            }
        }
        .frame(height: 44)
        .accessibilityElement()
        .accessibilityValue(String(format: "%.0f%%", marker == nil ? Double(fraction * 100) : Double(value * 100)))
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
