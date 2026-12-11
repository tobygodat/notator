import CoreGraphics
import Foundation
import Metal
import UIKit

/// Cached full-page PDF background texture (Tier 1) rendered once off the main thread.
final class PDFBasePageTexture {
    let pageId: String
    let assetId: String
    let pdfPageIndex: Int
    let pageSize: CGSize
    let texture: MTLTexture
    let pixelsPerPoint: CGFloat
    let byteCost: Int
    var needsMipmaps: Bool
    var lastUsedFrame: UInt64 = 0

    init(
        pageId: String,
        assetId: String,
        pdfPageIndex: Int,
        pageSize: CGSize,
        texture: MTLTexture,
        pixelsPerPoint: CGFloat,
        byteCost: Int,
        needsMipmaps: Bool
    ) {
        self.pageId = pageId
        self.assetId = assetId
        self.pdfPageIndex = pdfPageIndex
        self.pageSize = pageSize
        self.texture = texture
        self.pixelsPerPoint = pixelsPerPoint
        self.byteCost = byteCost
        self.needsMipmaps = needsMipmaps
    }
}

/// Cached high-DPI viewport detail PDF texture (Tier 2) rendered asynchronously when zoomed
/// beyond the Tier 1 base page texture resolution.
final class PDFDetailTexture {
    let pageId: String
    let assetId: String
    let pdfPageIndex: Int
    let pageRect: CGRect
    let texture: MTLTexture
    let pixelsPerPoint: CGFloat
    let byteCost: Int
    var lastUsedFrame: UInt64 = 0

    init(
        pageId: String,
        assetId: String,
        pdfPageIndex: Int,
        pageRect: CGRect,
        texture: MTLTexture,
        pixelsPerPoint: CGFloat,
        byteCost: Int
    ) {
        self.pageId = pageId
        self.assetId = assetId
        self.pdfPageIndex = pdfPageIndex
        self.pageRect = pageRect
        self.texture = texture
        self.pixelsPerPoint = pixelsPerPoint
        self.byteCost = byteCost
    }
}

private enum PDFRenderJobKey: Hashable, Sendable {
    case base(pageId: String)
    case detail(pageId: String)
}

private struct PDFRenderJob: Sendable {
    let key: PDFRenderJobKey
    let generation: UInt64
    let requestId: UInt64
    let priority: Int // Lower runs first: 0 = visible base, 1 = visible detail, 2 = ±1 base, 3 = +2 base
    let pageId: String
    let assetId: String
    let pdfURL: URL
    let pdfPageIndex: Int
    let pageSize: CGSize
    let rectInPage: CGRect
    let pixelWidth: Int
    let pixelHeight: Int
    let mipmapped: Bool
    let isDetail: Bool
}

private struct PDFRenderResult: @unchecked Sendable {
    let job: PDFRenderJob
    let texture: MTLTexture
    let pixelsPerPoint: CGFloat
    let byteCost: Int
}

/// Dedicated serial background CoreGraphics PDF rasterizer owning its own `CGPDFDocument` cache
/// so CoreGraphics never accesses a `CGPDFDocument` concurrently across threads and the main
/// 120Hz `CAMetalDisplayLink` thread performs 0.00 ms of PDF CPU rasterization.
private final class PDFRenderWorker: @unchecked Sendable {
    private static let maxCachedDocuments: Int = 4

    private let device: MTLDevice
    private let queue = DispatchQueue(label: "com.tobygodat.notator.pdf-render", qos: .userInitiated)
    private let colorSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    // Lock-protected priority queue shared between @MainActor and the serial worker queue.
    private let lock = NSLock()
    private var pendingByKey: [PDFRenderJobKey: PDFRenderJob] = [:]
    private var isScheduled: Bool = false
    private var activeGeneration: UInt64 = 1

    // Worker-queue-only state (never touched from any other thread).
    private var docCache: [String: (doc: CGPDFDocument, lastUse: UInt64)] = [:]
    private var docUseCounter: UInt64 = 0
    private var scratchBuffer: [UInt8] = []

    var onResult: (@Sendable (PDFRenderResult) -> Void)?
    var onFailure: (@Sendable (PDFRenderJob) -> Void)?

    init(device: MTLDevice) {
        self.device = device
    }

