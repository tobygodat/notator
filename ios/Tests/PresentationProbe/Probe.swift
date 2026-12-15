import Darwin
import Metal
import UIKit

@main
final class ProbeApp: UIResponder, UIApplicationDelegate {
    func application(
        _ application: UIApplication, configurationForConnecting session: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = ProbeScene.self
        return configuration
    }
}

final class ProbeScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        self.window = window
        window.rootViewController = ProbeController()
        window.makeKeyAndVisible()
    }

    func sceneWillResignActive(_ scene: UIScene) {
        (window?.rootViewController as? ProbeController)?.stop()
    }
}

// All times are in the media clock. Zero presentation means skipped, nil means missing.
struct Trial: Codable, Sendable {
    let mode: String
    let leadMs: Double
    let anchor: Double
    let interval: Double
    let edge: Double
    let width: Int
    let height: Int
    var commit: Double?
    var release: Double?
    var gpuEnd: Double?
    var presented: Double?
}

// Every command owns its gate, so a delayed timer can't release the next trial.
private final class Gate: @unchecked Sendable {
    let event: MTLSharedEvent
    let point: MTLBuffer

    init?(device: MTLDevice) {
        guard let event = device.makeSharedEvent(),
              let point = device.makeBuffer(length: 4, options: .storageModeShared) else { return nil }
        self.event = event
        self.point = point
    }

    func release(_ x: Float) -> Double {
        point.contents().storeBytes(of: x, as: Float.self)
        let time = CACurrentMediaTime()
        event.signaledValue = 1
        return time
    }
}

