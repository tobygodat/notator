import SwiftUI
import UIKit

struct AnswerSelectionOverlay: View {
    let store: NotatorStore
    let share: AgentShare
    @State private var selection = CGRect.null
    @State private var retry = false

    var body: some View {
        ZStack(alignment: .top) {
            SelectionSurface(store: store, selection: $selection) { region in
                guard let region else {
                    retry = true
                    return
                }
                share.checkAnswer(region: region)
            }
            .overlay {
                GeometryReader { geo in
                    Path { path in
                        path.addRect(CGRect(origin: .zero, size: geo.size))
                        if !selection.isNull { path.addRect(selection) }
                    }
                    .fill(.black.opacity(0.23), style: FillStyle(eoFill: true))
                    if !selection.isNull {
                        Path(selection)
                            .stroke(.white, lineWidth: 4)
                        Path(selection)
                            .stroke(NotatorTokens.accentPrimary, lineWidth: 2)
                    }
                }
                .allowsHitTesting(false)
            }
            .ignoresSafeArea()

            HStack(spacing: 8) {
                Button("Cancel", systemImage: "xmark") { share.selecting = false }
                    .labelStyle(.iconOnly)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                if selection.isNull {
                    ViewThatFits(in: .horizontal) {
                        Text(retry ? "Drag a larger box on this page" : "Drag around your answer")
                        Text("Drag a box")
                        Image(systemName: "rectangle.dashed")
                    }
                    .lineLimit(1)
                }
                Divider().frame(height: 20)
                Button("Whole Page") { share.checkAnswer() }
                    .foregroundStyle(NotatorTokens.accentText)
                    .frame(minHeight: 44)
                    .padding(.horizontal, 6)
                    .accessibilityLabel("Check whole page")
            }
            .buttonStyle(.plain)
            .font(NotatorTokens.Typography.controlLabel)
            .foregroundStyle(NotatorTokens.inkPrimary)
            .padding(.trailing, 10)
            .padding(.vertical, 2)
            .floatingPillSurface(cornerRadius: 24)
            .padding(NotatorTokens.Layout.chromeInset)
            .opacity(selection.isNull ? 1 : 0)
        }
        .accessibilityAction(.escape) { share.selecting = false }
    }
}

struct AnswerSelection {
    let box: CGRect
    let region: CGRect

    init?(start: CGPoint, end: CGPoint, pageFrame: CGRect, page: PageSummary) {
        let drag = CGRect(x: start.x, y: start.y, width: end.x - start.x, height: end.y - start.y)
        let box = drag.standardized.intersection(pageFrame)
        guard !box.isEmpty else { return nil }
        let width = CGFloat(page.canvasWidthPoints)
        let height = CGFloat(page.heightPoints)
        let scaled = box.offsetBy(dx: -pageFrame.minX, dy: -pageFrame.minY)
            .applying(CGAffineTransform(scaleX: width / pageFrame.width, y: height / pageFrame.height))
        self.box = box
        region = scaled.intersection(CGRect(x: 0, y: 0, width: width, height: height))
    }
}

// Resolve coordinates between the actual views so split panes and safe areas don't offset the crop.
private struct SelectionSurface: UIViewRepresentable {
    let store: NotatorStore
    @Binding var selection: CGRect
    let finish: (CGRect?) -> Void

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.drag(_:)))
        pan.maximumNumberOfTouches = 1
        view.addGestureRecognizer(pan)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(surface: self) }

    @MainActor final class Coordinator: NSObject {
        let surface: SelectionSurface
        init(surface: SelectionSurface) { self.surface = surface }

        @objc func drag(_ pan: UIPanGestureRecognizer) {
            guard let view = pan.view, let canvas = surface.store.canvasView,
                  canvas.currentPage.id == surface.store.activePage?.id,
                  !canvas.isCameraPhysicsActive, !canvas.hasActiveTouch,
                  pan.state != .cancelled, pan.state != .failed else {
                surface.selection = .null
                return
            }
            let end = pan.location(in: view)
            let delta = pan.translation(in: view)
            let start = CGPoint(x: end.x - delta.x, y: end.y - delta.y)
            let frame = view.convert(canvas.activePageScreenFrame, from: canvas)
            let crop = AnswerSelection(start: start, end: end, pageFrame: frame, page: canvas.currentPage)
            if pan.state == .ended {
                surface.selection = .null
                guard let crop, crop.box.width >= 12, crop.box.height >= 12 else {
                    surface.finish(nil)
                    return
                }
                surface.finish(crop.region)
            } else {
                surface.selection = crop?.box ?? .null
            }
        }
    }
}
