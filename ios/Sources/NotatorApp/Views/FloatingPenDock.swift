import SwiftUI
import UIKit

struct MovablePenDock: View {
    let store: NotatorStore
    let dock: FloatingPenDock
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var drag: DragGesture.Value?

    var body: some View {
        let preview = drag.map { dock.placement.drag(from: $0.startLocation, to: $0.location) }
        let moving = preview?.landing ?? dock.placement
        ZStack {
            if drag != nil && moving.edge != .floating {
                Capsule()
                    .fill(NotatorTokens.accentSubtle)
                    .overlay(Capsule().strokeBorder(NotatorTokens.accentPrimary, lineWidth: 1.5))
                    .frame(width: moving.size.width, height: moving.size.height)
                    .position(moving.center)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .transition(.opacity)
            }
            FloatingPenDock(store: store, placement: moving)
                .scaleEffect(drag == nil || reduceMotion ? 1 : 0.97)
                .highPriorityGesture(reposition)
                .position(preview?.center ?? moving.center)
                .accessibilityElement(children: .contain)
                .accessibilityActions {
                    ForEach(DockEdge.allCases, id: \.self) { edge in
                        Button(edge == .floating ? "Float toolbar" : "Dock at \(edge.rawValue)") {
                            store.activePopover = .none
                            store.dockEdge = edge
                        }
                    }
                }
        }
        .animation(reduceMotion ? nil : NotatorTokens.Motion.dockSnap(reduceMotion: false), value: moving.edge)
        .animation(reduceMotion ? nil : NotatorTokens.Motion.dockSnap(reduceMotion: false), value: drag == nil)
    }

    private var reposition: some Gesture {
        // Contacts inside the slop stay taps or eraser holds, even when a quick tap slides.
        DragGesture(minimumDistance: EraserDockTarget.contactSlop, coordinateSpace: .named("NotatorChrome"))
            .updating($drag) { value, state, transaction in
                guard !store.isUsingTemporaryEraser else { return }
                transaction.animation = nil
                state = value
            }
            .onChanged { _ in
                guard !store.isUsingTemporaryEraser else { return }
                if store.activePopover != .none { store.activePopover = .none }
            }
            .onEnded { value in
                guard !store.isUsingTemporaryEraser else { return }
                let landing = dock.placement.drag(from: value.startLocation, to: value.location).landing
                if landing.edge == .floating { store.floatingDock = landing.fraction(for: landing.center) }
                store.dockEdge = landing.edge
            }
    }
}

struct FloatingPenDock: View {
    @Bindable var store: NotatorStore
    let placement: DockPlacement
    var edge: DockEdge { placement.edge }
    var stripReserved: CGFloat { placement.strip }
    private var showsPresets: Bool { placement.showsPresets }
    private var showsDividers: Bool { placement.showsDividers }
    private var spacing: CGFloat { placement.spacing }
    private var endPadding: CGFloat { placement.endPadding }

    init(store: NotatorStore, containerSize: CGSize) {
        let strip = WritingStripState.reservedBottomHeight(
            for: containerSize, isVisible: store.isWritingStripVisible && store.activePage != nil
        )
        self.init(store: store, placement: DockPlacement(
            container: containerSize, strip: strip, preferred: store.dockEdge, fraction: store.floatingDock,
            shortcuts: store.toolSettings.penPresets.count(where: { $0.onToolbar == true })
        ))
    }

