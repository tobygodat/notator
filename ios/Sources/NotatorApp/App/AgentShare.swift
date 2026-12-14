import Foundation
import Observation

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct AgentPairing {
    let host: String
    let request: URLRequest

    init?(_ link: String, drawing: Bool) {
        guard var url = URLComponents(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.path.isEmpty || url.path == "/", url.query == nil,
              let token = url.fragment, token.count == 64, token.allSatisfy({ $0.isHexDigit })
        else { return nil }
        if url.scheme == "https" {
            url.scheme = "wss"
        } else if url.scheme == "http" && host == "127.0.0.1" {
            url.scheme = "ws"
        } else { return nil }
        self.host = host
        url.path = "/share"
        url.fragment = nil
        url.query = drawing ? "draw=1" : "draw=0"
        guard let endpoint = url.url else { return nil }
        var request = URLRequest(url: endpoint)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        self.request = request
    }
}

@MainActor @Observable
final class AgentShare {
    private struct Drawing: Decodable {
        let revision: String
        let paths: [[[Float]]]
    }

    let drawing: Bool
    private(set) var ready = false
    private(set) var checking = false
    var selecting = false
    private let worker = AnswerRenderer()
    private weak var store: NotatorStore?
    private let session: URLSession
    private let pairing: AgentPairing
    private let resumeKey = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var connectedOnce = false
    @ObservationIgnored private var pausedAt: Date?
    @ObservationIgnored private var attempts = 0
    @ObservationIgnored private var requestedPageID: String?
    @ObservationIgnored private var requestedRegion: CGRect?
    @ObservationIgnored private var sharedRegion: CGRect?
    @ObservationIgnored private var publishTask: Task<Void, Never>?
    @ObservationIgnored private var revision: String?
    @ObservationIgnored private var sharedPage: PageSummary?
    @ObservationIgnored private var generation = 0

    init(store: NotatorStore, pairing: AgentPairing, drawing: Bool) {
        self.store = store
        self.drawing = drawing
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.timeoutIntervalForResource = 3600
        session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        self.pairing = pairing
    }

    func start() {
        guard store?.agentShare === self, socket == nil, pausedAt == nil else { return }
        var request = pairing.request
        if connectedOnce {
            request.setValue("Resume " + resumeKey, forHTTPHeaderField: "Authorization")
        } else {
            request.setValue(resumeKey, forHTTPHeaderField: "X-Notator-Resume")
        }
        request.timeoutInterval = 15
        let socket = session.webSocketTask(with: request)
        self.socket = socket
        socket.maximumMessageSize = 128 * 1024
        socket.resume()
        Task { [weak self, socket] in
            do {
                while true {
                    let message = try await socket.receive()
                    guard let self, self.socket === socket, self.store?.agentShare === self else { return }
                    switch message {
                    case .string("connected"):
                        if self.connectedOnce { self.store?.showWhisper("Sharing resumed") }
                        self.connectedOnce = true
                        self.attempts = 0
                        self.ready = true
                        self.publish(immediate: true)
                    case .string("checked"):
                        self.checking = false
                        self.store?.showWhisper("Check requested")
                    case .string(let json):
                        let ink = try JSONDecoder().decode(Drawing.self, from: Data(json.utf8))
                        let added = self.apply(ink)
                        try await socket.send(.string(added ? "added" : "rejected"))
                    default: throw URLError(.badServerResponse)
                    }
                }
            } catch {
                self?.lost(socket)
            }
        }
    }

    private func detach() {
        ready = false
        selecting = false
        checking = false
        requestedPageID = nil
        requestedRegion = nil
        sharedPage = nil
        sharedRegion = nil
        markEdited()
        retry?.cancel()
        publishTask?.cancel()
        let previous = socket
        socket = nil
        previous?.cancel(with: .goingAway, reason: nil)
    }

    func pause() {
        guard pausedAt == nil else { return }
        pausedAt = Date()
        detach()
    }

    func resume() {
        guard let pausedAt else { return }
        self.pausedAt = nil
        guard Date().timeIntervalSince(pausedAt) < 300 else {
            stop(message: "Sharing expired. Request a new link.")
            return
        }
        start()
    }

    private func lost(_ failed: URLSessionWebSocketTask) {
        guard socket === failed, store?.agentShare === self else { return }
        if failed.closeCode == .normalClosure || (failed.response as? HTTPURLResponse)?.statusCode == 403 || attempts >= 6 {
            stop(message: "Sharing ended. Request a new link.")
            return
        }
        let interruptedCheck = checking
        detach()
        attempts += 1
        if attempts == 1 {
            store?.showWhisper(interruptedCheck ? "Reconnecting. Check your answer again once connected." : "Reconnecting to tutor…")
        }
        let delay = min(1 << (attempts - 1), 12)
        retry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.start()
        }
    }

    func stop(message: String? = nil) {
        guard let store, store.agentShare === self else { return }
        store.agentShare = nil
        publishTask?.cancel()
        retry?.cancel()
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        session.invalidateAndCancel()
        if let message { store.showWhisper(message) }
    }

    private func apply(_ ink: Drawing) -> Bool {
        guard drawing, !selecting, let store, store.agentShare === self, ink.revision == revision,
              let page = sharedPage, store.activePage == page, !store.isBenchmarkRunning,
              store.canvasView?.hasActiveTouch != true, !store.isMainCanvasStrokeActive,
              !store.isWritingStripStrokeActive, store.lassoSelectedCount == 0,
              let dirty = store.bridge.addAgentInk(page: page, paths: ink.paths, region: sharedRegion)
        else { return false }
        revision = nil
        sharedPage = nil
        store.canvasView?.invalidateDirtyRect(dirty, pageId: page.id)
        store.notifyWritingStripContentChanged()
        store.refreshUndoRedoState()
        store.scheduleDebouncedPageSave()
        store.enqueuePendingPageSave()
        return true
    }

    // Late Pencil corrections can schedule a save. Invalidate synchronously, then
    // let the coalesced save handoff schedule the next render.
    func markEdited() {
        generation &+= 1
        revision = nil
    }

    func checkAnswer(region: CGRect? = nil) {
        guard ready, !checking, let store, let id = store.activePage?.id else { return }
        selecting = false
        // Drain the pen-lift debounce so the same edit cannot supersede the checked revision.
        store.enqueuePendingPageSave()
        requestedPageID = id
        requestedRegion = region
        checking = true
        publish(immediate: true)
    }

    func publish(immediate: Bool = false) {
        guard ready, let socket, let store, store.agentShare === self else { return }
        if let requestedPageID, store.activePage?.id != requestedPageID {
            self.requestedPageID = nil
            requestedRegion = nil
            checking = false
            store.showWhisper("Page changed. Check cancelled.")
        }
        markEdited()
        let ticket = generation
        publishTask?.cancel()
        publishTask = Task(priority: .utility) { [weak self, weak store] in
            guard let self, let store else { return }
            do {
                if self.sharedPage != nil {
                    self.sharedPage = nil
                    try await socket.send(.string("invalidate"))
                }
                if !immediate { try await Task.sleep(for: .milliseconds(650)) }
                while store.isMainCanvasStrokeActive || store.isWritingStripStrokeActive || store.canvasView?.hasActiveTouch == true {
                    try await Task.sleep(for: .milliseconds(300))
                }
                try Task.checkCancellation()
                guard ticket == self.generation else { return }
                guard let page = store.activePage, !store.isScratchPaper, !store.isBenchmarkRunning,
                      store.commitActivePageOpenIfNeeded(for: page.id),
                      let image = AnswerImage(page: page, bridge: store.bridge)
                else { throw URLError(.cannotDecodeContentData) }
                let id = UUID().uuidString
                let check = self.requestedPageID == page.id
                let region = check ? self.requestedRegion : nil
                let data = try await self.worker.frame(image, id: id, check: check, region: region)
                guard self.generation == ticket, store.agentShare === self, store.activePage == page else { return }
                if check {
                    self.requestedPageID = nil
                    self.requestedRegion = nil
                }
                self.revision = id
                self.sharedPage = page
                self.sharedRegion = region
                try await socket.send(.data(data))
            } catch {
                guard !Task.isCancelled, self.socket === socket else { return }
                if (error as? URLError)?.code == .cannotDecodeContentData || !(error is URLError) {
                    self.requestedPageID = nil
                    self.requestedRegion = nil
                    self.checking = false
                    store.showWhisper("Couldn’t share this page. Try a smaller box.")
                } else {
                    self.lost(socket)
                }
            }
        }
    }
}

private actor AnswerRenderer {
    func frame(_ image: AnswerImage, id: String, check: Bool, region: CGRect?) throws -> Data {
        try Task.checkCancellation()
        var frame = Data([check ? 1 : 0])
        frame.append(contentsOf: id.utf8)
        frame.append(try image.png(region: region))
        return frame
    }
}
