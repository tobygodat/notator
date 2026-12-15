import UIKit

/// Coordinates one library/editor transition without publishing scroll geometry to SwiftUI.
@MainActor
final class NotebookZoom {
    private static let animationKey = "notator.openNotebook"
    private var opening: (id: String, frame: CGRect)?
    private weak var preview: UIImageView?
    private weak var returningPage: UIView?
    private(set) var returnID: String?

    func prepareOpen(_ id: String, frame: CGRect, reduceMotion: Bool) {
        cancelReturn()
        opening = reduceMotion || frame.isEmpty ? nil : (id, frame)
    }

    // A layer animation leaves the real camera, drawable size and Pencil coordinates untouched.
    func openIfNeeded(_ id: String, coverID: String?, canvas: MetalInkCanvasUIView) {
        guard let opening, opening.id == id, let window = canvas.window,
              !canvas.bounds.isEmpty else { return }
        self.opening = nil
        let target = canvas.convert(opening.frame, from: window)
        guard let transform = Self.transform(page: canvas.visiblePageFrame, thumbnail: target, in: canvas.bounds)
        else { return }
        // Bridge the gap before Metal presents its first frame.
        if let cover = coverID, let image = PageThumbnailCache.shared.cachedPreview(pageID: cover) {
            let view = UIImageView(image: image)
            view.contentMode = .scaleAspectFit
            view.frame = canvas.visiblePageFrame
            canvas.addSubview(view)
            preview = view
            UIView.animate(withDuration: NotatorTokens.Motion.notebookOpen / 2, animations: {
                view.alpha = 0
            }, completion: { _ in view.removeFromSuperview() })
        }
        let animation = CABasicAnimation(keyPath: "transform")
        animation.fromValue = CATransform3DMakeAffineTransform(transform)
        animation.toValue = CATransform3DIdentity
        animation.duration = NotatorTokens.Motion.notebookOpen
        let (a, b) = NotatorTokens.Motion.notebookCurve
        animation.timingFunction = CAMediaTimingFunction(controlPoints: Float(a.x), Float(a.y), Float(b.x), Float(b.y))
        canvas.layer.add(animation, forKey: Self.animationKey)
    }

    func interruptOpen(on canvas: UIView) {
        preview?.removeFromSuperview()
        canvas.layer.removeAnimation(forKey: Self.animationKey)
    }

    static func transform(page: CGRect, thumbnail: CGRect, in bounds: CGRect) -> CGAffineTransform? {
        guard !page.isEmpty, !thumbnail.isEmpty else { return nil }
        let scale = min(thumbnail.width / page.width, thumbnail.height / page.height)
        return CGAffineTransform(
            a: scale, b: 0, c: 0, d: scale,
            tx: thumbnail.midX - bounds.midX - (page.midX - bounds.midX) * scale,
            ty: thumbnail.midY - bounds.midY - (page.midY - bounds.midY) * scale
        )
    }

    func closeToLibrary(store: NotatorStore, reduceMotion: Bool) {
        opening = nil
        cancelReturn()
        // Sidebar filters also land here while the library is already visible.
        guard let id = store.activeNotebook?.id else {
            store.applyCurrentFilter()
            return
        }
        guard !reduceMotion, let canvas = store.canvasView, let window = canvas.window else {
            store.closeActiveNotebookToLibrary()
            return
        }
        let rect = canvas.visiblePageFrame
        let page = rect.isEmpty ? nil : canvas.resizableSnapshotView(
            from: rect, afterScreenUpdates: false, withCapInsets: .zero
        )
        let start = canvas.convert(rect, to: window)
        store.closeActiveNotebookToLibrary()
        guard let page, store.activeNotebook == nil, store.notebooks.contains(where: { $0.id == id }) else { return }
        page.frame = start
        page.isUserInteractionEnabled = false
        page.accessibilityElementsHidden = true
        window.addSubview(page)
        returningPage = page
        returnID = id
        // A lazy grid may never mount the destination if the filter or window changes.
        Task { [weak self, weak page] in
            try? await Task.sleep(for: .seconds(NotatorTokens.Motion.notebookClose))
            if let self, self.returnID != nil, self.returningPage === page { self.cancelReturn() }
        }
    }

    func landIfNeeded(_ id: String, frame: CGRect, radius: CGFloat) {
        guard id == returnID, let page = returningPage,
              let window = page.window, window.bounds.intersects(frame),
              let transform = Self.transform(page: page.frame, thumbnail: frame, in: page.frame) else { return }
        returnID = nil
        let (a, b) = NotatorTokens.Motion.notebookCurve
        let animator = UIViewPropertyAnimator(
            duration: NotatorTokens.Motion.notebookClose,
            timingParameters: UICubicTimingParameters(controlPoint1: a, controlPoint2: b)
        )
        page.clipsToBounds = true
        page.layer.cornerCurve = .continuous
        animator.addAnimations {
            page.layer.cornerRadius = radius / max(abs(transform.a), 0.001)
            page.transform = transform
        }
        animator.addAnimations({ page.alpha = 0 }, delayFactor: 0.70)
        animator.addCompletion { _ in page.removeFromSuperview() }
        animator.startAnimation()
    }

    private func cancelReturn() {
        returningPage?.removeFromSuperview()
        returningPage = nil
        returnID = nil
    }
}