    func enqueue(_ job: PDFRenderJob) {
        var shouldKick = false
        lock.lock()
        if job.generation == activeGeneration {
            if let existing = pendingByKey[job.key] {
                // Keep the higher-priority (smaller number) or fresher detail request.
                if job.priority < existing.priority || job.isDetail {
                    pendingByKey[job.key] = job
                }
            } else {
                pendingByKey[job.key] = job
            }
            if !isScheduled {
                isScheduled = true
                shouldKick = true
            }
        }
        lock.unlock()

        if shouldKick {
            queue.async { [weak self] in
                self?.drainLoop()
            }
        }
    }

    func upgradePriority(for key: PDFRenderJobKey, to priority: Int) {
        lock.lock()
        if let existing = pendingByKey[key], priority < existing.priority {
            pendingByKey[key] = PDFRenderJob(
                key: existing.key,
                generation: existing.generation,
                requestId: existing.requestId,
                priority: priority,
                pageId: existing.pageId,
                assetId: existing.assetId,
                pdfURL: existing.pdfURL,
                pdfPageIndex: existing.pdfPageIndex,
                pageSize: existing.pageSize,
                rectInPage: existing.rectInPage,
                pixelWidth: existing.pixelWidth,
                pixelHeight: existing.pixelHeight,
                mipmapped: existing.mipmapped,
                isDetail: existing.isDetail
            )
        }
        lock.unlock()
    }

    func cancelPending(keepingPageIds keepIds: Set<String>) {
        lock.lock()
        pendingByKey = pendingByKey.filter { _, job in
            keepIds.contains(job.pageId)
        }
        lock.unlock()
    }

    func cancelPending(forPageId pageId: String) {
        lock.lock()
        pendingByKey.removeValue(forKey: .base(pageId: pageId))
        pendingByKey.removeValue(forKey: .detail(pageId: pageId))
        lock.unlock()
    }

    func cancelAllAndBumpGeneration() -> UInt64 {
        lock.lock()
        activeGeneration &+= 1
        let gen = activeGeneration
        pendingByKey.removeAll(keepingCapacity: false)
        lock.unlock()
        queue.async { [weak self] in
            self?.docCache.removeAll(keepingCapacity: false)
            self?.scratchBuffer.removeAll(keepingCapacity: false)
        }
        return gen
    }

    private func popNextJob() -> PDFRenderJob? {
        lock.lock()
        defer { lock.unlock() }
        guard let best = pendingByKey.values.min(by: { lhs, rhs in
            if lhs.priority != rhs.priority {
                return lhs.priority < rhs.priority
            }
            return lhs.pdfPageIndex < rhs.pdfPageIndex
        }) else {
            isScheduled = false
            return nil
        }
        pendingByKey.removeValue(forKey: best.key)
        return best
    }

    private func isStillCurrent(_ generation: UInt64) -> Bool {
        lock.lock()
        let ok = (generation == activeGeneration)
        lock.unlock()
        return ok
    }

    private func drainLoop() {
        while let job = popNextJob() {
            guard isStillCurrent(job.generation) else { continue }
            if let result = render(job: job) {
                guard isStillCurrent(job.generation) else { continue }
                onResult?(result)
            } else if isStillCurrent(job.generation) {
                onFailure?(job)
            }
        }
    }

    private func document(for assetId: String, url: URL) -> CGPDFDocument? {
        if let entry = docCache[assetId] {
            docUseCounter &+= 1
            docCache[assetId] = (doc: entry.doc, lastUse: docUseCounter)
            return entry.doc
        }
        guard FileManager.default.fileExists(atPath: url.path),
              let doc = CGPDFDocument(url as CFURL),
              !(doc.isEncrypted && !doc.isUnlocked)
        else {
            return nil
        }
        if docCache.count >= Self.maxCachedDocuments {
            if let victim = docCache.min(by: { $0.value.lastUse < $1.value.lastUse })?.key {
                docCache.removeValue(forKey: victim)
            }
        }
        docUseCounter &+= 1
        docCache[assetId] = (doc: doc, lastUse: docUseCounter)
        return doc
    }