final class ProbeController: UIViewController {
    private let surface = CAMetalLayer()
    private let overlay = CALayer()
    private let timer = DispatchQueue(label: "probe.signal", qos: .userInteractive)
    private var link: CADisplayLink?
    private var queue: MTLCommandQueue?
    private var pipeline: MTLRenderPipelineState?
    private let modes = ["clear", "opaque", "overlap", "tip"]
    private var modeIndex = 0
    private var warmup = 0
    private var leads: [Double] = []
    private(set) var trials: [Trial] = []
    private(set) var finished = false
    private var started = false
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !started else { return }
        started = true
        do { try start() } catch { show(error.localizedDescription) }
    }

    private func start() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            show("Metal unavailable")
            return
        }
        self.queue = queue
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        vertex float4 tip(uint id [[vertex_id]], constant float &x [[buffer(0)]]) {
            float2 p = float2((id & 1) ? 0.025 : -0.025, (id & 2) ? 0.008 : -0.008);
            return float4(p.x + x, p.y, 0, 1);
        }
        fragment half4 ink() { return half4(0.1h, 0.2h, 0.35h, 1.h); }
        """
        let library = try device.makeLibrary(source: source, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "tip")
        descriptor.fragmentFunction = library.makeFunction(name: "ink")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        surface.device = device
        surface.pixelFormat = .bgra8Unorm
        surface.contentsScale = view.window?.screen.scale ?? 2
        view.backgroundColor = .white
        view.layer.addSublayer(surface)
        overlay.backgroundColor = UIColor.black.withAlphaComponent(0.1).cgColor
        configureBlock()
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 120, maximum: 120, preferred: 120)
        self.link = link
        link.add(to: .main, forMode: .common)
    }

    private func configureBlock() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let mode = modes[modeIndex]
        overlay.removeFromSuperlayer()
        surface.isOpaque = mode != "tip"
        surface.frame = mode == "tip"
            ? CGRect(x: view.bounds.midX - 112, y: view.bounds.midY - 112, width: 224, height: 224)
            : view.bounds
        surface.drawableSize = CGSize(
            width: surface.bounds.width * surface.contentsScale, height: surface.bounds.height * surface.contentsScale
        )
        if mode == "overlap" {
            overlay.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: 60)
            view.layer.addSublayer(overlay)
        }
        CATransaction.commit()
        warmup = 12
        #if targetEnvironment(simulator)
        let repeats = 1
        #else
        let repeats = 40
        #endif
        leads = Array(repeating: [0.4, 0.6, 0.72, 0.8, 0.9, 1.5, 4, 8.25, 8.75, 10, 12], count: repeats)
            .flatMap { $0 }.shuffled()
    }

    @objc private func tick(_ link: CADisplayLink) {
        if warmup > 0 { warmup -= 1; return }
        guard let lead = leads.popLast() else {
            modeIndex += 1
            if modeIndex < modes.count { configureBlock() } else { stop() }
            return
        }

        // Allow time to queue the wait before the simulated sample. Extrapolate
        // from display timestamps, independently of the UI update deadline.
        let interval = link.targetTimestamp - link.timestamp
        guard interval.isFinite, interval > 0 else { stop(); return }
        let edge = link.targetTimestamp + interval
        guard !surface.isOpaque || surface.frame == view.bounds else { stop(); return }
        let index = trials.count
        trials.append(Trial(
            mode: modes[modeIndex], leadMs: lead, anchor: link.timestamp, interval: interval, edge: edge,
            width: Int(surface.drawableSize.width), height: Int(surface.drawableSize.height)
        ))
        // Space out trials to keep waits independent and avoid drawable starvation.
        warmup = 2
        guard let queue, let pipeline, let gate = Gate(device: queue.device),
              let drawable = surface.nextDrawable(), let command = queue.makeCommandBuffer() else { return }
        let pass = MTLRenderPassDescriptor()
        let color = pass.colorAttachments[0]!
        color.texture = drawable.texture
        color.clearColor = surface.isOpaque ? MTLClearColorMake(1, 1, 1, 1) : MTLClearColorMake(0, 0, 0, 0)
        color.loadAction = .clear
        color.storeAction = .store
        // "clear" is a lower-cost control with no texture reload after the wait.
        if surface.isOpaque && modes[modeIndex] != "clear" {
            guard let background = command.makeRenderCommandEncoder(descriptor: pass) else { return }
            background.endEncoding()
            color.loadAction = .load
        }
        command.encodeWaitForEvent(gate.event, value: 1)
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return }
        let width = drawable.texture.width
        let height = drawable.texture.height
        let w = min(224, width), h = min(224, height)
        encoder.setScissorRect(MTLScissorRect(x: (width - w) / 2, y: (height - h) / 2, width: w, height: h))
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBuffer(gate.point, offset: 0, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        #if !targetEnvironment(simulator)
        drawable.addPresentedHandler { [weak self] result in
            let time = result.presentedTime
            Task { @MainActor in self?.trials[index].presented = time }
        }
        #endif
        command.addCompletedHandler { [weak self] result in
            guard result.status == .completed else { return }
            let time = result.gpuEndTime
            Task { @MainActor in self?.trials[index].gpuEnd = time }
        }
        command.present(drawable)
        trials[index].commit = CACurrentMediaTime()
        command.commit()
        let target = edge - lead / 1000
        timer.async { [weak self] in
            // Dispatch timers coalesced several sub-ms targets on iPad. Sleep on
            // the probe worker, then poll for at most the final 250 microseconds.
            var base = mach_timebase_info_data_t()
            mach_timebase_info(&base)
            let tickRate = 1e9 * Double(base.denom) / Double(base.numer)
            let remaining = target - CACurrentMediaTime() - 0.00025
            if remaining > 0 {
                mach_wait_until(mach_absolute_time() + UInt64(remaining * tickRate))
            }
            let limit = min(target, CACurrentMediaTime() + 0.00025)
            while CACurrentMediaTime() < limit {}
            let time = gate.release(index.isMultiple(of: 2) ? -0.03 : 0.03)
            Task { @MainActor in self?.trials[index].release = time }
        }
    }

    func stop() {
        guard let link else { return }
        link.invalidate()
        self.link = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(500)) { [weak self] in
            guard let self else { return }
            do {
                let file = URL.documentsDirectory.appending(path: "probe-\(UUID().uuidString).json")
                try JSONEncoder().encode(trials).write(to: file, options: .atomic)
                finished = true
                show("\(trials.count) trials saved")
            } catch { show(error.localizedDescription) }
        }
    }

    private func show(_ text: String) {
        surface.removeFromSuperlayer()
        overlay.removeFromSuperlayer()
        let label = UILabel(frame: view.bounds)
        label.text = text
        label.textAlignment = .center
        label.numberOfLines = 0
        view.addSubview(label)
    }
}
