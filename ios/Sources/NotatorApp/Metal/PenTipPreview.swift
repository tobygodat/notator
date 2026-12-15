#if NOTATOR_PEN_PREVIEW
import CNotatorCore
import Metal
import QuartzCore
import UIKit
import simd

/// A drawable can present before UIKit's touchesMoved confirms the physical
/// batch. The flight lock serializes both calls. Zero is a real skip callback.
struct PreviewPresentationPair {
    private var slot: Int?
    private var time: CFTimeInterval?

    mutating func bind(_ id: Int) -> (Int, CFTimeInterval)? {
        guard slot == nil else { return nil }
        slot = id
        guard id >= 0, let time else { return nil }
        return (id, time)
    }

    mutating func presented(_ timestamp: CFTimeInterval) -> (Int, CFTimeInterval)? {
        guard time == nil else { return nil }
        time = timestamp
        guard let slot, slot >= 0 else { return nil }
        return (slot, timestamp)
    }
}

/// A measured ribbon and a fading speculative continuation. The full stroke still goes
/// through touchesMoved, including coalescing, prediction and pressure corrections.
@MainActor
final class PenTipPreview {
    private static let radius: CGFloat = 112
    private let layer = CAMetalLayer()
    private let fetcher: AsyncDrawableFetcher
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let slots: [Slot]
    private var nextSlot = 0
    private var pending: Flight?
    private var submitted: Flight?
    private var motion = PenTipMotion()
    private var previous: (point: SIMD2<Float>, vertex: NotatorInkVertex)?
    private var center = CGPoint.zero
    private var lastMove: CFTimeInterval = 0
    private(set) var isActive = false
    private(set) var sampleTime: CFTimeInterval = 0
    private(set) var arrivalTime: CFTimeInterval = 0

    private struct Projection: Equatable {
        let camera: CanvasCamera
        let pageID: String
        let size: SIMD2<Float>
        let origin: CGPoint
        let surface: UInt8
    }

    // A late watchdog must never unlock another buffer. Each slot has
    // its own event and is reused only after its GPU work has completed.
    private final class Slot: @unchecked Sendable {
        let available = DispatchSemaphore(value: 1)
        let buffer: MTLBuffer
        let event: MTLSharedEvent
        var generation: UInt64 = 0

        init?(device: MTLDevice) {
            let size = PenTipMotion.vertexCount * MemoryLayout<NotatorInkVertex>.stride
            guard let buffer = device.makeBuffer(length: size, options: .storageModeShared),
                  let event = device.makeSharedEvent() else { return nil }
            self.buffer = buffer
            self.event = event
        }
    }

    /// The watchdog may race delivery. Only the first signal can release this
    /// buffer to Metal. The presentation callback owns its slot even after reuse.
    private final class Flight: @unchecked Sendable {
        let lock = NSLock()
        let slot: Slot
        let generation: UInt64
        let projection: Projection
        let window: PenPreviewWindow
        var lead = SIMD2<Float>.zero
        var presentation = PreviewPresentationPair()
        let onPresented: (@Sendable (Int, CFTimeInterval) -> Void)?
        var released = false
        var sampleTime: CFTimeInterval = 0
        var start: CFTimeInterval = 0
        var submit: CFTimeInterval = 0

        init(
            slot: Slot, projection: Projection, window: PenPreviewWindow,
            onPresented: (@Sendable (Int, CFTimeInterval) -> Void)?
        ) {
            self.onPresented = onPresented
            self.slot = slot
            self.generation = slot.generation
            self.projection = projection
            self.window = window
        }

        func signalLocked() {
            guard !released else { return }
            released = true
            slot.event.signaledValue = generation
        }

        func cancel() {
            lock.withLock { signalLocked() }
        }
    }

    init?(canvas: UIView, renderer: MetalInkRenderer) {
        let device = renderer.device
        guard let queue = device.makeCommandQueue() else { return nil }
        let slots = (0..<3).compactMap { _ in Slot(device: device) }
        guard slots.count == 3 else { return nil }
        self.slots = slots
        self.queue = queue
        pipeline = renderer.shaders.inkPipeline
        layer.device = device
        layer.isOpaque = false
        layer.isHidden = true
        layer.bounds.size = CGSize(width: Self.radius * 2, height: Self.radius * 2)
        layer.contentsScale = canvas.contentScaleFactor
        layer.drawableSize = CGSize(
            width: layer.bounds.width * layer.contentsScale, height: layer.bounds.height * layer.contentsScale
        )
        fetcher = AsyncDrawableFetcher(layer: layer)
        canvas.layer.addSublayer(layer)
        fetcher.prefetchIfNeeded()
    }