    private func render(job: PDFRenderJob) -> PDFRenderResult? {
        let pw = job.pixelWidth
        let ph = job.pixelHeight
        guard pw > 0, ph > 0,
              job.rectInPage.width > 0, job.rectInPage.height > 0,
              job.pageSize.width > 0, job.pageSize.height > 0,
              let doc = document(for: job.assetId, url: job.pdfURL)
        else {
            return nil
        }

        let oneBased = job.pdfPageIndex + 1
        guard oneBased >= 1 && oneBased <= doc.numberOfPages,
              let page = doc.page(at: oneBased)
        else {
            return nil
        }

        let byteCount = pw * ph * 4
        if scratchBuffer.count < byteCount {
            scratchBuffer = [UInt8](repeating: 0, count: byteCount)
        }

        let bytesPerRow = pw * 4
        let bitmapInfo =
            CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        let rendered: Bool = scratchBuffer.withUnsafeMutableBytes { raw in
            guard let baseAddress = raw.baseAddress,
                  let cg = CGContext(
                      data: baseAddress,
                      width: pw,
                      height: ph,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  )
            else {
                return false
            }

            cg.interpolationQuality = .high
            cg.setShouldAntialias(true)
            cg.setShouldSmoothFonts(true)

            cg.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
            cg.fill(CGRect(x: 0, y: 0, width: CGFloat(pw), height: CGFloat(ph)))

            let scaleX = CGFloat(pw) / job.rectInPage.width
            let scaleY = CGFloat(ph) / job.rectInPage.height

            cg.saveGState()
            cg.scaleBy(x: scaleX, y: scaleY)
            cg.translateBy(x: -job.rectInPage.minX, y: job.rectInPage.maxY - job.pageSize.height)
            PDFDocumentStore.drawPDFPageYUp(
                page,
                in: cg,
                targetYUpRect: CGRect(origin: .zero, size: job.pageSize)
            )
            cg.restoreGState()
            return true
        }

        guard rendered, isStillCurrent(job.generation) else { return nil }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: pw,
            height: ph,
            mipmapped: job.mipmapped
        )
        desc.usage = .shaderRead
        desc.storageMode = .shared

        guard let texture = device.makeTexture(descriptor: desc) else { return nil }
        texture.label = job.isDetail
            ? "Notator.PDFDetail.\(job.pdfPageIndex)"
            : "Notator.PDFBase.\(job.pdfPageIndex)"

        scratchBuffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            texture.replace(
                region: MTLRegionMake2D(0, 0, pw, ph),
                mipmapLevel: 0,
                withBytes: base,
                bytesPerRow: bytesPerRow
            )
        }

        let effectiveByteCost = job.mipmapped ? (byteCount * 4) / 3 : byteCount
        let pxPerPt = CGFloat(pw) / max(job.rectInPage.width, 1.0)
        return PDFRenderResult(
            job: job,
            texture: texture,
            pixelsPerPoint: pxPerPt,
            byteCost: effectiveByteCost
        )
    }
}

/// Unregisters a NotificationCenter observer automatically on deallocation.
private final class PDFCacheNotificationToken {
    private let observer: NSObjectProtocol

    init(_ observer: NSObjectProtocol) {
        self.observer = observer
    }

    deinit {
        NotificationCenter.default.removeObserver(observer)
    }
}

/// Bounded 2-tier asynchronous GPU texture cache for PDF page backgrounds:
/// - Tier 1 (Base page textures, 36 MiB cap): 1 single background `cg.drawPDFPage` per page
///   with GPU mipmaps for crisp 120Hz scrolling across Fit Page & Fit Width.
/// - Tier 2 (Zoomed viewport detail textures, 12 MiB cap): 1 single background native-Retina
///   viewport texture when zoomed beyond Tier 1 density, keeping math formulas razor-sharp up to 500%.
@MainActor
final class PDFTextureCache {
    static let maxBaseMemoryBytes: Int = 36 * 1024 * 1024
    static let maxDetailMemoryBytes: Int = 12 * 1024 * 1024

    static let maxBaseLongEdge: CGFloat = 1408.0
    static let maxBasePixels: Double = 1_500_000.0
    static let maxDetailLongEdge: CGFloat = 2048.0
    static let maxDetailPixels: Double = 2_800_000.0

    private let device: MTLDevice
    private let worker: PDFRenderWorker
    private var generation: UInt64 = 1
    private var nextRequestId: UInt64 = 0
    private var frameCounter: UInt64 = 0

    private struct PDFSource: Equatable {
        let assetId: String
        let pageIndex: Int
    }

    private var unavailableBaseSources: [String: PDFSource] = [:]
    private var baseTextures: [String: PDFBasePageTexture] = [:]
    private var baseBytes: Int = 0
    private var inFlightBase: [String: (requestId: UInt64, priority: Int)] = [:]
    private var keptPageIds: Set<String> = []
    private var visiblePageIds: Set<String> = []

