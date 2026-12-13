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
    private let worker = AnswerRenderer()
    private weak var store: NotatorStore?
    private let session: URLSession
    private let socket: URLSessionWebSocketTask
    @ObservationIgnored private var requestedPageID: String?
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
        socket = session.webSocketTask(with: pairing.request)
        socket.maximumMessageSize = 128 * 1024
    }

    func start() {
        socket.resume()
        Task { [weak self, socket] in
            do {
                while true {
                    let message = try await socket.receive()
                    guard let self, self.store?.agentShare === self else { return }
                    switch message {
                    case .string("connected"):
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
                self?.stop(message: "Sharing ended. Request a new link to reconnect.")
            }
        }
    }

    func stop(message: String? = nil) {
        guard let store, store.agentShare === self else { return }
        store.agentShare = nil
        publishTask?.cancel()
        socket.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
        if let message { store.showWhisper(message) }
    }

    private func apply(_ ink: Drawing) -> Bool {
        guard drawing, let store, store.agentShare === self, ink.revision == revision,
              let page = sharedPage, store.activePage == page, !store.isBenchmarkRunning,
              store.canvasView?.hasActiveTouch != true, !store.isMainCanvasStrokeActive,
              !store.isWritingStripStrokeActive, store.lassoSelectedCount == 0,
              let dirty = store.bridge.addAgentInk(page: page, paths: ink.paths)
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

    func checkAnswer() {
        guard ready, !checking, let store, let id = store.activePage?.id else { return }
        // Drain the pen-lift debounce so the same edit cannot supersede the checked revision.
        store.enqueuePendingPageSave()
        requestedPageID = id
        checking = true
        publish(immediate: true)
    }

    func publish(immediate: Bool = false) {
        guard ready, let store, store.agentShare === self else { return }
        if let requestedPageID, store.activePage?.id != requestedPageID {
            self.requestedPageID = nil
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
                    try await self.socket.send(.string("invalidate"))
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
                let data = try await self.worker.frame(image, id: id, check: check)
                guard self.generation == ticket, store.agentShare === self, store.activePage == page else { return }
                if check { self.requestedPageID = nil }
                self.revision = id
                self.sharedPage = page
                try await self.socket.send(.data(data))
            } catch {
                if !Task.isCancelled { self.stop(message: "Couldn’t share this page. Sharing stopped.") }
            }
        }
    }
}

private actor AnswerRenderer {
    func frame(_ image: AnswerImage, id: String, check: Bool) throws -> Data {
        try Task.checkCancellation()
        var frame = Data([check ? 1 : 0])
        frame.append(contentsOf: id.utf8)
        frame.append(try image.png())
        return frame
    }
}