    init(store: NotatorStore, placement: DockPlacement) {
        self.store = store
        self.placement = placement
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Namespace private var dockNamespace
    @State private var isEraserPressed = false

    private var isHorizontal: Bool { edge.isHorizontal }
    private var currentSurface: NotatorTokens.PaperSurface {
        store.activePage?.paperSurface ?? .warmAlabaster
    }

    var body: some View {
        let layout: AnyLayout = isHorizontal
            ? AnyLayout(HStackLayout(spacing: spacing))
            : AnyLayout(VStackLayout(spacing: spacing))

        layout {
            dockItems
        }
        .padding(isHorizontal ? .horizontal : .vertical, endPadding)
        .frame(
            width: isHorizontal ? nil : NotatorTokens.Layout.penDockHeight,
            height: isHorizontal ? NotatorTokens.Layout.penDockHeight : nil
        )
        .floatingPillSurface(cornerRadius: NotatorTokens.Layout.penDockRadius)
        .overlay(alignment: isHorizontal ? .top : .leading) {
            Capsule()
                .fill(NotatorTokens.borderHairlineHighContrast)
                .frame(width: isHorizontal ? 28 : 3, height: isHorizontal ? 3 : 28)
                .padding(isHorizontal ? .top : .leading, 3)
                .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var dockItems: some View {
        ForEach(ToolKind.allCases) { tool in
            toolButton(tool)
        }
        shortcutButtons
        if showsDividers { dockDivider }

        if showsPresets {
            ForEach(0..<3, id: \.self) { slot in
                quickColorDot(slot: slot)
            }
            if showsDividers { dockDivider }
            ForEach(0..<3, id: \.self) { slot in
                quickSizeDot(slot: slot)
            }
        } else {
            quickColorDot(slot: currentColorSlot)
            if showsDividers { dockDivider }
            quickSizeDot(slot: min(2, max(0, store.toolSettings.selectedQuickSizeSlot)))
        }
    }

    @ViewBuilder
    private var shortcutButtons: some View {
        let pens = store.toolSettings.penPresets
        let pinned = pens.indices.filter { pens[$0].onToolbar == true }
        let slots = placement.shortcutSlots
        let visible = pinned.count > slots ? max(0, slots - 1) : slots
        ForEach(pinned.prefix(visible), id: \.self) { index in
            let pen = pens[index]
            let selected = store.toolSettings.isUsingPen(at: index)
            Button { store.applyPenPreset(at: index) } label: {
                Image(systemName: pen.penTip == .fountain ? "fountainpen.tip" : "pencil.tip")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(selected ? NotatorTokens.accentText : NotatorTokens.inkSecondary)
                    .overlay(alignment: .bottom) {
                        Capsule().fill(pen.color(on: currentSurface))
                            .frame(width: 20, height: min(6, max(1, CGFloat(pen.widthMm) * 4)))
                            .offset(y: 7)
                    }
                    .frame(width: 44, height: 44)
                    .background(selected ? NotatorTokens.accentSubtle : .clear, in: Circle())
                    .contentShape(Rectangle())
            }
            .buttonStyle(NotatorPressButtonStyle())
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityLabel("\(pen.name), \(pen.penTip.displayName), \(StrokeWidthControl.label(pen.widthMm))")
        }
        if slots > 0 && pinned.count > slots {
            Menu {
                ForEach(pinned.dropFirst(visible), id: \.self) { index in
                    Button(pens[index].name) { store.applyPenPreset(at: index) }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .foregroundStyle(NotatorTokens.inkSecondary)
                    .frame(width: 44, height: 44)
            }
            .menuOrder(.fixed)
            .accessibilityLabel("More pinned pens")
        }
    }

    private var currentColorSlot: Int {
        if case .colorPalette(let slot) = store.activePopover { return slot }
        return min(2, max(0, colorSettings.selectedQuickColorSlot))
    }

    private var colorSettings: ToolSettings {
        var settings = store.toolSettings
        if !showsPresets && (settings.activeTool == .eraser || settings.activeTool == .lasso) {
            settings.activeTool = settings.previousDrawingTool == .pencil ? .pencil : .pen
        }
        return settings
    }

    private var dockDivider: some View {
        Rectangle()
            .fill(NotatorTokens.borderSubtle)
            .frame(
                width: isHorizontal ? 1 : 22,
                height: isHorizontal ? 22 : 1
            )
            .padding(isHorizontal ? .horizontal : .vertical, 4)
    }

    private func toolButton(_ tool: ToolKind) -> some View {
        let isActive = store.toolSettings.activeTool == tool
        let cancelSpace = tool == .lasso && store.spaceInsertionPageID != nil
        let showRulerDot = isActive && store.toolSettings.isRulerVisible && (tool == .pen || tool == .pencil || tool == .highlighter)
        let isPressed = tool == .eraser && isEraserPressed
        return Button {
            withAnimation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion)) {
                store.selectTool(tool)
            }
        } label: {
            ZStack {
                if isActive {
                    RoundedRectangle(cornerRadius: 21, style: .continuous)
                        .fill(NotatorTokens.accentSubtle)
                        .frame(width: 42, height: 42)
                        .overlay {
                            if differentiateWithoutColor {
                                RoundedRectangle(cornerRadius: 21, style: .continuous)
                                    .strokeBorder(NotatorTokens.accentPrimary, lineWidth: 1.5)
                            }
                        }
                        .modifier(OptionalMatchedGeometry(
                            id: "activeToolPill",
                            namespace: dockNamespace,
                            enabled: !reduceMotion
                        ))
                }
                if cancelSpace {
                    Image(systemName: "xmark")
                        .font(.body.weight(.medium))
                        .foregroundStyle(NotatorTokens.accentText)
                } else {
                    ToolGlyph(tool: tool, selected: isActive, eraserContact: isPressed)
                }

                if showRulerDot {
                    Circle()
                        .fill(NotatorTokens.accentPrimary)
                        .frame(width: 5, height: 5)
                        .offset(y: 15)
                }
            }
            .frame(width: NotatorTokens.Layout.minTouchTarget, height: NotatorTokens.Layout.minTouchTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(InstrumentPressStyle())
        .overlay {
            if tool == .eraser {
                EraserDockTarget(store: store, reduceMotion: reduceMotion) { isEraserPressed = $0 }
                    .accessibilityHidden(true)
            }
        }
        .popoverAnchor(.tool(tool))
        .accessibilityLabel(cancelSpace ? "Cancel Insert Space" : tool.displayName)
        .accessibilityHint(tool == .eraser ? "Hold with one finger to erase with Apple Pencil until you release." : "")
        .accessibilityValue(showRulerDot ? "Straightedge active" : "")
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    private func quickColorDot(slot: Int) -> some View {
        let settings = colorSettings
        let isSelected = !showsPresets || (settings.selectedQuickColorSlot == slot && settings.activeTool != .eraser)
        let (dotColor, name) = settings.quickColor(slot: slot, on: currentSurface, currentOnly: !showsPresets)

        return Button {
            withAnimation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion)) {
                if showsPresets {
                    store.selectQuickColorSlot(slot)
                } else {
                    if store.toolSettings.activeTool != settings.activeTool {
                        store.selectTool(settings.activeTool)
                    }
                    // Opening the palette must not reset a custom ink or a non-preset highlight.
                    store.togglePencilPopover(.colorPalette(slotIndex: slot))
                }
            }
        } label: {
            ZStack {
                Circle()
                    .fill(dotColor)
                    .frame(
                        width: NotatorTokens.Layout.quickColorDotSize,
                        height: NotatorTokens.Layout.quickColorDotSize
                    )
                    .overlay(Circle().strokeBorder(NotatorTokens.borderHairline, lineWidth: 0.75))

                if isSelected {
                    Circle()
                        .strokeBorder(NotatorTokens.accentPrimary, lineWidth: 2)
                        .frame(width: 32, height: 32)
                        .modifier(OptionalMatchedGeometry(
                            id: "activeColorRing",
                            namespace: dockNamespace,
                            enabled: !reduceMotion
                        ))
                }
            }
            .frame(width: NotatorTokens.Layout.minTouchTarget, height: NotatorTokens.Layout.minTouchTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(NotatorPressButtonStyle())
        .popoverAnchor(.colorSlot(slot))
        .accessibilityLabel(name)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func quickSizeDot(slot: Int) -> some View {
        let isSelected = store.toolSettings.selectedQuickSizeSlot == slot
        let diameter = NotatorTokens.Layout.quickSizeDots[min(slot, NotatorTokens.Layout.quickSizeDots.count - 1)]
        let presets = store.toolSettings.quickSizePresetsMM
        let mm = presets.indices.contains(slot) ? presets[slot] : store.toolSettings.activeStrokeWidthMM

        return Button {
            withAnimation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion)) {
                store.selectQuickSizeSlot(slot)
            }
        } label: {
            ZStack {
                if isSelected {
                    Circle()
                        .fill(NotatorTokens.accentSubtle)
                        .frame(width: 34, height: 34)
                        .overlay {
                            if differentiateWithoutColor {
                                Circle().strokeBorder(NotatorTokens.accentPrimary, lineWidth: 1.5)
                            }
                        }
                        .modifier(OptionalMatchedGeometry(
                            id: "activeSizeCircle",
                            namespace: dockNamespace,
                            enabled: !reduceMotion
                        ))
                }
                Circle()
                    .fill(isSelected ? NotatorTokens.accentPrimary : NotatorTokens.inkSecondary)
                    .frame(width: diameter, height: diameter)
            }
            .frame(width: NotatorTokens.Layout.minTouchTarget, height: NotatorTokens.Layout.minTouchTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(NotatorPressButtonStyle())
        .popoverAnchor(.sizeSlot(slot))
        .accessibilityLabel("Stroke width \(StrokeWidthControl.label(mm))")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

}

// Keep the hold local to the 44 pt dock target. UIKit can distinguish a finger
// from Pencil and reject palm-sized contacts before starting the hold timer.
struct EraserDockTarget: UIViewRepresentable {
    static let contactSlop: CGFloat = 12

    let store: NotatorStore
    let reduceMotion: Bool
    var onPress: (Bool) -> Void = { _ in }

    func makeUIView(context: Context) -> PressView {
        let view = PressView()
        view.onPress = onPress
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap))
        let hold = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.hold(_:)))
        hold.cancelsTouchesInView = false
        hold.minimumPressDuration = 0.28
        hold.allowableMovement = Self.contactSlop
        hold.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        tap.delegate = context.coordinator
        hold.delegate = context.coordinator
        tap.require(toFail: hold)
        view.addGestureRecognizer(tap)
        view.addGestureRecognizer(hold)
        return view
    }

    func makeCoordinator() -> Coordinator { Coordinator(store: store, reduceMotion: reduceMotion) }

    func updateUIView(_ view: PressView, context: Context) {
        view.onPress = onPress
        context.coordinator.reduceMotion = reduceMotion
    }

    static func dismantleUIView(_ view: PressView, coordinator: Coordinator) {
        coordinator.store.endTemporaryEraser()
    }

    final class PressView: UIView {
        var onPress: (Bool) -> Void = { _ in }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            super.touchesBegan(touches, with: event)
            onPress(true)
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            super.touchesEnded(touches, with: event)
            onPress(false)
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            super.touchesCancelled(touches, with: event)
            onPress(false)
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        let store: NotatorStore
        var reduceMotion: Bool

        init(store: NotatorStore, reduceMotion: Bool) {
            self.store = store
            self.reduceMotion = reduceMotion
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            // A broad fingertip can exceed the palm cutoff. Only filter sustained holds.
            guard gestureRecognizer is UILongPressGestureRecognizer else { return true }
            return touch.type == .direct && touch.majorRadius <= 26 &&
                [.pen, .pencil, .highlighter].contains(store.toolSettings.activeTool)
        }

        @objc func tap() {
            guard !store.isMainCanvasStrokeActive, !store.isWritingStripStrokeActive else { return }
            withAnimation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion)) {
                store.selectTool(.eraser)
            }
        }

        @objc func hold(_ gesture: UILongPressGestureRecognizer) {
            withAnimation(NotatorTokens.Motion.micro(reduceMotion: reduceMotion)) {
                switch gesture.state {
                case .began:
                    store.beginTemporaryEraser()
                    if store.isUsingTemporaryEraser { UISelectionFeedbackGenerator().selectionChanged() }
                case .ended, .failed, .cancelled:
                    store.endTemporaryEraser()
                default:
                    break
                }
            }
        }
    }
}