    private var detailTextures: [String: PDFDetailTexture] = [:]
    private var detailBytes: Int = 0
    private(set) var detailSubmissions = 0
    private(set) var detailCompletions = 0
    private var inFlightDetail: [String: PDFRenderJob] = [:]

    private var memoryWarningToken: PDFCacheNotificationToken?

    /// Invoked on `@MainActor` whenever a background PDF texture finishes uploading and is ready to composite.
    var onTextureInstalled: (() -> Void)?
    var onTextureReady: (() -> Void)?

    private let pdfStore: PDFDocumentStore

    init(device: MTLDevice, pdfStore: PDFDocumentStore = .shared) {
        self.device = device
        self.pdfStore = pdfStore
        self.worker = PDFRenderWorker(device: device)

        self.worker.onResult = { [weak self] result in
            Task { @MainActor [weak self] in
                self?.installRenderedResult(result)
            }
        }
        self.worker.onFailure = { [weak self] job in
            Task { @MainActor [weak self] in
                self?.handleFailedJob(job)
            }
        }

        let observer = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.evictAll()
            }
        }
        self.memoryWarningToken = PDFCacheNotificationToken(observer)
    }

    var currentMemoryBytes: Int { baseBytes + detailBytes }

    func beginFrame() {
        frameCounter &+= 1
    }

    func isBaseUnavailable(for page: PageSummary) -> Bool {
        guard let assetId = page.pdfAssetId, let pageIndex = page.pdfPageIndex else { return false }
        return unavailableBaseSources[page.id] == PDFSource(assetId: assetId, pageIndex: pageIndex)
    }

    /// Returns the cached Tier 1 base page texture if ready; otherwise enqueues an async background render.
    /// Never blocks the main thread.
    func baseTexture(for page: PageSummary, priority: Int) -> PDFBasePageTexture? {
        guard let assetId = page.pdfAssetId, let pdfIdx = page.pdfPageIndex, !isBaseUnavailable(for: page) else { return nil }
        let pageSize = CGSize(
            width: CGFloat(max(page.widthPoints, 100)),
            height: CGFloat(max(page.heightPoints, 100))
        )

        if let existing = baseTextures[page.id],
           existing.assetId == assetId,
           existing.pdfPageIndex == pdfIdx
        {
            existing.lastUsedFrame = frameCounter
            return existing
        }

        if let inFlight = inFlightBase[page.id] {
            if priority < inFlight.priority {
                inFlightBase[page.id] = (requestId: inFlight.requestId, priority: priority)
                worker.upgradePriority(for: .base(pageId: page.id), to: priority)
            }
            return nil
        }

        let (pw, ph) = Self.basePixelDimensions(for: pageSize)
        // Never enqueue offscreen neighbor prefetches if currently visible pages already fill the cache budget
        // (prevents offscreen prefetch -> visible page eviction ping-pong when zoomed far out).
        if priority >= 2 {
            let estimatedCost = (pw * ph * 4 * 4) / 3
            var visibleCost = 0
            for pid in visiblePageIds {
                if let tex = baseTextures[pid] {
                    visibleCost += tex.byteCost
                }
            }
            if visibleCost + estimatedCost > Self.maxBaseMemoryBytes {
                return nil
            }
        }

        nextRequestId &+= 1
        let requestId = nextRequestId
        let pdfURL = pdfStore.assetURL(for: assetId)
        let job = PDFRenderJob(
            key: .base(pageId: page.id),
            generation: generation,
            requestId: requestId,
            priority: priority,
            pageId: page.id,
            assetId: assetId,
            pdfURL: pdfURL,
            pdfPageIndex: pdfIdx,
            pageSize: pageSize,
            rectInPage: CGRect(origin: .zero, size: pageSize),
            pixelWidth: pw,
            pixelHeight: ph,
            mipmapped: true,
            isDetail: false
        )
        inFlightBase[page.id] = (requestId: requestId, priority: priority)
        worker.enqueue(job)

        return nil
    }

    /// Returns the cached Tier 2 high-DPI viewport detail texture if present, and opportunistically
    /// schedules an async native-Retina upgrade when zoomed past Tier 1 resolution (and not actively
    /// mid-pinch or fast-flinging).
    func detailTexture(
        for page: PageSummary,
        visibleLocalRect: CGRect,
        requiredPixelsPerPoint: CGFloat,
        basePixelsPerPoint: CGFloat,
        allowRequest: Bool
    ) -> PDFDetailTexture? {
        guard let assetId = page.pdfAssetId, let pdfIdx = page.pdfPageIndex else { return nil }
        let pageSize = CGSize(
            width: CGFloat(max(page.widthPoints, 100)),
            height: CGFloat(max(page.heightPoints, 100))
        )
        let pageBounds = CGRect(origin: .zero, size: pageSize)
        let clippedVisible = visibleLocalRect.intersection(pageBounds)
        guard !clippedVisible.isNull, clippedVisible.width > 1, clippedVisible.height > 1 else {
            return nil
        }

        let clampedReqPxPerPt = min(max(requiredPixelsPerPoint, 1.0), 12.0)

        var existingValid: PDFDetailTexture? = nil
        if let existing = detailTextures[page.id],
           existing.assetId == assetId,
           existing.pdfPageIndex == pdfIdx
        {
            existing.lastUsedFrame = frameCounter
            if existing.pageRect.intersects(clippedVisible) {
                existingValid = existing
            }
        }

        // Only need Tier 2 detail when screen pixel density meaningfully exceeds the Tier 1 base texture.
        guard clampedReqPxPerPt > basePixelsPerPoint * 1.15 else {
            return nil
        }

        guard allowRequest else {
            return existingValid
        }

        // Pad visible rect by 18% on each side so tiny reading pans reuse the same detail texture.
        let padX = min(clippedVisible.width * 0.18, 96.0)
        let padY = min(clippedVisible.height * 0.18, 96.0)
        let targetRect = clippedVisible.insetBy(dx: -padX, dy: -padY).intersection(pageBounds)
        guard !targetRect.isNull, targetRect.width > 1, targetRect.height > 1 else {
            return existingValid
        }

        // Reserve space for every visible PDF so one completed job cannot continually evict its neighbor.
        let byteBudget = Self.maxDetailMemoryBytes / max(1, visiblePageIds.count)
        let (pw, ph, actualPxPerPt) = Self.detailPixelDimensions(
            for: targetRect.size,
            desiredPixelsPerPoint: clampedReqPxPerPt,
            pixelBudget: byteBudget / 4
        )
        // Only worth rendering if it meaningfully improves on Tier 1 base density.
        guard actualPxPerPt > basePixelsPerPoint * 1.12, pw * ph * 4 <= byteBudget else {
            return existingValid
        }

        // Compare with attainable density, including the viewport padding and texture caps.
        func coversVisible(_ rect: CGRect, _ density: CGFloat, _ bytes: Int) -> Bool {
            bytes <= byteBudget && rect.contains(clippedVisible.insetBy(dx: 0.5, dy: 0.5)) &&
                density >= actualPxPerPt * 0.85 && density <= actualPxPerPt * 1.40
        }
        if let existingValid, coversVisible(existingValid.pageRect, existingValid.pixelsPerPoint, existingValid.byteCost) {
            return existingValid
        }
        if let job = inFlightDetail[page.id], job.assetId == assetId, job.pdfPageIndex == pdfIdx,
           coversVisible(job.rectInPage, CGFloat(job.pixelWidth) / job.rectInPage.width, job.pixelWidth * job.pixelHeight * 4) {
            return existingValid
        }

        nextRequestId &+= 1
        let requestId = nextRequestId
        let pdfURL = pdfStore.assetURL(for: assetId)
        let job = PDFRenderJob(
            key: .detail(pageId: page.id),
            generation: generation,
            requestId: requestId,
            priority: 1,
            pageId: page.id,
            assetId: assetId,
            pdfURL: pdfURL,
            pdfPageIndex: pdfIdx,
            pageSize: pageSize,
            rectInPage: targetRect,
            pixelWidth: pw,
            pixelHeight: ph,
            mipmapped: false,
            isDetail: true
        )
        inFlightDetail[page.id] = job
        detailSubmissions &+= 1
        worker.enqueue(job)
        return existingValid
    }

    func invalidatePage(_ pageId: String) {
        worker.cancelPending(forPageId: pageId)
        unavailableBaseSources.removeValue(forKey: pageId)
        inFlightBase.removeValue(forKey: pageId)
        inFlightDetail.removeValue(forKey: pageId)
        if let removed = baseTextures.removeValue(forKey: pageId) {
            baseBytes = max(0, baseBytes - removed.byteCost)
        }
        if let removed = detailTextures.removeValue(forKey: pageId) {
            detailBytes = max(0, detailBytes - removed.byteCost)
        }
    }

    /// Prunes offscreen PDF textures outside `keepPageIds` and cancels obsolete queued renders.
    func prunePages(keeping keepPageIds: Set<String>) {
        keptPageIds = keepPageIds
        unavailableBaseSources = unavailableBaseSources.filter { keepPageIds.contains($0.key) }
        worker.cancelPending(keepingPageIds: keepPageIds)
        inFlightBase = inFlightBase.filter { keepPageIds.contains($0.key) }
        inFlightDetail = inFlightDetail.filter { keepPageIds.contains($0.key) }

        let dropBase = baseTextures.keys.filter { !keepPageIds.contains($0) }
        for key in dropBase {
            if let removed = baseTextures.removeValue(forKey: key) {
                baseBytes = max(0, baseBytes - removed.byteCost)
            }
        }
        let dropDetail = detailTextures.keys.filter { !keepPageIds.contains($0) }
        for key in dropDetail {
            if let removed = detailTextures.removeValue(forKey: key) {
                detailBytes = max(0, detailBytes - removed.byteCost)
            }
        }
    }

    /// Updates currently visible PDF pages and drops offscreen Tier 2 detail textures immediately.
    func updateVisiblePages(_ newVisiblePageIds: Set<String>) {
        guard visiblePageIds != newVisiblePageIds else { return }
        visiblePageIds = newVisiblePageIds
        let dropDetail = detailTextures.keys.filter { !newVisiblePageIds.contains($0) }
        for key in dropDetail {
            if let removed = detailTextures.removeValue(forKey: key) {
                detailBytes = max(0, detailBytes - removed.byteCost)
            }
        }
        inFlightDetail = inFlightDetail.filter { newVisiblePageIds.contains($0.key) }
    }

    func evictAll() {
        generation = worker.cancelAllAndBumpGeneration()
        keptPageIds.removeAll(keepingCapacity: false)
        visiblePageIds.removeAll(keepingCapacity: false)
        inFlightBase.removeAll(keepingCapacity: false)
        unavailableBaseSources.removeAll(keepingCapacity: false)
        inFlightDetail.removeAll(keepingCapacity: false)
        baseTextures.removeAll(keepingCapacity: false)
        detailTextures.removeAll(keepingCapacity: false)
        baseBytes = 0
        detailBytes = 0
    }

    // MARK: - Helpers

    private func handleFailedJob(_ job: PDFRenderJob) {
        guard job.generation == generation else { return }
        if job.isDetail {
            if inFlightDetail[job.pageId]?.requestId == job.requestId {
                inFlightDetail.removeValue(forKey: job.pageId)
            }
        } else {
            if inFlightBase[job.pageId]?.requestId == job.requestId {
                inFlightBase.removeValue(forKey: job.pageId)
                unavailableBaseSources[job.pageId] = PDFSource(assetId: job.assetId, pageIndex: job.pdfPageIndex)
                if visiblePageIds.contains(job.pageId) {
                    onTextureReady?()
                }
            }
        }
    }

    private func installRenderedResult(_ result: PDFRenderResult) {
        let job = result.job
        guard job.generation == generation else { return }

        let isVisible = visiblePageIds.isEmpty || visiblePageIds.contains(job.pageId)

        if job.isDetail {
            detailCompletions &+= 1
            guard inFlightDetail[job.pageId]?.requestId == job.requestId else { return }
            inFlightDetail.removeValue(forKey: job.pageId)
            guard isVisible else { return }
            if let old = detailTextures.removeValue(forKey: job.pageId) {
                detailBytes = max(0, detailBytes - old.byteCost)
            }
            evictDetailIfNeeded(incomingBytes: result.byteCost)
            let entry = PDFDetailTexture(
                pageId: job.pageId,
                assetId: job.assetId,
                pdfPageIndex: job.pdfPageIndex,
                pageRect: job.rectInPage,
                texture: result.texture,
                pixelsPerPoint: result.pixelsPerPoint,
                byteCost: result.byteCost
            )
            entry.lastUsedFrame = frameCounter
            detailTextures[job.pageId] = entry
            detailBytes += result.byteCost
            onTextureInstalled?()
            onTextureReady?()
        } else {
            guard inFlightBase[job.pageId]?.requestId == job.requestId else { return }
            inFlightBase.removeValue(forKey: job.pageId)
            guard keptPageIds.isEmpty || keptPageIds.contains(job.pageId) else { return }
            if let old = baseTextures.removeValue(forKey: job.pageId) {
                baseBytes = max(0, baseBytes - old.byteCost)
            }
            // Offscreen prefetches must NEVER evict currently visible pages.
            if !evictBaseIfNeeded(incomingBytes: result.byteCost, allowEvictingVisible: isVisible) {
                return
            }
            let entry = PDFBasePageTexture(
                pageId: job.pageId,
                assetId: job.assetId,
                pdfPageIndex: job.pdfPageIndex,
                pageSize: job.pageSize,
                texture: result.texture,
                pixelsPerPoint: result.pixelsPerPoint,
                byteCost: result.byteCost,
                needsMipmaps: job.mipmapped && result.texture.mipmapLevelCount > 1
            )
            entry.lastUsedFrame = frameCounter
            baseTextures[job.pageId] = entry
            baseBytes += result.byteCost
            onTextureInstalled?()
            if isVisible {
                onTextureReady?()
            }
        }
    }

    @discardableResult
    private func evictBaseIfNeeded(incomingBytes: Int, allowEvictingVisible: Bool) -> Bool {
        guard baseBytes + incomingBytes > Self.maxBaseMemoryBytes else { return true }
        // First evict oldest non-visible pages.
        let nonVisible = baseTextures.values
            .filter { !visiblePageIds.contains($0.pageId) }
            .sorted { $0.lastUsedFrame < $1.lastUsedFrame }
        for victim in nonVisible {
            if baseBytes + incomingBytes <= Self.maxBaseMemoryBytes {
                return true
            }
            baseTextures.removeValue(forKey: victim.pageId)
            baseBytes = max(0, baseBytes - victim.byteCost)
        }
        guard baseBytes + incomingBytes > Self.maxBaseMemoryBytes else { return true }
        guard allowEvictingVisible else { return false }

        let visible = baseTextures.values.sorted { $0.lastUsedFrame < $1.lastUsedFrame }
        for victim in visible {
            if baseBytes + incomingBytes <= Self.maxBaseMemoryBytes {
                break
            }
            baseTextures.removeValue(forKey: victim.pageId)
            baseBytes = max(0, baseBytes - victim.byteCost)
        }
        return true
    }

    private func evictDetailIfNeeded(incomingBytes: Int) {
        guard detailBytes + incomingBytes > Self.maxDetailMemoryBytes else { return }
        let sorted = detailTextures.values.sorted { $0.lastUsedFrame < $1.lastUsedFrame }
        for victim in sorted {
            if detailBytes + incomingBytes <= Self.maxDetailMemoryBytes {
                break
            }
            detailTextures.removeValue(forKey: victim.pageId)
            detailBytes = max(0, detailBytes - victim.byteCost)
        }
    }

    static func basePixelDimensions(for pageSize: CGSize) -> (width: Int, height: Int) {
        let w = max(pageSize.width, 1.0)
        let h = max(pageSize.height, 1.0)
        let longEdge = max(w, h)
        let scaleByEdge = maxBaseLongEdge / longEdge
        let scaleByArea = CGFloat(sqrt(maxBasePixels / Double(w * h)))
        let scale = min(scaleByEdge, scaleByArea)
        let pw = max(64, Int(round(w * scale)))
        let ph = max(64, Int(round(h * scale)))
        return (pw, ph)
    }

    static func detailPixelDimensions(
        for rectSize: CGSize,
        desiredPixelsPerPoint: CGFloat,
        pixelBudget: Int
    ) -> (width: Int, height: Int, actualPixelsPerPoint: CGFloat) {
        let w = max(rectSize.width, 1.0)
        let h = max(rectSize.height, 1.0)
        let longEdge = max(w, h)
        let maxScaleByEdge = maxDetailLongEdge / longEdge
        let maxScaleByArea = CGFloat(sqrt(min(maxDetailPixels, Double(pixelBudget)) / Double(w * h)))
        let scale = min(desiredPixelsPerPoint, min(maxScaleByEdge, maxScaleByArea))
        let pw = max(64, Int(w * scale))
        let ph = max(64, Int(h * scale))
        let actual = CGFloat(pw) / w
        return (pw, ph, actual)
    }
}