    func begin(at point: CGPoint, timestamp: CFTimeInterval) {
        end()
        center = CGPoint(x: point.x.rounded(), y: point.y.rounded())
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.position = center
        CATransaction.commit()
        sampleTime = timestamp
        lastMove = CACurrentMediaTime()
        isActive = true
        fetcher.prefetchIfNeeded()
    }

    func finishDispatch() {
        pending?.cancel()
        pending = nil
        submitted = nil
    }

    func end() {
        finishDispatch()
        previous = nil
        motion = PenTipMotion()
        isActive = false
        arrivalTime = 0
        hide()
    }

    private func hide() {
        guard !layer.isHidden else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.isHidden = true
        CATransaction.commit()
    }

    func detach() {
        end()
        fetcher.stop(reusingLayer: false)
        layer.removeFromSuperlayer()
    }

    func prepare(
        camera: CanvasCamera, page: PageSummary, origin: CGPoint,
        recorder: PencilLatencyRecorder?
    ) {
        let now = CACurrentMediaTime()
        let projection = Projection(
            camera: camera, pageID: page.id, size: [page.canvasWidthPoints, page.heightPoints],
            origin: origin, surface: page.surfaceRaw
        )
        finishDispatch()
        // A failed preparation has no empty draw to clear the previous prediction.
        defer { if pending == nil { hide() } }
        guard isActive, now - lastMove < 0.032 else { return }
        let slot = slots[nextSlot]
        guard slot.available.wait(timeout: .now()) == .success else {
            recorder?.recordPreviewMiss(.busySlot)
            return
        }
        guard let drawable = fetcher.acquire(maxWaitSeconds: 0).drawable,
              let command = queue.makeCommandBuffer() else {
            slot.available.signal()
            recorder?.recordPreviewMiss(.noDrawableOrCommand)
            fetcher.prefetchIfNeeded()
            return
        }
        fetcher.prefetchIfNeeded()
        let buffer = slot.buffer
        slot.generation += 1
        let flight = Flight(
            slot: slot, projection: projection, window: PenPreviewWindow(preparedAt: now),
            onPresented: recorder?.makePreviewCallback
        )
        // A missed event releases an empty triangle list, never the previous tip.
        memset(buffer.contents(), 0, buffer.length)
        command.encodeWaitForEvent(slot.event, value: flight.generation)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else {
            slot.available.signal()
            return
        }
        var local = camera
        local.offset.x -= layer.frame.minX
        local.offset.y -= layer.frame.minY
        var uniforms = InkPassUniforms(
            viewProj: MetalInkRenderer.makeViewportProjection(camera: local, viewSize: layer.bounds.size, pageOrigin: origin),
            paperSize: [page.canvasWidthPoints, page.heightPoints], zoomScale: Float(camera.zoom),
            opacityScale: 1, overrideColor: .zero, paperIsDark: page.paperSurface.isDark ? 1 : 0
        )
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBuffer(buffer, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<InkPassUniforms>.stride, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<InkPassUniforms>.stride, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: PenTipMotion.vertexCount)
        encoder.endEncoding()
        pending = flight
        #if !targetEnvironment(simulator)
        if let present = flight.onPresented {
            drawable.addPresentedHandler { result in
                let time = result.presentedTime
                if let (slot, timestamp) = flight.lock.withLock({ flight.presentation.presented(time) }) {
                    present(slot, timestamp)
                }
            }
        }
        #endif
        nextSlot = (nextSlot + 1) % slots.count
        command.addCompletedHandler { command in
            if command.status == .error { flight.cancel() }
            slot.available.signal()
        }
        command.present(drawable)
        command.commit()
        // A scene interruption can prevent the normal afterEventDispatch release.
        let remaining = max(0, flight.window.expires - CACurrentMediaTime())
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + remaining) {
            flight.cancel()
        }
    }

    private func contains(_ point: CGPoint) -> Bool {
        abs(point.x - center.x) < Self.radius - 18 && abs(point.y - center.y) < Self.radius - 18
    }

    func draw(
        at location: CGPoint, contact: PenTipMotion.Contact,
        arrival: CFTimeInterval, camera: CanvasCamera, page: PageSummary, origin: CGPoint,
        predict: Bool
    ) {
        let timestamp = contact.time
        guard timestamp > sampleTime, timestamp <= arrival else { return }
        arrivalTime = arrival
        sampleTime = timestamp
        guard let flight = pending, let previous, contains(location), flight.window.accepts(arrival) else { return }
        let projection = flight.projection
        guard projection.camera == camera, projection.pageID == page.id, projection.origin == origin,
              projection.size == SIMD2(page.canvasWidthPoints, page.heightPoints),
              projection.surface == page.surfaceRaw else {
            end()
            return
        }
        let tip = contact.point
        let delta = tip - previous.point
        let length = simd_length(delta)
        guard length.isFinite, length > 0.001, flight.lock.try() else { return }
        defer { flight.lock.unlock() }
        flight.start = CACurrentMediaTime()
        guard !flight.released, flight.window.accepts(flight.start) else { return }
        flight.sampleTime = timestamp
        let zoom = Float(camera.zoom)
        var lead = predict ? motion.extensionVector(to: contact, arrival: arrival, zoom: zoom) : .zero
        let endpoint = tip + lead
        if endpoint.x < 0 || endpoint.y < 0 || endpoint.x > projection.size.x || endpoint.y > projection.size.y {
            lead = .zero
        }
        flight.lead = lead
        PenTipMotion.writeRibbon(
            from: previous.point, to: tip, lead: lead, style: previous.vertex,
            output: flight.slot.buffer.contents().assumingMemoryBound(to: NotatorInkVertex.self)
        )
        flight.submit = CACurrentMediaTime()
        flight.signalLocked()
        pending = nil
        submitted = flight
    }

    @available(iOS 18.0, *)
    func confirm(
        touch: UITouch, in canvas: UIView, samples: [NotatorInputSample], bridge: NotatorBridge,
        batch: PendingPencilTouchBatch, recorder: PencilLatencyRecorder?
    ) -> Int? {
        guard let latest = samples.last else { return nil }
        if let recorder, latest.timestamp == sampleTime, let flight = submitted ?? pending {
            recorder.recordPreviewArrival(arrivalTime, window: flight.window, released: submitted != nil)
        }
        let point = touch.preciseLocation(in: canvas)
        if !contains(point) {
            recorder?.recordPreviewMiss(.outsideLayer)
            begin(at: point, timestamp: latest.timestamp)
        }
        lastMove = CACurrentMediaTime()
        for sample in samples {
            if let recorder, sample.is_predicted == 0 {
                recorder.observePreviewContact(stroke: batch.strokeSessionId, time: sample.timestamp, point: [sample.x, sample.y])
            }
            motion.observe(.init(point: [sample.x, sample.y], time: sample.timestamp, force: sample.force))
        }
        bridge.withActiveVertices { vertices in
            if let vertex = vertices.last, vertex.a > 0, vertex.edge_dist > 0 {
                previous = (SIMD2(latest.x, latest.y), vertex)
            } else {
                previous = nil
            }
        }
        guard let flight = submitted else { return nil }
        submitted = nil
        if layer.isHidden {
            recorder?.recordPreviewMiss(.hidden)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.isHidden = false
            CATransaction.commit()
            return nil
        }
        guard let recorder, batch.latestTouchTimestamp == flight.sampleTime, !batch.isFirstContactAfterIdle else { return nil }
        let info = UIUpdateInfo.current(for: canvas)
        let slot = recorder.beginFrame(
            batch: batch, renderStartTime: flight.start, usedLowLatencyPhase: info?.isPerformingLowLatencyPhases ?? false,
            immediatePresentationExpected: info?.isImmediatePresentationExpected ?? false
        )
        let pair = flight.lock.withLock { flight.presentation.bind(slot) }
        if let (id, time) = pair {
            flight.onPresented?(id, time)
        }
        recorder.recordFrameSubmitted(slotId: slot, submitTime: flight.submit, isPreview: true)
        recorder.recordPreviewDetails(
            slot: slot, point: [latest.x, latest.y],
            lead: flight.lead, zoom: Float(flight.projection.camera.zoom)
        )
        return slot
    }
}
#endif
